import AVFoundation
import AVKit
import AppKit

/// The original recording and key frames without annotations (`video.mp4`, `N.png`) for later edits.
/// They sit in the screenshots folder, so copying and removing the item take them along; export to assets/ leaves them out.
func videoOriginals(_ poster: URL) -> URL {
  videoSidecars(poster)[1].appendingPathComponent("original", isDirectory: true)
}

/// Prepares the video and key frames with annotations in a temporary folder next to the item; does not change the item.
/// Returns nil without annotations (commit then restores the original recording). Slow, called off the main thread.
/// `bound` annotations follow their page element frame by frame (ADR 0007); `overlay` is the same over the whole video.
func prepareVideoAnnotations(poster: URL, overlay: CGImage?, bound: VideoBoundMarks? = nil) throws -> URL? {
  guard let overlay else { return nil }
  let sides = videoSidecars(poster)
  let originals = videoOriginals(poster)
  let clean = fm.fileExists(atPath: originals.path)
  // Outside the working folder: nothing stays in the draft after a crash.
  let staging = fm.temporaryDirectory.appendingPathComponent(
    "ScreenshotNote-video-annotations-\(UUID().uuidString)", isDirectory: true)
  try fm.createDirectory(at: staging, withIntermediateDirectories: false)
  do {
    let source = clean ? originals.appendingPathComponent("video.mp4") : sides[0]
    let output = staging.appendingPathComponent("video.mp4")
    try burnVideoOverlay(overlay, bound: bound, source: source, to: output)
    // The redrawn image can carry more data; over the cloud limit it is encoded again at a lower bitrate.
    // An HEVC recording gets its cloud version later, a video too long for the cloud stays local.
    if !needsCloudVersion(output), (readVideoInfo(sides[1])?.durationMs ?? 0) <= CloudAttachment.videoDurationMs,
      let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > CloudAttachment.videoLimit
    {
      try burnVideoOverlay(
        overlay, bound: bound, source: source, to: output,
        bitrate: Int(Double(RecordingLimits.bitrate) * Double(CloudAttachment.videoLimit) * 0.85 / Double(size)))
    }
    for frame in readVideoInfo(sides[1])?.frames ?? [] {
      let file = (clean ? originals : sides[1]).appendingPathComponent(frame.file)
      // An unreadable frame stops the edit; otherwise it would keep the old annotations.
      guard let data = try? Data(contentsOf: file), let image = NSBitmapImageRep(data: data)?.cgImage,
        let context = CGContext(
          data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else {
        throw NSError(
          domain: "ScreenshotNote", code: 46,
          userInfo: [NSLocalizedDescriptionKey: L("annotations.video.notAddAnnotationsVideo")])
      }
      let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
      context.draw(image, in: rect)
      context.draw(overlay, in: rect)
      bound?.draw(in: context, width: image.width, height: image.height, at: Double(frame.ms))
      guard let burned = context.makeImage() else {
        throw NSError(
          domain: "ScreenshotNote", code: 46,
          userInfo: [NSLocalizedDescriptionKey: L("annotations.video.notAddAnnotationsVideo")])
      }
      try writePNG(burned, to: staging.appendingPathComponent(frame.file))
    }
  } catch {
    try? fm.removeItem(at: staging)
    throw error
  }
  return staging
}

/// Swaps the prepared files with the item; the original recording and frames are parked first. nil restores the original recording.
/// On error it puts the item back to its state before the call.
func commitVideoAnnotations(poster: URL, prepared: URL?) throws {
  let sides = videoSidecars(poster)
  let originals = videoOriginals(poster)
  func target(_ name: String) -> URL { name == "video.mp4" ? sides[0] : sides[1].appendingPathComponent(name) }
  func names(_ folder: URL) throws -> [String] {
    try fm.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }
  }
  if prepared == nil && !fm.fileExists(atPath: originals.path) { return }
  // The cloud version shows the video before this edit (annotations may cover something up); it is computed again.
  let cloud = videoCloudVersion(poster)
  if fm.fileExists(atPath: cloud.path) { try fm.removeItem(at: cloud) }
  let backup = sides[1].appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true)
  try fm.createDirectory(at: backup, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: backup) }
  var replaced: [String] = []
  var createdOriginals = false
  // The current file goes to the backup, the new one takes its place.
  func place(_ name: String, from source: URL, copy: Bool) throws {
    if fm.fileExists(atPath: target(name).path) {
      try fm.moveItem(at: target(name), to: backup.appendingPathComponent(name))
    }
    replaced.append(name)
    if copy { try fm.copyItem(at: source, to: target(name)) } else { try fm.moveItem(at: source, to: target(name)) }
  }
  do {
    if let prepared {
      let files = try names(prepared)
      if !fm.fileExists(atPath: originals.path) {
        let staging = sides[1].appendingPathComponent(".original-\(UUID().uuidString)", isDirectory: true)
        do {
          try fm.createDirectory(at: staging, withIntermediateDirectories: false)
          for name in files where fm.fileExists(atPath: target(name).path) {
            try fm.copyItem(at: target(name), to: staging.appendingPathComponent(name))
          }
          try fm.moveItem(at: staging, to: originals)
          createdOriginals = true
        } catch {
          try? fm.removeItem(at: staging)
          throw error
        }
      }
      for name in files { try place(name, from: prepared.appendingPathComponent(name), copy: false) }
      try? fm.removeItem(at: prepared)
    } else {
      // Copy: the parked original stays until all files are restored.
      for name in try names(originals) { try place(name, from: originals.appendingPathComponent(name), copy: true) }
      // Moving to the backup is one step; only the defer deletes it after success.
      try fm.moveItem(at: originals, to: backup.appendingPathComponent("original", isDirectory: true))
    }
  } catch {
    for name in replaced.reversed() {
      try? fm.removeItem(at: target(name))
      try? fm.moveItem(at: backup.appendingPathComponent(name), to: target(name))
    }
    if createdOriginals { try? fm.removeItem(at: originals) }
    throw error
  }
}

/// Redraws every frame with the transparent annotation image over the whole picture. An HEVC recording keeps its quality;
/// `bitrate` applies to an H.264 video, which goes to the cloud as it is.
/// `bound` annotations are drawn at their place at the frame's time (presentation time minus the first frame's).
func burnVideoOverlay(
  _ overlay: CGImage, bound: VideoBoundMarks? = nil, source: URL, to output: URL, bitrate: Int = RecordingLimits.bitrate
) throws {
  func failure(_ error: Error? = nil) -> Error {
    error
      ?? NSError(
        domain: "ScreenshotNote", code: 46,
        userInfo: [NSLocalizedDescriptionKey: L("annotations.video.notAddAnnotationsVideo")])
  }
  let asset = AVURLAsset(url: source)
  guard let track = asset.tracks(withMediaType: .video).first else { throw failure() }
  let reader = try AVAssetReader(asset: asset)
  let frames = AVAssetReaderTrackOutput(
    track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
  // The decoded frame is drawn into; a private copy does not touch shared buffers.
  frames.alwaysCopiesSampleData = true
  guard reader.canAdd(frames) else { throw failure() }
  reader.add(frames)
  let width = Int(track.naturalSize.width)
  let height = Int(track.naturalSize.height)
  try? fm.removeItem(at: output)
  let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
  let fps = max(1, Int32(track.nominalFrameRate.rounded()))
  let input = AVAssetWriterInput(
    mediaType: .video,
    outputSettings: needsCloudVersion(source)
      ? supportedVideoSettings(
        localVideoSettings(width: width, height: height, fps: fps), writer: writer,
        bitrate: width * height * Int(fps) / 10)
      : recordingVideoSettings(width: width, height: height, bitrate: bitrate))
  input.expectsMediaDataInRealTime = false
  input.transform = track.preferredTransform
  let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
  guard writer.canAdd(input) else { throw failure() }
  writer.add(input)
  writer.shouldOptimizeForNetworkUse = true
  guard reader.startReading() else { throw failure(reader.error) }
  guard writer.startWriting() else {
    reader.cancelReading()
    throw failure(writer.error)
  }
  var started = false
  var start = CMTime.zero
  do {
    while let sample = frames.copyNextSampleBuffer() {
      try autoreleasepool {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let time = sample.presentationTimeStamp
        if !started {
          writer.startSession(atSourceTime: time)
          started = true
          start = time
        }
        CVPixelBufferLockBaseAddress(pixels, [])
        let context = CGContext(
          data: CVPixelBufferGetBaseAddress(pixels), width: CVPixelBufferGetWidth(pixels),
          height: CVPixelBufferGetHeight(pixels), bitsPerComponent: 8,
          bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.draw(
          overlay, in: CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels)))
        if let context, let bound {
          bound.draw(
            in: context, width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels),
            at: CMTimeSubtract(time, start).seconds * 1000)
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        guard context != nil else { throw failure() }
        // Writing is not real time: wait until the encoder takes the next frame.
        while !input.isReadyForMoreMediaData {
          guard writer.status == .writing else { throw failure(writer.error) }
          usleep(2000)
        }
        guard adaptor.append(pixels, withPresentationTime: time) else { throw failure(writer.error) }
      }
    }
    guard reader.status == .completed, started else { throw failure(reader.error) }
  } catch {
    reader.cancelReading()
    writer.cancelWriting()
    try? fm.removeItem(at: output)
    throw error
  }
  input.markAsFinished()
  writer.endSession(atSourceTime: CMTimeRangeGetEnd(track.timeRange))
  let done = DispatchSemaphore(value: 0)
  writer.finishWriting { done.signal() }
  done.wait()
  guard writer.status == .completed else {
    try? fm.removeItem(at: output)
    throw failure(writer.error)
  }
}

/// Player under the annotation canvas: the video picture, a play/pause button and a timeline.
final class VideoAnnotationPlayer: NSObject {
  let player: AVPlayer
  let view = AVPlayerView()
  let playButton = AppButton()
  let timeline = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
  private let durationMs: Int
  private var timeObserver: Any?
  /// Current time in ms while playing and after a seek (bound annotations follow it).
  var onTime: ((Double) -> Void)?
  private var endObserver: NSObjectProtocol?
  init(source: URL, durationMs: Int) {
    player = AVPlayer(url: source)
    self.durationMs = max(1, durationMs)
    player.actionAtItemEnd = .pause
    super.init()
    view.controlsStyle = .none
    view.videoGravity = .resizeAspect
    view.player = player
    view.setAccessibilityLabel(L("annotations.video.video"))
    playButton.role = .quiet
    playButton.imagePosition = .imageOnly
    updateButton()
    playButton.target = self
    playButton.action = #selector(toggle)
    playButton.toolTip = L("annotations.video.playPauseVideo")
    playButton.setAccessibilityLabel(playButton.toolTip)
    timeline.target = self
    timeline.action = #selector(seek(_:))
    timeline.isContinuous = true
    timeline.toolTip = L("annotations.video.videoPosition")
    timeline.setAccessibilityLabel(timeline.toolTip)
    // 30 updates a second: bound annotations move smoothly with the picture.
    timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) {
      [weak self] time in self?.update(time)
    }
    endObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main
    ) { [weak self] _ in
      self?.player.seek(to: .zero)
      self?.updateButton()
    }
  }
  var playing: Bool { player.rate != 0 }
  @objc func toggle() {
    if playing { player.pause() } else { player.play() }
    updateButton()
  }
  @objc func seek(_ sender: NSSlider) {
    player.pause()
    updateButton()
    player.seek(
      to: CMTime(value: CMTimeValue(sender.doubleValue * Double(durationMs)), timescale: 1000), toleranceBefore: .zero,
      toleranceAfter: .zero)
  }
  private func update(_ time: CMTime) {
    guard time.isNumeric else { return }
    timeline.doubleValue = min(1, max(0, time.seconds * 1000 / Double(durationMs)))
    onTime?(time.seconds * 1000)
  }
  private func updateButton() {
    playButton.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill", accessibilityDescription: nil)
  }
  /// Stops playback and releases the observers; called when the editor closes.
  func stop() {
    player.pause()
    if let timeObserver { player.removeTimeObserver(timeObserver) }
    timeObserver = nil
    if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    endObserver = nil
  }
}
