import AVFoundation
import AppKit
import BridgeWire
import CoreImage
import ScreenCaptureKit
import UniformTypeIdentifiers
import VideoToolbox

/// Video limits as decided in issue #32 (web #85 re-checks them).
public enum RecordingLimits {
  static let fps: Int32 = 20
  static let maxSide = 1920
  // Average 1.75 Mbit/s, a 2 Mbit/s cap limits peaks; a video over 16 MiB is refused by the cloud with a message.
  static let bitrate = 1_750_000
  static let peakBytesPerSecond = 250_000
  /// Lengths offered by Shortcuts (RecordingLength) and the CLI (--seconds); the longest is the hard limit.
  public static let lengths = [5, 10, 15, 30, 45, 60]
  static let maxDuration = TimeInterval(lengths.last!)
  static let maxFrames = 12
  static let countdowns = [3, 5, 10]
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

/// Output size in pixels: longer side at most `maxSide`, even values for H.264.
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
  var values = [UInt8](repeating: 0, count: columns * rows)
  guard width > 0, height > 0 else { return values }
  for row in 0..<rows {
    let y = min(height - 1, (row * height + height / 2) / rows)
    for column in 0..<columns {
      let x = min(width - 1, (column * width + width / 2) / columns)
      let pixel = base.advanced(by: y * bytesPerRow + x * 4).assumingMemoryBound(to: UInt8.self)
      values[row * columns + column] = UInt8((Int(pixel[2]) * 77 + Int(pixel[1]) * 150 + Int(pixel[0]) * 29) >> 8)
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
    if frames.count > limit, let weakest = frames.indices.dropFirst().min(by: { frames[$0].score < frames[$1].score }) {
      frames.remove(at: weakest)
    }
    return true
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
}

/// Monotonic host clock in seconds; the clock of the stream's sample times.
func hostSeconds() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

/// H.264: average bitrate, per-second cap and a key frame every 3 s.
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

/// Records the screen, a window or a region to MP4 (H.264, 20 fps, ~1.75 Mbit/s).
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  private let queue = DispatchQueue(label: AppEnvironment.current.identifier("recording"))
  private let writer: AVAssetWriter
  private let input: AVAssetWriterInput
  private var stream: SCStream?
  private var start: CMTime?
  private var selector = KeyFrameSelector<CGImage>()
  private var failure: Error?
  private var stopped = false
  private var startedAt: Date?
  private static let images = CIContext(options: [.cacheIntermediates: false])
  let output: URL
  let width: Int
  let height: Int
  /// Recorded area in global points; nil for a window recording (the area follows the window).
  let region: CGRect?
  /// Recording length for frames and the video end; at most RecordingLimits.maxDuration.
  let limit: TimeInterval
  /// Called on the main thread on a stream error.
  var onFailure: ((Error) -> Void)?

  init(
    output: URL, width: Int, height: Int, limit: TimeInterval = RecordingLimits.maxDuration, region: CGRect? = nil
  ) throws {
    self.output = output
    self.region = region
    self.width = width
    self.height = height
    self.limit = min(max(limit, 1), RecordingLimits.maxDuration)
    try? FileManager.default.removeItem(at: output)
    writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
    input = AVAssetWriterInput(mediaType: .video, outputSettings: recordingVideoSettings(width: width, height: height))
    input.expectsMediaDataInRealTime = true
    writer.shouldOptimizeForNetworkUse = true
    guard writer.canAdd(input) else {
      throw NSError(
        domain: "ScreenshotNote", code: 40,
        userInfo: [NSLocalizedDescriptionKey: L("capture.recording.videoRecordingNotPrepared")])
    }
    writer.add(input)
  }

  func begin(filter: SCContentFilter, sourceRect: CGRect?) async throws {
    let configuration = SCStreamConfiguration()
    configuration.width = width
    configuration.height = height
    configuration.minimumFrameInterval = CMTime(value: 1, timescale: RecordingLimits.fps)
    configuration.pixelFormat = kCVPixelFormatType_32BGRA
    configuration.showsCursor = true
    configuration.queueDepth = 5
    if let sourceRect { configuration.sourceRect = sourceRect }
    let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    self.stream = stream
    try await stream.startCapture()
  }

  func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .screen, !stopped, buffer.isValid, let pixels = buffer.imageBuffer,
      let info =
        (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?
        .first,
      let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete
    else { return }
    let time = buffer.presentationTimeStamp
    if start == nil {
      guard writer.startWriting() else {
        failure = writer.error
        return
      }
      writer.startSession(atSourceTime: time)
      start = time
      // Real time of the first frame for the browser context timeline.
      startedAt = Date().addingTimeInterval(-(CMClockGetTime(CMClockGetHostTimeClock()) - time).seconds)
    }
    guard let start else { return }
    let ms = Int(((time - start).seconds * 1000).rounded())
    guard ms <= Int(limit * 1000) else { return }
    if input.isReadyForMoreMediaData, !input.append(buffer) { failure = writer.error }
    CVPixelBufferLockBaseAddress(pixels, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pixels) else { return }
    let signature = sceneSignature(
      bgra: base, width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels),
      bytesPerRow: CVPixelBufferGetBytesPerRow(pixels))
    selector.offer(ms: ms, signature: signature) {
      let image = CIImage(cvPixelBuffer: pixels)
      return Self.images.createCGImage(image, from: image.extent)
    }
  }
  func stream(_ stream: SCStream, didStopWithError error: Error) {
    queue.async { self.failure = error }
    DispatchQueue.main.async { self.onFailure?(error) }
  }

  /// Ends the recording; the length is the time from the first frame to the stop (at most 60 s).
  func finish() async throws -> RecordingResult {
    try? await stream?.stopCapture()
    let (start, failure, frames, startedAt) = queue.sync {
      stopped = true
      return (self.start, self.failure, selector.frames, self.startedAt)
    }
    guard let start, let first = frames.first, writer.status == .writing else {
      if writer.status == .writing { writer.cancelWriting() }
      try? FileManager.default.removeItem(at: output)
      throw failure
        ?? NSError(
          domain: "ScreenshotNote", code: 41,
          userInfo: [NSLocalizedDescriptionKey: L("capture.recording.recordingContainsNoFrames")])
    }
    let now = CMClockGetTime(CMClockGetHostTimeClock())
    let end = CMTimeMinimum(now, start + CMTime(seconds: limit, preferredTimescale: 600))
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTimeMaximum(end, start + CMTime(value: 1, timescale: RecordingLimits.fps)))
    await writer.finishWriting()
    guard writer.status == .completed else {
      try? FileManager.default.removeItem(at: output)
      throw writer.error ?? failure ?? NSError(domain: "ScreenshotNote", code: 42)
    }
    let duration = Int(
      ((CMTimeMaximum(end, start + CMTime(value: 1, timescale: RecordingLimits.fps)) - start).seconds * 1000).rounded())
    return RecordingResult(
      video: output, durationMs: duration, width: width, height: height, poster: first.frame,
      frames: frames.map { ($0.ms, $0.frame) }, startedAt: startedAt, region: region, firstFrame: start.seconds)
  }
  func cancel() {
    Task {
      try? await stream?.stopCapture()
      queue.sync { stopped = true }
      if writer.status == .writing { writer.cancelWriting() }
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
}
/// An item's video lies next to its poster: `<poster>.mp4`, the folder `<poster>.frames/` with PNG frames and video.json
/// and the optional element track `<poster>.elements.json` (ADR 0007).
func videoSidecars(_ image: URL) -> [URL] {
  [image.appendingPathExtension("mp4"), image.appendingPathExtension("frames"), videoElementsSidecar(image)]
}
/// Extension of the element sidecar (ADR 0007): `<poster>.elements.json`, `assets/<name>.elements.json`.
let videoElementsExtension = "elements.json"
func videoElementsSidecar(_ image: URL) -> URL { image.appendingPathExtension(videoElementsExtension) }
func assetElementsFile(_ assets: URL, _ image: String) -> URL {
  assets.appendingPathComponent((image as NSString).deletingPathExtension + "." + videoElementsExtension)
}
/// The same files in assets/: `<name>.mp4`, `<name>.frames/` and `<name>.elements.json` next to `<name>.png`.
func assetVideoFiles(_ assets: URL, _ image: String) -> [URL] {
  let base = (image as NSString).deletingPathExtension
  return [
    assets.appendingPathComponent(base + ".mp4"), assets.appendingPathComponent(base + ".frames", isDirectory: true),
    assetElementsFile(assets, image),
  ]
}
/// Video metadata from the frames directory; invalid data = nil (the item then stays an image).
func readVideoInfo(_ frames: URL) -> VideoInfo? {
  guard let data = try? boundedData(frames.appendingPathComponent("video.json"), max: 64 * 1024),
    let info = try? JSONDecoder().decode(VideoInfo.self, from: data),
    (1...Int(RecordingLimits.maxDuration * 1000 + 500)).contains(info.durationMs),
    info.frames.count <= RecordingLimits.maxFrames,
    info.frames.allSatisfy({
      $0.file.range(of: "^([1-9]|1[0-2])\\.png$", options: .regularExpression) != nil && (0...60500).contains($0.ms)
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
    try writePNG(frame.image, to: sides[1].appendingPathComponent(name))
    frames.append(.init(file: name, ms: frame.ms))
  }
  try JSONEncoder().encode(
    VideoInfo(
      durationMs: result.durationMs, width: result.width, height: result.height, frames: frames,
      startedAtMs: result.startedAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) })
  ).write(to: sides[1].appendingPathComponent("video.json"), options: .atomic)
  let elementsFile = videoElementsSidecar(poster)
  try? fm.removeItem(at: elementsFile)
  // Page selectors and texts: readable only by the owner, like the browser context. Without it the video stays as it is.
  if let elements = result.elements,
    !fm.createFile(atPath: elementsFile.path, contents: elements, attributes: [.posixPermissions: 0o600])
  {
    NSLog("Element track not saved next to the recording")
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
    (1...Int(RecordingLimits.maxDuration * 1000 + 500)).contains(duration)
  else { return nil }
  let frames = attachments.compactMap { item -> VideoInfo.Frame? in
    guard downloaded.contains(item.kind),
      let number = item.kind.range(of: "^frame-([1-9]|1[0-2])$", options: .regularExpression).map({ _ in
        item.kind.dropFirst(6)
      }),
      let ms = item.media?.timestamp_ms, (0...60500).contains(ms)
    else { return nil }
    return .init(file: "\(number).png", ms: ms)
  }.sorted { $0.ms < $1.ms }
  return VideoInfo(durationMs: duration, width: width, height: height, frames: frames, startedAtMs: video.started_at_ms)
}
/// Files that travel with an image in assets/ as `<name>.<ext>`: page context, HAR, video, key frames, element positions.
let assetSidecarExtensions = ["context.json", "har", "mp4", "frames", videoElementsExtension]
/// A name in assets/ is taken by an image (`ext`) or by any file that travels with one (`assetSidecarExtensions`).
func assetStemTaken(_ assets: URL, _ stem: String, ext: String = "png") -> Bool {
  ([ext] + assetSidecarExtensions).contains {
    fm.fileExists(atPath: assets.appendingPathComponent(stem + "." + $0).path)
  }
}
