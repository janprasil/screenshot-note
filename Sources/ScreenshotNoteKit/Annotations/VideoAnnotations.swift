import AVFoundation
import AVKit
import AppKit

/// What the item had before its annotations: key frames (`N.png`) and the layer of a reopened session. Items annotated by
/// older versions have the clean `video.mp4` here too, because their MP4 has the annotations burned in; the next edit
/// moves it back. They sit in the frames folder, so copying and removing the item take them along; assets/ leaves them out.
func videoOriginals(_ poster: URL) -> URL {
  videoSidecars(poster)[1].appendingPathComponent("original", isDirectory: true)
}
private func parkedRecording(_ poster: URL) -> URL { videoOriginals(poster).appendingPathComponent("video.mp4") }
/// Annotated by an older version: the MP4 already shows the annotations, so no layer may be drawn over it.
func hasBurnedAnnotations(_ poster: URL) -> Bool { fm.fileExists(atPath: parkedRecording(poster).path) }
/// The recording without annotations.
func cleanVideo(_ poster: URL) -> URL {
  hasBurnedAnnotations(poster) ? parkedRecording(poster) : videoSidecars(poster)[0]
}
func videoAnnotationFailure() -> Error {
  NSError(
    domain: "ScreenshotNote", code: 46,
    userInfo: [NSLocalizedDescriptionKey: L("annotations.video.notAddAnnotationsVideo")])
}

/// Prepares the layer and the key frames with annotations in a temporary folder; neither the item nor its MP4 changes.
/// Returns nil without annotations (commit then restores the state before them). Slow, called off the main thread.
/// `layer` = the canvas annotations, `annotations` = the same for the JSON. What the item had before them stays under them.
func prepareVideoAnnotations(poster: URL, annotations: [VideoAnnotations.Item], layer: VideoLayer) throws -> URL? {
  if annotations.isEmpty { return nil }
  let sides = videoSidecars(poster)
  guard let info = readVideoInfo(sides[1]) else { throw videoAnnotationFailure() }
  let originals = videoOriginals(poster)
  let clean = fm.fileExists(atPath: originals.path)
  let under = try VideoLayerFiles.under(poster)
  // Outside the working folder: nothing stays in the draft after a crash.
  let staging = fm.temporaryDirectory.appendingPathComponent(
    "ScreenshotNote-video-annotations-\(UUID().uuidString)", isDirectory: true)
  try fm.createDirectory(at: staging, withIntermediateDirectories: false)
  do {
    let size = CGSize(width: info.width, height: info.height)
    let pictures = [under.map { VideoLayer($0, poster: poster).overlay } ?? nil, layer.overlay].compactMap { $0 }
    if !pictures.isEmpty {
      let picture = try drawnLayer(size) { context in
        for picture in pictures { context.draw(picture, in: CGRect(origin: .zero, size: size)) }
      }
      try writePNG(picture, to: staging.appendingPathComponent(videoLayerExtensions[0]))
    }
    try VideoAnnotations(
      video: .init(width: info.width, height: info.height, durationMs: info.durationMs),
      annotations: (under?.annotations?.annotations ?? []) + annotations
    ).data().write(to: staging.appendingPathComponent(videoLayerExtensions[1]))
    for frame in info.frames {
      let file = (clean ? originals : sides[1]).appendingPathComponent(frame.file)
      // An unreadable frame stops the edit; otherwise it would keep the old annotations.
      guard let data = try? Data(contentsOf: file), let image = NSBitmapImageRep(data: data)?.cgImage else {
        throw videoAnnotationFailure()
      }
      let size = CGSize(width: image.width, height: image.height)
      let burned = try drawnLayer(size) {
        $0.draw(image, in: CGRect(origin: .zero, size: size))
        layer.draw(in: $0, size: size, at: Double(frame.ms))
      }
      try writePNG(burned, to: staging.appendingPathComponent(frame.file))
    }
  } catch {
    try? fm.removeItem(at: staging)
    throw error
  }
  return staging
}

/// Leftovers of an interrupted commit in the frames folder.
func interruptedVideoCommit(_ poster: URL) -> [URL] {
  let frames = videoSidecars(poster)[1]
  return ((try? fm.contentsOfDirectory(atPath: frames.path)) ?? []).filter {
    $0.hasPrefix(".backup-") || $0.hasPrefix(".original-")
  }.map { frames.appendingPathComponent($0) }
}

/// Swaps the prepared layer and key frames with the item; what it had before is parked first. nil restores that state.
/// A video with burned annotations gets its clean recording back as the last step, one rename: until then the player
/// ignores the layer, so annotations are never drawn twice and the recording is never missing.
/// On error it puts the item back to its state before the call.
func commitVideoAnnotations(poster: URL, prepared: URL?) throws {
  let sides = videoSidecars(poster)
  let originals = videoOriginals(poster)
  func target(_ name: String) -> URL {
    videoLayerExtensions.firstIndex(of: name).map { sides[3 + $0] } ?? sides[1].appendingPathComponent(name)
  }
  let exists: (URL) -> Bool = { fm.fileExists(atPath: $0.path) }
  if prepared == nil && !exists(originals) { return }
  for leftover in interruptedVideoCommit(poster) { try fm.removeItem(at: leftover) }
  let source = prepared ?? originals
  // The layer files always: one that is not in `source` goes away.
  let names = Set(
    try fm.contentsOfDirectory(atPath: source.path).filter { !$0.hasPrefix(".") && $0 != "video.mp4" }
  ).union(videoLayerExtensions).sorted()
  let backup = sides[1].appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true)
  try fm.createDirectory(at: backup, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: backup) }
  var replaced: [String] = []
  var createdOriginals = false
  do {
    if !exists(originals) {
      let staging = sides[1].appendingPathComponent(".original-\(UUID().uuidString)", isDirectory: true)
      do {
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        for name in names where exists(target(name)) {
          try fm.copyItem(at: target(name), to: staging.appendingPathComponent(name))
        }
        try fm.moveItem(at: staging, to: originals)
        createdOriginals = true
      } catch {
        try? fm.removeItem(at: staging)
        throw error
      }
    }
    for name in names {
      let (new, old) = (source.appendingPathComponent(name), target(name))
      if exists(old) { try fm.copyItem(at: old, to: backup.appendingPathComponent(name)) }
      replaced.append(name)
      if exists(new) {
        try Data(contentsOf: new).write(to: old, options: .atomic)
        if name == videoLayerExtensions[1] {
          try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: old.path)
        }
      } else if exists(old) {
        try fm.removeItem(at: old)
      }
    }
    if hasBurnedAnnotations(poster) {
      // Its cloud version, if any, was made of the burned video.
      if exists(videoCloudVersion(poster)) { try fm.removeItem(at: videoCloudVersion(poster)) }
      guard rename(parkedRecording(poster).path, sides[0].path) == 0 else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: sides[0].path])
      }
    }
  } catch {
    for name in replaced.reversed() {
      try? fm.removeItem(at: target(name))
      try? fm.moveItem(at: backup.appendingPathComponent(name), to: target(name))
    }
    if createdOriginals { try? fm.removeItem(at: originals) }
    throw error
  }
  // A leftover does no harm: it equals the restored state.
  try? fm.removeItem(at: prepared ?? originals)
}

/// The only video with burned annotations: a copy the user exports. An unfinished file never appears at `target`.
func exportVideoWithAnnotations(poster: URL, to target: URL, cancelled: @escaping () -> Bool = { false }) throws {
  guard let layer = VideoLayer(poster: poster) else { throw videoAnnotationFailure() }
  let folder = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
  defer { try? fm.removeItem(at: folder) }
  let output = folder.appendingPathComponent("video.mp4")
  try burnVideoOverlay(layer, source: videoSidecars(poster)[0], to: output, cancelled: cancelled)
  guard rename(output.path, target.path) == 0 else {
    throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path])
  }
}

/// Redraws every frame with the annotation layer, only for the export with annotations. An HEVC recording keeps its quality.
/// Bound annotations are drawn at their place at the frame's time (presentation time minus the first frame's).
func burnVideoOverlay(
  _ layer: VideoLayer, source: URL, to output: URL, cancelled: () -> Bool = { false }
) throws {
  func failure(_ error: Error? = nil) -> Error { error ?? videoAnnotationFailure() }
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
      ? localVideoSettings(width: width, height: height, fps: fps, writer: writer)
      : recordingVideoSettings(width: width, height: height))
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
      if cancelled() { throw CancellationError() }
      try autoreleasepool {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let time = sample.presentationTimeStamp
        if !started {
          writer.startSession(atSourceTime: time)
          started = true
          start = time
        }
        try layer.draw(into: pixels, at: CMTimeSubtract(time, start).seconds * 1000)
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

/// Player of the annotation editor and of an annotated video: the video picture, a play/pause button and a timeline.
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

/// Plays a video with its annotation layer and exports a copy with the annotations burned in.
final class AnnotatedVideoDialog: ModalDialog {
  private final class Export: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    var cancelled: Bool { lock.withLock { stopped } }
    func cancel() { lock.withLock { stopped = true } }
  }
  private var poster: URL!
  private var export: Export?
  private var exportButton: AppButton!
  private let progress = NSProgressIndicator()

  func run(poster: URL, layer: VideoLayer, info: VideoInfo) {
    self.poster = poster
    let available = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame.size ?? NSSize(width: 1200, height: 850)
    let video = NSSize(width: max(1, info.width), height: max(1, info.height))
    let size = annotationWindowSize(image: video, available: available)
    let (w, h) = (size.width, size.height)
    makeWindow(width: w, height: h)
    window.title = L("annotations.video.video")
    let root = installDesignRoot(window, headerHeight: 62, showClose: false)
    root.addSubview(
      designLabel(
        L("annotations.video.video"), NSRect(x: 20, y: h - 47, width: w - 40, height: 32), size: 17, weight: .semibold))
    let area = NSRect(x: 16, y: 65, width: w - 32, height: h - 131)
    let factor = min(area.width / video.width, area.height / video.height)
    let picture = NSSize(width: video.width * factor, height: video.height * factor)
    let player = VideoAnnotationPlayer(source: videoSidecars(poster)[0], durationMs: info.durationMs)
    defer { player.stop() }
    let marks = VideoLayerView(layer)
    player.onTime = { [weak marks] in marks?.time = $0 }
    for view in [player.view, marks] {
      view.frame = NSRect(
        x: area.midX - picture.width / 2, y: area.midY - picture.height / 2, width: picture.width,
        height: picture.height)
      root.addSubview(view)
    }
    let close = styledButton(
      L("common.close"), role: .quiet, frame: NSRect(x: 20, y: 18, width: 100, height: 34), target: self,
      action: #selector(cancel))
    close.keyEquivalent = "\u{1b}"
    root.addSubview(close)
    player.playButton.frame = NSRect(x: 132, y: 18, width: 36, height: 34)
    root.addSubview(player.playButton)
    player.timeline.frame = NSRect(x: 178, y: 24, width: max(40, w - 480), height: 22)
    root.addSubview(player.timeline)
    progress.style = .spinning
    progress.controlSize = .small
    progress.isDisplayedWhenStopped = false
    progress.frame = NSRect(x: w - 290, y: 27, width: 16, height: 16)
    progress.setAccessibilityLabel(L("annotations.addingAnnotationsVideoEllipsis"))
    root.addSubview(progress)
    exportButton = styledButton(
      L("annotations.video.exportEllipsis"), role: .primary, frame: NSRect(x: w - 260, y: 18, width: 240, height: 34),
      target: self, action: #selector(exportOrStop))
    root.addSubview(exportButton)
    presentScreenshotPanel(window)
    _ = runModal(export: "annotated-video")
  }
  @objc private func exportOrStop() {
    if let export { return export.cancel() }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.mpeg4Movie]
    panel.nameFieldStringValue = L("annotations.video.video") + ".mp4"
    guard panel.runModal() == .OK, let target = panel.url else { return }
    let export = Export()
    self.export = export
    exportButton.title = L("annotations.video.cancelExport")
    progress.startAnimation(nil)
    let poster = poster!
    // Off the main thread: ten minutes of video take a while and the window stays usable.
    DispatchQueue.global(qos: .userInitiated).async {
      let result = Result {
        try exportVideoWithAnnotations(poster: poster, to: target, cancelled: { export.cancelled })
      }
      DispatchQueue.main.async { [weak self] in
        self?.export = nil
        self?.exportButton.title = L("annotations.video.exportEllipsis")
        self?.progress.stopAnimation(nil)
        switch result {
        case .success: NSWorkspace.shared.activateFileViewerSelecting([target])
        case .failure(let error): if !export.cancelled { showError(error.localizedDescription) }
        }
      }
    }
  }
  /// The item may go away with the composer, so closing ends the export too.
  override func cancel() {
    export?.cancel()
    super.cancel()
  }
}
