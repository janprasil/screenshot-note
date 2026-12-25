import AppKit
import BridgeWire
import Vision

/// Text read from images on this Mac. It is kept only in memory under the hash of the image bytes, never in the draft:
/// an edited image has another hash, so text of its earlier version cannot be found for it, whatever was interrupted.
final class ImageText: @unchecked Sendable {
  static let shared = ImageText()
  /// How long a save waits for text that is not read yet; after that the context goes out without it.
  static var saveWait: TimeInterval = 2
  static let maxLines = 500, maxLineChars = 500, maxBytes = 64 << 10

  private final class Job {
    let done = DispatchGroup()
    var text: [String: Any]?
  }
  private let jobs = NSCache<NSString, Job>()
  private let lock = NSLock()
  private let queue = DispatchQueue(label: AppEnvironment.current.identifier("image-text"), qos: .userInitiated)
  private let recognize: (Data) -> [String: Any]?
  init(recognize: @escaping (Data) -> [String: Any]? = ImageText.recognize) {
    self.recognize = recognize
    jobs.countLimit = 100
  }

  private func job(_ image: Data, starts: Bool = true) -> Job? {
    let key = sessionFingerprint(image) as NSString
    lock.lock()
    defer { lock.unlock() }
    if let known = jobs.object(forKey: key) { return known }
    if !starts { return nil }
    let job = Job()
    job.done.enter()
    jobs.setObject(job, forKey: key)
    queue.async { [recognize] in
      autoreleasepool { job.text = recognize(image) }
      job.done.leave()
    }
    return job
  }
  /// Images whose text was not read in time since the app started.
  private(set) var missed = 0
  /// `text` of the contract for exactly these bytes; nil without text or when it is not read by the deadline.
  func text(of image: Data, by deadline: DispatchTime) -> [String: Any]? {
    // After the deadline nothing new is started: each waiting recognition would hold its whole image in memory.
    if let job = job(image, starts: .now() < deadline), job.done.wait(timeout: deadline) == .success { return job.text }
    lock.lock()
    missed += 1
    let count = missed
    lock.unlock()
    contextLog.notice("image text not ready in time, saved without it (\(count, privacy: .public) since launch)")
    return nil
  }
  /// The text when it is already read; does not wait or start anything.
  func known(of image: Data) -> [String: Any]? {
    job(image, starts: false).flatMap { $0.done.wait(timeout: .now()) == .success ? $0.text : nil }
  }
  /// Reads the `wanted` images in the background, one in memory at a time; `then` runs on the main queue once, after `limit`
  /// at the latest.
  func prepare(
    _ images: [URL], limit: TimeInterval = saveWait, wanted: @escaping (URL) -> Bool = { _ in true },
    then: @escaping () -> Void = {}
  ) {
    var called = false
    let once = {
      if !called {
        called = true
        then()
      }
    }
    DispatchQueue.global(qos: .userInitiated).async {
      for image in images {
        autoreleasepool {
          if wanted(image), let data = try? Data(contentsOf: image) { self.job(data)?.done.wait() }
        }
      }
      DispatchQueue.main.async(execute: once)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + limit, execute: once)
  }

  private static func recognize(_ image: Data) -> [String: Any]? {
    guard let source = CGImageSourceCreateWithData(image as CFData, nil),
      let picture = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { return nil }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.automaticallyDetectsLanguage = true
    let supported = (try? request.supportedRecognitionLanguages()) ?? []
    let languages = Locale.preferredLanguages.compactMap { wanted in
      supported.first { $0 == wanted } ?? supported.first { $0.prefix(2) == wanted.prefix(2) }
    }
    request.recognitionLanguages = languages.contains("en-US") ? languages : languages + ["en-US"]
    do { try VNImageRequestHandler(cgImage: picture).perform([request]) } catch {
      contextLog.error("image text: \(error.localizedDescription, privacy: .public)")
      return nil
    }
    let size = CGSize(width: picture.width, height: picture.height)
    return json(
      (request.results ?? []).compactMap { line in
        line.topCandidates(1).first.map {
          ($0.string, VNImageRectForNormalizedRect(line.boundingBox, picture.width, picture.height))
        }
      }.map { (text, rect) in
        (text, CGRect(x: rect.minX, y: size.height - rect.maxY, width: rect.width, height: rect.height))
      }, size: size)
  }
  /// Lines (pixels, origin top left) in reading order within the limits of the contract; nil without lines.
  static func json(_ found: [(text: String, rect: CGRect)], size: CGSize) -> [String: Any]? {
    var rows: [[(text: String, rect: CGRect)]] = []
    for line in found.sorted(by: { $0.rect.midY < $1.rect.midY }) {
      if let first = rows.last?.first, line.rect.midY - first.rect.midY < first.rect.height / 2 {
        rows[rows.count - 1].append(line)
      } else {
        rows.append([line])
      }
    }
    var lines: [[String: Any]] = []
    var bytes = 0
    var truncated = false
    for line in rows.flatMap({ $0.sorted { $0.rect.minX < $1.rect.minX } }) {
      let text = clippedText(line.text, maxLineChars)
      let rect = line.rect.integral.intersection(CGRect(origin: .zero, size: size))
      guard !text.isEmpty, !rect.isEmpty else { continue }
      guard lines.count < maxLines, bytes + text.utf8.count <= maxBytes else {
        truncated = true
        break
      }
      bytes += text.utf8.count
      lines.append(["text": text, "rect": [rect.minX, rect.minY, rect.width, rect.height].map { Int($0) }])
    }
    guard !lines.isEmpty else { return nil }
    return truncated ? ["lines": lines, "truncated": true] : ["lines": lines]
  }
}

extension Draft {
  /// Starts reading the text of the screenshots whose context will carry it, so that saving finds it ready.
  func prepareImageText(root: URL, limit: TimeInterval = ImageText.saveWait, then: @escaping () -> Void = {}) {
    guard topic?.effectiveContextPolicy?.includeImageText == true else { return then() }
    let wanted = images.map { root.appendingPathComponent($0) }.filter {
      fm.fileExists(atPath: contextSidecars($0)[0].path) && !fm.fileExists(atPath: videoSidecars($0)[0].path)
    }
    // An unchanged image of a saved session keeps its saved context.
    let saved = previous == nil ? [:] : origins ?? [:]
    ImageText.shared.prepare(
      wanted, limit: limit,
      wanted: { image in
        saved[image.lastPathComponent].map { !fm.contentsEqual(atPath: $0, andPath: image.path) } ?? true
      }, then: then)
  }
}
