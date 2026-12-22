import AVFoundation
import AppKit
import BridgeWire
import CoreImage
import ScreenCaptureKit
import UniformTypeIdentifiers
import VideoToolbox

/// Video limits (ADR 0009; the web re-checks what it gets).
public enum RecordingLimits {
  /// Encoding of iPhone recordings and of annotations burned into an H.264 video: average 1.75 Mbit/s, a 2 Mbit/s cap
  /// limits peaks, so a minute fits the cloud's 16 MiB.
  static let fps: Int32 = 20
  static let bitrate = 1_750_000
  static let peakBytesPerSecond = 250_000
  /// Longer side of the cloud version, iPhone recordings and key frames.
  static let maxSide = 1920
  /// Lengths offered by Shortcuts (RecordingLength) and the CLI (--seconds); without one `maxDuration` is the limit.
  public static let lengths = [5, 10, 15, 30, 45, 60]
  static let maxDuration: TimeInterval = 600
  /// Half a second extra for finishing the last frame.
  static let durationMs = 1...600_500
  static let maxFrames = 30
  /// File number of a key frame (`N.png`, `frame-N`), up to `maxFrames`.
  static let frameNumber = "([1-9]|[12][0-9]|30)"
  static let countdowns = [3, 5, 10]
  /// Key frames of a video: 12, over 4 minutes one per 20 s.
  static func frames(durationMs: Int) -> Int { min(maxFrames, max(12, (durationMs + 19_999) / 20_000)) }
  /// Capture rate of the original. Fixed rule from the ADR 0009 measurements: over 9 Mpx two encoders cannot keep up at 60.
  static func captureFPS(width: Int, height: Int, cloud: Bool, appleSilicon: Bool = isAppleSilicon) -> Int32 {
    !appleSilicon || (cloud && width * height > 9_000_000) ? 30 : 60
  }
  /// The Mac's processor, also when the app runs in Rosetta.
  static let isAppleSilicon: Bool = {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
  }()
}

/// Countdown before recording; default 3 s, values other than 3/5/10 are ignored.
var recordingCountdown: Int {
  get {
    let value = UserDefaults.standard.integer(forKey: "recordingCountdown")
    return RecordingLimits.countdowns.contains(value) ? value : 3
  }
  set {
    UserDefaults.standard.set(
      RecordingLimits.countdowns.contains(newValue) ? newValue : 3, forKey: "recordingCountdown")
  }
}

/// Output size in pixels: longer side at most `maxSide`, even values for the encoder.
func recordingSize(width: Double, height: Double, maxSide: Int = RecordingLimits.maxSide) -> (width: Int, height: Int) {
  let scale = min(1, Double(maxSide) / max(width, height, 1))
  func even(_ value: Double) -> Int { max(2, Int(value * scale / 2) * 2) }
  return (even(width), even(height))
}

/// Video length in Markdown: m:ss rounded to seconds (web videoDuration).
func videoDuration(_ ms: Int) -> String {
  let seconds = Int((Double(ms) / 1000).rounded())
  return "\(seconds/60):" + String(format: "%02d", seconds % 60)
}

/// Scene fingerprint: 32×18 luma values from a BGRA buffer, enough to detect a screen change.
func sceneSignature(
  bgra base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int, columns: Int = 32, rows: Int = 18
) -> [UInt8] {
  sceneSignature(width: width, height: height, columns: columns, rows: rows) { x, y in
    let pixel = base.advanced(by: y * bytesPerRow + x * 4).assumingMemoryBound(to: UInt8.self)
    let red = Int(pixel[2]) * 77
    let green = Int(pixel[1]) * 150
    let blue = Int(pixel[0]) * 29
    return UInt8((red + green + blue) >> 8)
  }
}
/// The same from the luma plane of a video-range YCbCr buffer (16…235 stretched to 0…255).
func sceneSignature(luma pixels: CVPixelBuffer) -> [UInt8] {
  CVPixelBufferLockBaseAddress(pixels, .readOnly)
  defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
  guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return [] }
  let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
  return sceneSignature(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels)) { x, y in
    let value = Int(base.load(fromByteOffset: y * bytesPerRow + x, as: UInt8.self))
    return UInt8(min(255, max(0, (value - 16) * 255 / 219)))
  }
}
private func sceneSignature(
  width: Int, height: Int, columns: Int = 32, rows: Int = 18, luma: (_ x: Int, _ y: Int) -> UInt8
) -> [UInt8] {
  var values = [UInt8](repeating: 0, count: columns * rows)
  guard width > 0, height > 0 else { return values }
  for row in 0..<rows {
    let y = min(height - 1, (row * height + height / 2) / rows)
    for column in 0..<columns {
      values[row * columns + column] = luma(min(width - 1, (column * width + width / 2) / columns), y)
    }
  }
  return values
}
/// Average luma difference 0…1.
func sceneDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
  guard a.count == b.count, !a.isEmpty else { return 1 }
  return Double(zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(a.count * 255)
}

/// Key frames by scene change: always the first, then after a change above the threshold and at least `minGap` ms apart.
/// Above the limit, the frame with the smallest change is dropped (except the first).
struct KeyFrameSelector<Frame> {
  var limit = RecordingLimits.maxFrames, threshold = 0.04, minGap = 500
  private(set) var frames: [(ms: Int, score: Double, frame: Frame)] = []
  private var last: [UInt8]?
  private var lastMs = -1_000_000
  init(limit: Int = RecordingLimits.maxFrames, threshold: Double = 0.04, minGap: Int = 500) {
    self.limit = limit
    self.threshold = threshold
    self.minGap = minGap
  }
  @discardableResult mutating func offer(ms: Int, signature: [UInt8], make: () -> Frame?) -> Bool {
    let score = last.map { sceneDifference($0, signature) } ?? .infinity
    guard score.isInfinite || (score >= threshold && ms - lastMs >= minGap), let frame = make() else { return false }
    frames.append((ms, score, frame))
    last = signature
    lastMs = ms
    trim(to: limit)
    return true
  }
  /// Drops the frames with the smallest change over the limit; the first one stays.
  mutating func trim(to limit: Int) {
    while frames.count > max(1, limit),
      let weakest = frames.indices.dropFirst().min(by: { frames[$0].score < frames[$1].score })
    {
      frames.remove(at: weakest)
    }
  }
}

/// Recording result in the working folder: MP4, poster (first frame) and key frames with their times.
struct RecordingResult {
  var video: URL
  var durationMs: Int
  var width: Int
  var height: Int
  var poster: CGImage
  var frames: [(ms: Int, image: CGImage)]
  var startedAt: Date? = nil
  /// Recorded area in global points (origin top left) and the first frame on the host clock (`hostSeconds`), for the element track.
  var region: CGRect? = nil
  var firstFrame: Double? = nil
  /// Element sidecar JSON (ADR 0007), written next to the poster by `storeRecording`.
  var elements: Data? = nil
  /// Clicks for the rings, and the same with apps and their targets for `mac.steps` (ADR 0010).
  var clicks: [VideoAnnotations.Click] = []
  var steps: [RecordedStep] = []
  /// Cloud version made while recording (ADR 0009); nil = not needed or its encoder failed.
  var cloud: URL? = nil
  /// The recording ended early (full disk, encoder); `video` is what stayed playable.
  var failure: Error? = nil
}

/// Monotonic host clock in seconds; the clock of the stream's sample times.
func hostSeconds() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

/// H.264 at 20 fps: average bitrate, per-second cap and a key frame every 3 s (iPhone recordings, older videos).
func recordingVideoSettings(width: Int, height: Int, bitrate: Int = RecordingLimits.bitrate) -> [String: Any] {
  [
    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
    AVVideoCompressionPropertiesKey: [
      AVVideoAverageBitRateKey: bitrate, AVVideoExpectedSourceFrameRateKey: RecordingLimits.fps,
      AVVideoMaxKeyFrameIntervalKey: Int(RecordingLimits.fps) * 3,
      AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
      kVTCompressionPropertyKey_DataRateLimits as String: [
        max(RecordingLimits.peakBytesPerSecond * bitrate / RecordingLimits.bitrate, 1), 1,
      ],
    ] as [String: Any],
  ]
}

/// Records the screen, a window or a region to MP4: the original in HEVC by quality and, when `cloudOutput` is given,
/// the cloud version from the same frames (ADR 0009).
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  private let queue = DispatchQueue(label: AppEnvironment.current.identifier("recording"), qos: .userInteractive)
  private let writer: AVAssetWriter
  let input: AVAssetWriterInput
  /// nil also after its error: the original goes on and the cloud version is computed later.
  private var cloud: CloudVideoEncoder?
  private var stream: SCStream?
  private var start: CMTime?
  private var poster: CGImage?
  private var selector = KeyFrameSelector<CGImage>()
  private var failure: Error?
  private var stopped = false
  private var startedAt: Date?
  private static let images = CIContext(options: [.cacheIntermediates: false])
  let output: URL
  let width: Int
  let height: Int
  let fps: Int32
  /// Recorded area in global points; nil for a window recording (the area follows the window).
  let region: CGRect?
  /// Recording length for frames and the video end; at most RecordingLimits.maxDuration.
  let limit: TimeInterval
  /// Called on the main thread on a stream or writer error (full disk); `finish` then returns what stayed playable.
  var onFailure: ((Error) -> Void)?

  init(
    output: URL, cloudOutput: URL? = nil, width: Int, height: Int, limit: TimeInterval = RecordingLimits.maxDuration,
    region: CGRect? = nil
  ) throws {
    self.output = output
    self.region = region
    self.width = width
    self.height = height
    self.limit = min(max(limit, 1), RecordingLimits.maxDuration)
    fps = RecordingLimits.captureFPS(width: width, height: height, cloud: cloudOutput != nil)
    try? FileManager.default.removeItem(at: output)
    writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
    input = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: localVideoSettings(width: width, height: height, fps: fps, writer: writer))
    input.expectsMediaDataInRealTime = true
    // After a crash or a full disk the file is readable up to the last fragment; a finished one has a normal index.
    writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
    guard writer.canAdd(input) else {
      throw NSError(
        domain: "ScreenshotNote", code: 40,
        userInfo: [NSLocalizedDescriptionKey: L("capture.recording.videoRecordingNotPrepared")])
    }
    writer.add(input)
    super.init()
    if let cloudOutput {
      do {
        cloud = try CloudVideoEncoder(output: cloudOutput, width: width, height: height, realTime: true)
      } catch { NSLog("Cloud video encoder not started: %@", error.localizedDescription) }
    }
  }

  func begin(filter: SCContentFilter, sourceRect: CGRect?) async throws {
    let configuration = SCStreamConfiguration()
    configuration.width = width
    configuration.height = height
    configuration.minimumFrameInterval = CMTime(value: 1, timescale: fps)
    configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
    configuration.colorSpaceName = CGColorSpace.itur_709
    configuration.showsCursor = true
    configuration.queueDepth = 8
    if let sourceRect { configuration.sourceRect = sourceRect }
    let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    self.stream = stream
    try await stream.startCapture()
  }

  func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .screen, buffer.isValid,
      let info =
        (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?
        .first,
      let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete
    else { return }
    record(buffer)
  }
  /// One captured frame into both videos and the key frame selection.
  func record(_ buffer: CMSampleBuffer) {
    guard !stopped, let pixels = buffer.imageBuffer else { return }
    let time = buffer.presentationTimeStamp
    if start == nil {
      guard writer.startWriting() else { return fail() }
      writer.startSession(atSourceTime: time)
      start = time
      // Real time of the first frame for the browser context timeline.
      startedAt = Date().addingTimeInterval(-(CMClockGetTime(CMClockGetHostTimeClock()) - time).seconds)
      poster = Self.image(pixels)
    }
    guard let start else { return }
    let ms = Int(((time - start).seconds * 1000).rounded())
    guard ms <= Int(limit * 1000) else { return }
    // A failed writer is never ready again, so its state is asked too.
    guard writer.status == .writing, !input.isReadyForMoreMediaData || input.append(buffer) else { return fail() }
    if let cloud {
      do { try cloud.append(pixels, at: time) } catch { dropCloud(error) }
    }
    selector.offer(ms: ms, signature: sceneSignature(luma: pixels)) {
      Self.image(pixels, maxSide: RecordingLimits.maxSide)
    }
  }
  /// The original cannot go on: nothing more is recorded and the user is told now, not after ten minutes.
  private func fail() {
    let error = writer.error ?? CocoaError(.fileWriteUnknown)
    failure = error
    stopped = true
    DispatchQueue.main.async { self.onFailure?(error) }
  }
  private func dropCloud(_ error: Error) {
    NSLog("Cloud video dropped, the original goes on: %@", error.localizedDescription)
    cloud?.cancel()
    cloud = nil
  }
  /// Key frames are kept in memory and uploaded, so only the poster has the original's size.
  private static func image(_ pixels: CVPixelBuffer, maxSide: Int = .max) -> CGImage? {
    let image = CIImage(cvPixelBuffer: pixels)
    let size = recordingSize(width: image.extent.width, height: image.extent.height, maxSide: maxSide)
    let scaled = image.transformed(
      by: CGAffineTransform(
        scaleX: CGFloat(size.width) / image.extent.width, y: CGFloat(size.height) / image.extent.height),
      highQualityDownsample: true)
    return images.createCGImage(scaled, from: CGRect(x: 0, y: 0, width: size.width, height: size.height))
  }
  func stream(_ stream: SCStream, didStopWithError error: Error) {
    queue.async { self.failure = error }
    DispatchQueue.main.async { self.onFailure?(error) }
  }

  /// Ends the recording; the length is the time from the first frame to the stop (at most `limit`).
  func finish() async throws -> RecordingResult {
    try? await stream?.stopCapture()
    let (start, failure, poster, startedAt) = queue.sync {
      stopped = true
      return (self.start, self.failure, self.poster, self.startedAt)
    }
    guard let start, let poster else {
      if writer.status == .writing { writer.cancelWriting() }
      cloud?.cancel()
      try? FileManager.default.removeItem(at: output)
      throw failure
        ?? NSError(
          domain: "ScreenshotNote", code: 41,
          userInfo: [NSLocalizedDescriptionKey: L("capture.recording.recordingContainsNoFrames")])
    }
    let now = CMClockGetTime(CMClockGetHostTimeClock())
    let end = CMTimeMaximum(
      CMTimeMinimum(now, start + CMTime(seconds: limit, preferredTimescale: 600)),
      start + CMTime(value: 1, timescale: fps))
    if writer.status == .writing {
      input.markAsFinished()
      writer.endSession(atSourceTime: end)
      await writer.finishWriting()
    }
    do { try await cloud?.finish(at: end) } catch { dropCloud(error) }
    guard writer.status == .completed else {
      return try salvage(
        writer.error ?? failure ?? NSError(domain: "ScreenshotNote", code: 42), start: start, poster: poster,
        startedAt: startedAt)
    }
    let duration = Int(((end - start).seconds * 1000).rounded())
    selector.trim(to: RecordingLimits.frames(durationMs: duration))
    return RecordingResult(
      video: output, durationMs: duration, width: width, height: height, poster: poster,
      frames: selector.frames.map { ($0.ms, $0.frame) }, startedAt: startedAt, region: region,
      firstFrame: start.seconds, cloud: cloud?.output)
  }
  /// The original could not be finished: the cloud version runs up to the failure, otherwise the original up to its last
  /// fragment stays. Only with neither is there nothing to keep.
  private func salvage(_ error: Error, start: CMTime, poster: CGImage, startedAt: Date?) throws -> RecordingResult {
    for file in [cloud?.output, output].compactMap({ $0 }) {
      guard let track = AVURLAsset(url: file).tracks(withMediaType: .video).first,
        case let duration = Int((track.timeRange.duration.seconds * 1000).rounded()), duration > 0
      else { continue }
      if file != output { try? fm.removeItem(at: output) }
      selector.trim(to: RecordingLimits.frames(durationMs: duration))
      return RecordingResult(
        video: file, durationMs: duration, width: Int(track.naturalSize.width), height: Int(track.naturalSize.height),
        poster: poster, frames: selector.frames.filter { $0.ms <= duration }.map { ($0.ms, $0.frame) },
        startedAt: startedAt, region: region, firstFrame: start.seconds, failure: error)
    }
    cloud?.cancel()
    try? fm.removeItem(at: output)
    throw error
  }
  func cancel() {
    Task {
      try? await stream?.stopCapture()
      queue.sync { stopped = true }
      if writer.status == .writing { writer.cancelWriting() }
      cloud?.cancel()
      try? FileManager.default.removeItem(at: output)
    }
  }
}

/// Video metadata in the working folder and in assets/ (`<image>.frames/video.json`).
struct VideoInfo: Codable, Equatable {
  struct Frame: Codable, Equatable {
    var file: String
    var ms: Int
  }
  var durationMs: Int
  var width: Int
  var height: Int
  var frames: [Frame]
  /// Recording start (epoch ms); older videos do not have it.
  var startedAtMs: Int64? = nil
  var video: VideoAnnotations.Video { .init(width: width, height: height, durationMs: durationMs) }
}
/// An item's video lies next to its poster: `<poster>.mp4`, the folder `<poster>.frames/` with PNG frames and video.json,
/// the optional element track `<poster>.elements.json` (ADR 0007), annotation layer (`videoLayer`, ADR 0009) and the
/// recorded clicks `<poster>.clicks.json` (ADR 0010).
func videoSidecars(_ image: URL) -> [URL] {
  [image.appendingPathExtension("mp4"), image.appendingPathExtension("frames"), videoElementsSidecar(image)]
    + videoLayer(image).all + [videoClicksFile(image)]
}
/// Cloud version of a recording next to its key frames (ADR 0009); it belongs to the current MP4 and is not exported.
func videoCloudVersion(_ image: URL) -> URL { videoSidecars(image)[1].appendingPathComponent("cloud/video.mp4") }
/// Key frames and video.json without what stays in the draft: what the item had before its annotations (`original/`; they
/// may cover something up in the key frames), the cloud version (`cloud/`) and temporary files.
func copyVideoFrames(_ source: URL, to target: URL) throws {
  try fm.createDirectory(at: target, withIntermediateDirectories: false)
  for name in try fm.contentsOfDirectory(atPath: source.path)
  where !["original", "cloud"].contains(name) && !name.hasPrefix(".") {
    try fm.copyItem(at: source.appendingPathComponent(name), to: target.appendingPathComponent(name))
  }
}
/// Extension of the element sidecar (ADR 0007): `<poster>.elements.json`, `assets/<name>.elements.json`.
let videoElementsExtension = "elements.json"
func videoElementsSidecar(_ image: URL) -> URL { image.appendingPathExtension(videoElementsExtension) }
func assetElementsFile(_ assets: URL, _ image: String) -> URL {
  assets.appendingPathComponent((image as NSString).deletingPathExtension + "." + videoElementsExtension)
}
/// The same files in assets/: `<name>.mp4`, `<name>.frames/`, `<name>.elements.json`, the layer and the clicks next to
/// `<name>.png`.
func assetVideoFiles(_ assets: URL, _ image: String) -> [URL] {
  let base = (image as NSString).deletingPathExtension
  return [
    assets.appendingPathComponent(base + ".mp4"), assets.appendingPathComponent(base + ".frames", isDirectory: true),
    assetElementsFile(assets, image),
  ] + assetVideoLayer(assets, image).all + [assetClicksFile(assets, image)]
}
/// Video metadata from the frames directory; invalid data = nil (the item then stays an image).
func readVideoInfo(_ frames: URL) -> VideoInfo? {
  guard let data = try? boundedData(frames.appendingPathComponent("video.json"), max: 64 * 1024),
    let info = try? JSONDecoder().decode(VideoInfo.self, from: data),
    RecordingLimits.durationMs.contains(info.durationMs),
    info.frames.count <= RecordingLimits.maxFrames,
    info.frames.allSatisfy({
      $0.file.range(of: "^\(RecordingLimits.frameNumber)\\.png$", options: .regularExpression) != nil
        && (0...RecordingLimits.durationMs.upperBound).contains($0.ms)
    })
  else { return nil }
  return info
}
/// Video from assets/ into the working folder next to the imported poster.
func importAssetVideo(assets: URL, image: String, to destination: URL) throws {
  for (source, side) in zip(assetVideoFiles(assets, image), videoSidecars(destination))
  where fm.fileExists(atPath: source.path) && !fm.fileExists(atPath: side.path) {
    try fm.copyItem(at: source, to: side)
  }
}
/// Stores the recording result next to the poster in the working folder.
/// A recording left as a bare file; nil when it cannot be played.
func recordingFromFile(_ video: URL) -> RecordingResult? {
  let asset = AVURLAsset(url: video)
  guard let track = asset.tracks(withMediaType: .video).first,
    case let duration = Int((track.timeRange.duration.seconds * 1000).rounded()), duration > 0,
    let poster = try? AVAssetImageGenerator(asset: asset).copyCGImage(at: .zero, actualTime: nil)
  else { return nil }
  return RecordingResult(
    video: video, durationMs: min(duration, RecordingLimits.durationMs.upperBound),
    width: Int(track.naturalSize.width), height: Int(track.naturalSize.height), poster: poster, frames: [])
}
func storeRecording(_ result: RecordingResult, poster: URL) throws {
  try writePNG(result.poster, to: poster)
  let sides = videoSidecars(poster)
  try? fm.removeItem(at: sides[0])
  try fm.moveItem(at: result.video, to: sides[0])
  try? fm.removeItem(at: sides[1])
  try fm.createDirectory(at: sides[1], withIntermediateDirectories: true)
  var frames: [VideoInfo.Frame] = []
  for (offset, frame) in result.frames.enumerated() {
    let name = "\(offset+1).png"
    // The video is worth more than one of its key frames.
    if bestEffort("key frame write", { try writePNG(frame.image, to: sides[1].appendingPathComponent(name)) }) {
      frames.append(.init(file: name, ms: frame.ms))
    }
  }
  try JSONEncoder().encode(
    VideoInfo(
      durationMs: result.durationMs, width: result.width, height: result.height, frames: frames,
      startedAtMs: result.startedAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) })
  ).write(to: sides[1].appendingPathComponent("video.json"), options: .atomic)
  // Without it the cloud version is computed later; the recording itself is stored.
  if let cloud = result.cloud {
    let target = videoCloudVersion(poster)
    bestEffort("cloud video move") {
      try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try fm.moveItem(at: cloud, to: target)
    }
  }
  let elementsFile = videoElementsSidecar(poster)
  try? fm.removeItem(at: elementsFile)
  // Page selectors and texts: readable only by the owner, like the browser context. Without it the video stays as it is.
  if let elements = result.elements,
    !fm.createFile(atPath: elementsFile.path, contents: elements, attributes: [.posixPermissions: 0o600])
  {
    NSLog("Element track not saved next to the recording")
  }
  guard !result.clicks.isEmpty else { return }
  // The rings are on from the start.
  bestEffort("rings of recorded clicks") { try switchVideoClicks(result.clicks, poster: poster) }
  bestEffort("recorded clicks") {
    try writeVideoClicks(
      result.clicks, .init(width: result.width, height: result.height, durationMs: result.durationMs), poster: poster)
  }
}
func writePNG(_ image: CGImage, to url: URL) throws {
  guard let target = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    throw NSError(domain: "ScreenshotNote", code: 43)
  }
  CGImageDestinationAddImage(target, image, nil)
  guard CGImageDestinationFinalize(target) else { throw NSError(domain: "ScreenshotNote", code: 43) }
}

/// Video metadata from the server: video length and size, frames downloaded and sorted by time (file `N.png` from frame-N).
func remoteVideoInfo(_ attachments: [RemoteNote.Image.Attachment], downloaded: Set<String>) -> VideoInfo? {
  guard let video = attachments.first(where: { $0.kind == "video" })?.media, let duration = video.duration_ms,
    let width = video.width, let height = video.height,
    RecordingLimits.durationMs.contains(duration)
  else { return nil }
  let frames = attachments.compactMap { item -> VideoInfo.Frame? in
    guard downloaded.contains(item.kind),
      let number = item.kind.range(of: "^frame-\(RecordingLimits.frameNumber)$", options: .regularExpression).map({
        _ in
        item.kind.dropFirst(6)
      }),
      let ms = item.media?.timestamp_ms, (0...RecordingLimits.durationMs.upperBound).contains(ms)
    else { return nil }
    return .init(file: "\(number).png", ms: ms)
  }.sorted { $0.ms < $1.ms }
  return VideoInfo(durationMs: duration, width: width, height: height, frames: frames, startedAtMs: video.started_at_ms)
}
/// Files that travel with an image in assets/ as `<name>.<ext>`: page context, HAR, video, key frames, element positions,
/// annotation layer, clicks.
let assetSidecarExtensions =
  ["context.json", "har", "mp4", "frames", videoElementsExtension] + videoLayerExtensions + [videoClicksExtension]
/// A name in assets/ is taken by an image (`ext`) or by any file that travels with one (`assetSidecarExtensions`).
func assetStemTaken(_ assets: URL, _ stem: String, ext: String = "png") -> Bool {
  ([ext] + assetSidecarExtensions).contains {
    fm.fileExists(atPath: assets.appendingPathComponent(stem + "." + $0).path)
  }
}
