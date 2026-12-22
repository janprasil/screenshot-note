import AppKit

// Rings of mouse clicks over a video (ADR 0010, step 2). The recording keeps the positions in `<poster>.clicks.json`; the
// ones that are shown are `clicks` of the annotation layer, so the switch changes only the layer.

let videoClicksExtension = "clicks.json"
/// All recorded clicks, in the format of the layer without annotations. It stays on this Mac.
func videoClicksFile(_ poster: URL) -> URL { poster.appendingPathExtension(videoClicksExtension) }
func assetClicksFile(_ assets: URL, _ image: String) -> URL {
  assets.appendingPathComponent((image as NSString).deletingPathExtension + "." + videoClicksExtension)
}

struct VideoClickRings {
  static let duration = 600.0
  struct Ring: Equatable {
    /// Video pixels, origin top left.
    var center: CGPoint
    var radius: CGFloat, lineWidth: CGFloat, opacity: CGFloat
    var button: VideoAnnotations.Click.Button
  }
  let clicks: [VideoAnnotations.Click]
  let video: CGSize

  init?(_ file: VideoAnnotations) {
    guard let clicks = file.clicks else { return nil }
    self.clicks = clicks
    video = CGSize(width: file.video.width, height: file.video.height)
  }
  func rings(at ms: Double) -> [Ring] {
    let side = min(video.width, video.height)
    return clicks.compactMap { click in
      let p = (ms - Double(click.t)) / Self.duration
      guard p >= 0, p < 1 else { return nil }
      return Ring(
        center: CGPoint(x: click.x, y: click.y), radius: side * (0.012 + 0.028 * p), lineWidth: max(2, side * 0.004),
        opacity: 1 - p, button: click.button)
    }
  }
  /// Safe off the main thread.
  func draw(in context: CGContext, size: CGSize, at ms: Double) {
    let rings = rings(at: ms)
    if rings.isEmpty { return }
    context.saveGState()
    defer { context.restoreGState() }
    context.scaleBy(x: size.width / video.width, y: size.height / video.height)
    for ring in rings {
      let color = ring.button.color
      let circle = CGRect(
        x: ring.center.x - ring.radius, y: video.height - ring.center.y - ring.radius, width: ring.radius * 2,
        height: ring.radius * 2)
      // One layer, so that the stroke does not add up with the fill under it.
      context.setAlpha(ring.opacity)
      context.beginTransparencyLayer(in: circle.insetBy(dx: -ring.lineWidth, dy: -ring.lineWidth), auxiliaryInfo: nil)
      context.setFillColor(color.withAlphaComponent(0.35).cgColor)
      context.fillEllipse(in: circle)
      context.setStrokeColor(color.cgColor)
      context.setLineWidth(ring.lineWidth)
      context.strokeEllipse(in: circle)
      context.endTransparencyLayer()
    }
  }
}
extension VideoAnnotations.Click.Button {
  var color: NSColor { NSColor(hex: self == .left ? "#FF9500" : "#0A84FF")! }
}

/// Clicks of the video, shown or switched off; nil = the switch has nothing to show.
func videoClicks(_ poster: URL) -> [VideoAnnotations.Click]? {
  guard !hasBurnedAnnotations(poster), let info = readVideoInfo(videoSidecars(poster)[1]) else { return nil }
  if let shown = shownVideoClicks(poster) { return shown }
  guard let data = try? boundedData(videoClicksFile(poster), max: VideoAnnotations.bytes),
    let file = try? VideoAnnotations(data: data),
    // Another version of the video has other pixels.
    file.video == .init(width: info.width, height: info.height, durationMs: info.durationMs)
  else { return nil }
  return file.clicks
}
func shownVideoClicks(_ poster: URL) -> [VideoAnnotations.Click]? {
  (try? VideoLayerFiles.read(poster: poster))?.annotations?.clicks
}
/// Readable only by the owner, like the layer.
func writeVideoClicks(_ clicks: [VideoAnnotations.Click], _ video: VideoAnnotations.Video, poster: URL) throws {
  let file = videoClicksFile(poster)
  try VideoAnnotations(video: video, annotations: [], clicks: clicks).data().write(to: file, options: .atomic)
  try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
}
/// Shows the rings of `clicks`, or none with nil, in the current layer and in the one from before the annotations.
/// Neither the poster nor the key frames or the MP4 change.
func switchVideoClicks(_ clicks: [VideoAnnotations.Click]?, poster: URL) throws {
  guard let info = readVideoInfo(videoSidecars(poster)[1]) else { throw videoAnnotationFailure() }
  let video = VideoAnnotations.Video(width: info.width, height: info.height, durationMs: info.durationMs)
  // A downloaded video has its clicks only in the layer; they must not be lost with it.
  if clicks == nil, let shown = shownVideoClicks(poster) { try writeVideoClicks(shown, video, poster: poster) }
  let originals = videoOriginals(poster)
  let parked = VideoLayerURLs { originals.appendingPathComponent($0) }
  for files in (fm.fileExists(atPath: originals.path) ? [parked] : []) + [videoLayer(poster)] {
    var layer = try VideoLayerFiles.read(files) ?? VideoLayerFiles()
    layer.setClicks(clicks, video: video)
    try layer.write(to: files)
  }
}
extension VideoLayerFiles {
  /// Without clicks and annotations there is no JSON.
  mutating func setClicks(_ clicks: [VideoAnnotations.Click]?, video: VideoAnnotations.Video) {
    var file = annotations ?? VideoAnnotations(video: video, annotations: [])
    file.clicks = clicks
    annotations = clicks == nil && file.annotations.isEmpty ? nil : file
  }
}
/// Whether the layer has more than clicks; one that cannot be read counts as if it had.
func hasDrawnAnnotations(_ files: VideoLayerURLs) -> Bool {
  guard files.all.contains(where: { fm.fileExists(atPath: $0.path) }) else { return false }
  guard let layer = try? VideoLayerFiles.read(files) else { return true }
  return layer.overlay != nil || layer.annotations?.annotations.isEmpty == false
}
