import AVFoundation
import AppKit

// Annotations of a video as a layer (ADR 0009): the MP4 stays clean. Next to it lie `<poster>.overlay.png` with the static
// annotations and `<poster>.video-annotations.json` with all of them; those bound to a page element follow its sidecar.

/// Extensions of the layer files: `<poster>.overlay.png`, `assets/<name>.overlay.png` and the same for the JSON.
let videoLayerExtensions = ["overlay.png", "video-annotations.json"]
struct VideoLayerURLs {
  let overlay: URL
  let annotations: URL
  /// In the order of `videoLayerExtensions`.
  var all: [URL] { [overlay, annotations] }
  init(_ file: (_ ext: String) -> URL) {
    overlay = file(videoLayerExtensions[0])
    annotations = file(videoLayerExtensions[1])
  }
  /// Compared as files, so an unreadable layer that nobody touched is the same too.
  func same(as other: VideoLayerURLs) -> Bool {
    zip(all, other.all).allSatisfy {
      let exists = fm.fileExists(atPath: $0.path)
      return exists == fm.fileExists(atPath: $1.path)
        && (!exists || fm.contentsEqual(atPath: $0.path, andPath: $1.path))
    }
  }
}
func videoLayer(_ poster: URL) -> VideoLayerURLs { VideoLayerURLs { poster.appendingPathExtension($0) } }
func assetVideoLayer(_ assets: URL, _ image: String) -> VideoLayerURLs {
  VideoLayerURLs { assets.appendingPathComponent((image as NSString).deletingPathExtension + "." + $0) }
}

/// `video-annotations.json` (ADR 0009, contract 6), readable for agents: rects in video pixels, origin top left.
struct VideoAnnotations: Codable, Equatable {
  enum Kind: String, Codable { case element, rectangle, ellipse, arrow, text, pen }
  struct Video: Codable, Equatable {
    var width: Int
    var height: Int
    var durationMs: Int
  }
  struct Element: Codable, Equatable {
    var key: String?
    /// Missing where the folder takes no page elements; the key is then what binds the annotation.
    var selector: String?
    var name: String?
  }
  struct Item: Codable, Equatable {
    var number: Int?
    var kind: Kind
    /// Outline of an element, `#RRGGBB` in sRGB; without it red. The other annotations have theirs in the picture.
    var color: String?
    var text: String?
    var comment: String?
    var rect: [Int]
    /// Half-open intervals of video time in ms.
    var visible: [[Int]]
    var element: Element?
    /// An element that neither a key nor a selector identifies is a plain rectangle.
    mutating func dropUnknownElement() {
      guard let element, element.key == nil, element.selector == nil else { return }
      kind = .rectangle
      color = nil
      self.element = nil
    }
  }
  /// Position in pixels of `video`, origin top left.
  struct Click: Codable, Equatable {
    enum Button: String, Codable { case left, right }
    var t: Int, x: Int, y: Int
    var button: Button
  }
  static let bytes = 2 << 20, items = 500, clicks = 2_000, textBytes = 100_000, numbers = 1...9999
  /// Most intervals of one annotation.
  static let spans = 200
  var format = "screenshot-note-video-annotations"
  var version = 1
  var video: Video
  var annotations: [Item]
  /// Rings that are shown (ADR 0010); nil = none or switched off, never empty.
  var clicks: [Click]?

  /// A number out of the limits or used twice is left out; it stays with the first annotation.
  init(video: Video, annotations: [Item], clicks: [Click]? = nil) {
    self.video = video
    self.clicks = clicks
    var used = Set<Int>()
    self.annotations = annotations.map { item in
      var item = item
      if let number = item.number, !Self.numbers.contains(number) || !used.insert(number).inserted { item.number = nil }
      return item
    }
  }
  /// Strict like the web: an unknown key, another type or a value outside the limits is an error.
  init(data: Data) throws {
    func require(_ condition: Bool, _ message: String) throws {
      if !condition { throw InvalidVideoElements(description: message) }
    }
    self = try JSONDecoder().decode(Self.self, from: data)
    // What the decoder ignored (unknown keys, nulls) is missing after encoding.
    try require(
      try JSONSerialization.jsonObject(with: data) as? NSDictionary
        == JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as? NSDictionary, "unknown key")
    try require(format == "screenshot-note-video-annotations" && version == 1, "format")
    try require(
      VideoElementLimits.videoSize.contains(video.width) && VideoElementLimits.videoSize.contains(video.height)
        && VideoElementLimits.durationMs.contains(video.durationMs), "video")
    let numbers = annotations.compactMap(\.number)
    try require(
      annotations.count <= Self.items && Set(numbers).count == numbers.count
        && numbers.allSatisfy(Self.numbers.contains), "count or numbers")
    for item in annotations {
      try require((item.kind == .element) == (item.element != nil), "element")
      try require(item.element.map { $0.key != nil || $0.selector != nil } != false, "element without key and selector")
      try require(
        item.color == nil || (item.kind == .element && item.color.flatMap(NSColor.init(hex:)) != nil), "color")
      try require(
        [item.text, item.comment].allSatisfy { ($0?.utf8.count ?? 0) <= Self.textBytes }
          && (item.element?.selector?.utf16.count ?? 0) <= VideoElementLimits.selector
          && (item.element?.name?.utf16.count ?? 0) <= VideoElementLimits.text
          && item.element?.key.map(VideoElementLimits.isKey) != false, "text")
      let r = item.rect
      // Compared by subtraction: a sum of numbers from the file could overflow.
      try require(
        r.count == 4 && r[0] >= 0 && r[1] >= 0 && r[2] > 0 && r[3] > 0 && r[2] <= video.width && r[3] <= video.height
          && r[0] <= video.width - r[2] && r[1] <= video.height - r[3], "rect")
      try require(item.visible.count <= Self.spans, "visible")
      var last = -1
      for span in item.visible {
        try require(span.count == 2 && span[0] > last && span[1] > span[0] && span[1] <= video.durationMs, "visible")
        last = span[1]
      }
    }
    if let clicks {
      try require((1...Self.clicks).contains(clicks.count), "click count")
      try require(
        clicks.allSatisfy {
          (0...video.durationMs).contains($0.t) && (0..<video.width).contains($0.x)
            && (0..<video.height).contains($0.y)
        } && zip(clicks, clicks.dropFirst()).allSatisfy { $0.t <= $1.t }, "clicks")
    }
  }
  /// Texts are cut to their limit, and shorter still until the file fits. Throws when it does not fit even without them
  /// or has too many annotations: nobody could read the file.
  func data() throws -> Data {
    if annotations.count > Self.items { throw videoFailure(LF("annotations.video.tooManyAnnotations", Self.items)) }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    func cut(_ text: String, _ limit: Int) -> String {
      var bytes = 0
      return String(
        text.prefix {
          bytes += $0.utf8.count
          return bytes <= limit
        })
    }
    var limit = Self.textBytes
    while true {
      var copy = self
      copy.annotations = annotations.map {
        var item = $0
        item.text = item.text.map { cut($0, limit) }
        item.comment = item.comment.map { cut($0, limit) }
        return item
      }
      let data = try encoder.encode(copy)
      if data.count <= Self.bytes { return data }
      if limit == 0 { throw videoAnnotationFailure() }
      limit /= 2
    }
  }
}

extension DrawingView {
  /// The canvas annotations for the JSON, in pixels of the video.
  func videoAnnotations(_ video: VideoAnnotations.Video) -> [VideoAnnotations.Item] {
    func edges(_ from: CGFloat, _ to: CGFloat, _ size: Int) -> [Int] {
      let a = min(max(Int((from * CGFloat(size)).rounded()), 0), size - 1)
      return [a, min(max(Int((to * CGFloat(size)).rounded()), a + 1), size) - a]
    }
    return marks.map { mark in
      let r = mark.rotatedBounds
      let x = edges(r.minX / image.size.width, r.maxX / image.size.width, video.width)
      let y = edges(1 - r.maxY / image.size.height, 1 - r.minY / image.size.height, video.height)
      var item = VideoAnnotations.Item(
        number: mark.noteNumber, kind: .rectangle, comment: mark.noteText.isEmpty ? nil : mark.noteText,
        rect: [x[0], y[0], x[1], y[1]], visible: [[0, video.durationMs]])
      switch mark.tool {
      case .pen: item.kind = .pen
      case .arrow: item.kind = .arrow
      case .ellipse: item.kind = .ellipse
      case .text:
        item.kind = .text
        item.text = mark.text
      case .element:
        guard let info = mark.element else { break }
        item.kind = .element
        item.color = mark.color.hex
        let name = clip(info.name.isEmpty ? info.text : info.name, VideoElementLimits.text)
        item.element = .init(
          selector: info.selector.isEmpty ? nil : clip(info.selector, VideoElementLimits.selector),
          name: name.isEmpty ? nil : name)
        if isBound(mark), let key = info.key, let videoElements {
          item.element?.key = key
          item.visible = videoElements.visible(key)
        }
        item.dropUnknownElement()
      default: break
      }
      return item
    }
  }
}

/// The layer files of one video; nil = that file is missing.
struct VideoLayerFiles: Equatable {
  var overlay: Data?
  var annotations: VideoAnnotations?

  /// nil without a layer. A file that is there and cannot be read or is invalid is an error: taken for a missing one, the
  /// next write would lose its annotations.
  static func read(_ files: VideoLayerURLs) throws -> VideoLayerFiles? {
    func content<T>(_ file: URL, _ max: Int, _ parse: (Data) throws -> T?) throws -> T? {
      guard fm.fileExists(atPath: file.path) else { return nil }
      do {
        guard let value = try parse(boundedData(file, max: max)) else { throw CocoaError(.fileReadCorruptFile) }
        return value
      } catch {
        throw videoFailure(LF("annotations.video.layerUnreadable", file.lastPathComponent))
      }
    }
    let result = VideoLayerFiles(
      overlay: try content(files.overlay, .max) { NSBitmapImageRep(data: $0) == nil ? nil : $0 },
      annotations: try content(files.annotations, VideoAnnotations.bytes) { try VideoAnnotations(data: $0) })
    return result.overlay == nil && result.annotations == nil ? nil : result
  }
  /// The layer of an item in the draft. A video that still has its annotations burned in (older versions; the clean
  /// recording is parked) has none, also after an interrupted conversion.
  static func read(poster: URL) throws -> VideoLayerFiles? {
    hasBurnedAnnotations(poster) ? nil : try read(videoLayer(poster))
  }
  /// The layer under the annotations the editor can change: from before the first edit (a reopened session has only the
  /// picture and the JSON, not the editable document).
  static func under(_ poster: URL) throws -> VideoLayerFiles? {
    let parked = videoOriginals(poster)
    let files =
      fm.fileExists(atPath: parked.path)
      ? try read(VideoLayerURLs { parked.appendingPathComponent($0) }) : try read(poster: poster)
    return try files?.outgoing(
      poster, pageData: true, names: true, track: fm.fileExists(atPath: videoElementsSidecar(poster).path))
  }
  /// The layer without what may not go along. Without the element track its annotations are drawn into the picture for
  /// the whole video; without page data they keep only the key into the track, `names` = element names and texts.
  func outgoing(_ poster: URL, pageData: Bool, names: Bool, track: Bool) throws -> VideoLayerFiles {
    guard let annotations, annotations.annotations.contains(where: { $0.element != nil }) else { return self }
    var result = self
    if !track, let bound = VideoBoundMarks(annotations, track: nil, poster: poster) {
      let size = CGSize(width: annotations.video.width, height: annotations.video.height)
      let picture = try drawnLayer(size) {
        if let image = overlay.flatMap(NSBitmapImageRep.init(data:))?.cgImage {
          $0.draw(image, in: CGRect(origin: .zero, size: size))
        }
        bound.draw(in: $0, size: size, at: 0)
      }
      result.overlay = NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:])
    }
    result.annotations?.annotations = annotations.annotations.map { item in
      guard item.element != nil else { return item }
      var item = item
      if !names || !pageData { item.element?.name = nil }
      if !pageData { item.element?.selector = nil }
      if !track {
        item.element?.key = nil
        item.visible = [[0, annotations.video.durationMs]]
      }
      item.dropUnknownElement()
      return item
    }
    return result
  }
  /// The same by a folder's rules: page data like the element track (`outgoingElements`), of a screenshot's context too.
  func outgoing(_ poster: URL, policy: ContextPolicy?, track: Bool) throws -> VideoLayerFiles {
    try outgoing(
      poster,
      pageData: policy?.includeElements == true && (track || fm.fileExists(atPath: contextSidecars(poster)[0].path)),
      names: policy?.includeElementText == true, track: track)
  }
  /// The layer in pixels of the cloud version (ADR 0009, contract 5 and 6): the picture has exactly its size and at most
  /// 4 MiB, `track` is the sidecar sent with it. Always the same result for the same video.
  func scaled(to target: (width: Int, height: Int), track: VideoElementSidecar?) throws -> VideoLayerFiles {
    var result = self
    if let overlay {
      guard let image = NSBitmapImageRep(data: overlay)?.cgImage else { throw videoAnnotationFailure() }
      if image.width != target.width || image.height != target.height || overlay.count > CloudAttachment.frameLimit {
        // A picture that is still too large gets coarser until it fits.
        result.overlay = nil
        for step in [1, 2, 4, 8, 16] where result.overlay == nil {
          func draw(_ image: CGImage, _ size: (width: Int, height: Int), _ quality: CGInterpolationQuality) throws
            -> CGImage
          {
            let size = CGSize(width: size.width, height: size.height)
            return try drawnLayer(size) {
              $0.interpolationQuality = quality
              $0.draw(image, in: CGRect(origin: .zero, size: size))
            }
          }
          var picture = try draw(image, (max(1, target.width / step), max(1, target.height / step)), .high)
          if step > 1 { picture = try draw(picture, target, .none) }
          guard let png = NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:]) else {
            throw videoAnnotationFailure()
          }
          if png.count <= CloudAttachment.frameLimit { result.overlay = png }
        }
        if result.overlay == nil { throw videoAnnotationFailure() }
      }
    }
    guard let annotations else { return result }
    let source = annotations.video
    result.annotations?.video.width = target.width
    result.annotations?.video.height = target.height
    result.annotations?.annotations = annotations.annotations.map { item in
      var item = item
      let x = scaledEdges(item.rect[0], item.rect[2], source.width, target.width)
      let y = scaledEdges(item.rect[1], item.rect[3], source.height, target.height)
      item.rect = [x[0], y[0], x[1], y[1]]
      if let key = item.element?.key, let track { item.visible = track.visible(key) }
      return item
    }
    result.annotations?.clicks = annotations.clicks?.map {
      var click = $0
      click.x = scaledEdges($0.x, 1, source.width, target.width)[0]
      click.y = scaledEdges($0.y, 1, source.height, target.height)[0]
      return click
    }
    return result
  }
  /// Writes the layer; a part that it does not have is deleted.
  func write(to files: VideoLayerURLs) throws {
    for (file, data) in zip(files.all, [overlay, try annotations?.data()]) {
      if let data {
        try data.write(to: file, options: .atomic)
      } else if fm.fileExists(atPath: file.path) {
        try fm.removeItem(at: file)
      }
    }
    // Selectors and page texts: readable only by the owner, like the element sidecar.
    if annotations != nil { try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: files.annotations.path) }
  }
}

extension NSColor {
  /// `#RRGGBB` in sRGB, without alpha; nil for a color that has no RGB form (a pattern).
  var hex: String? {
    guard let c = usingColorSpace(.sRGB) else { return nil }
    let parts = [c.redComponent, c.greenComponent, c.blueComponent].map { Int((min(max($0, 0), 1) * 255).rounded()) }
    return String(format: "#%02X%02X%02X", parts[0], parts[1], parts[2])
  }
  /// Only the exact form that `hex` writes.
  convenience init?(hex: String) {
    let digits = hex.utf8.dropFirst()
    guard hex.utf8.first == UInt8(ascii: "#"), digits.count == 6,
      digits.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }),
      let value = Int(hex.dropFirst(), radix: 16)
    else { return nil }
    self.init(
      srgbRed: CGFloat(value >> 16) / 255, green: CGFloat(value >> 8 & 255) / 255, blue: CGFloat(value & 255) / 255,
      alpha: 1)
  }
}

/// A transparent picture of `size` pixels with what `draw` paints.
func drawnLayer(_ size: CGSize, _ draw: (CGContext) -> Void) throws -> CGImage {
  guard
    let context = CGContext(
      data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
  else { throw videoAnnotationFailure() }
  draw(context)
  guard let image = context.makeImage() else { throw videoAnnotationFailure() }
  return image
}

extension VideoBoundMarks {
  /// Annotations bound to an element, from the JSON. The rest of their look comes from the editable document when the
  /// draft still has it; the JSON carries only the color.
  init?(_ file: VideoAnnotations, track: VideoElementSidecar?, poster: URL) {
    let styles = annotationMarks(poster)
    self.track = track
    size = NSSize(width: file.video.width, height: file.video.height)
    marks = file.annotations.compactMap { item in
      guard let element = item.element, let key = element.key else { return nil }
      var mark =
        styles.first { $0.element?.key == key && $0.element?.number == item.number }
        ?? Mark(
          tool: .element, points: [], color: .systemRed, width: 4, text: "", bold: false, italic: false,
          underline: false, fontSize: 28)
      if let color = item.color.flatMap(NSColor.init(hex:)) { mark.color = color }
      mark.element = ElementInfo(
        number: item.number ?? 0, selector: element.selector ?? "", tag: "", name: "", text: "", key: key)
      let y = CGFloat(file.video.height - item.rect[1])
      mark.points = [
        NSPoint(x: CGFloat(item.rect[0]), y: y - CGFloat(item.rect[3])),
        NSPoint(x: CGFloat(item.rect[0] + item.rect[2]), y: y),
      ]
      return mark
    }
    if marks.isEmpty { return nil }
  }
}

/// What is drawn over a clean video: the picture, above it the annotations bound to elements and the rings of clicks.
struct VideoLayer {
  var overlay: CGImage?
  var bound: VideoBoundMarks?
  /// For VoiceOver.
  var annotations: VideoAnnotations?
  var rings: VideoClickRings?

  init(overlay: CGImage?, bound: VideoBoundMarks? = nil, annotations: VideoAnnotations? = nil) {
    self.annotations = annotations
    self.overlay = overlay
    self.bound = bound
  }
  /// `poster` gives the element track; without it bound annotations stay where they were created.
  init(_ files: VideoLayerFiles, poster: URL) {
    overlay = files.overlay.flatMap(NSBitmapImageRep.init(data:))?.cgImage
    annotations = files.annotations
    rings = files.annotations.flatMap(VideoClickRings.init)
    bound = files.annotations.flatMap {
      VideoBoundMarks($0, track: VideoElementSidecar.load(poster: poster), poster: poster)
    }
  }
  /// nil = a video without annotations or with burned ones; it plays as it is.
  init?(poster: URL) throws {
    guard let files = try VideoLayerFiles.read(poster: poster) else { return nil }
    self.init(files, poster: poster)
  }
  /// The MP4 next to the layer does not have what the player shows.
  var hasAnnotations: Bool { rings != nil || overlay != nil || annotations?.annotations.isEmpty == false }
  /// Safe off the main thread.
  func draw(in context: CGContext, size: CGSize, at ms: Double) {
    if let overlay { context.draw(overlay, in: CGRect(origin: .zero, size: size)) }
    bound?.draw(in: context, size: size, at: ms)
    rings?.draw(in: context, size: size, at: ms)
  }
  /// Draws into a decoded BGRA frame.
  func draw(into pixels: CVPixelBuffer, at ms: Double) throws {
    CVPixelBufferLockBaseAddress(pixels, [])
    defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
    let width = CVPixelBufferGetWidth(pixels)
    let height = CVPixelBufferGetHeight(pixels)
    guard
      let context = CGContext(
        data: CVPixelBufferGetBaseAddress(pixels), width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else { throw videoAnnotationFailure() }
    draw(in: context, size: CGSize(width: width, height: height), at: ms)
  }
}

/// The layer over a player's picture; clicks go through it.
final class VideoLayerView: NSView {
  /// Redrawn with every change of time; the picture under it is not.
  private final class Bound: NSView {
    var marks: VideoBoundMarks?
    var rings: VideoClickRings?
    var time = 0.0 { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
      guard let context = NSGraphicsContext.current?.cgContext else { return }
      marks?.draw(in: context, size: bounds.size, at: time)
      rings?.draw(in: context, size: bounds.size, at: time)
    }
  }
  private let bound = Bound()
  private let annotations: VideoAnnotations?
  var time: Double {
    get { bound.time }
    set { if bound.marks != nil || bound.rings != nil { bound.time = newValue } }
  }
  init(_ layer: VideoLayer) {
    annotations = layer.annotations
    super.init(frame: .zero)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel(L("browser.videoAnnotations"))
    let picture = NSImageView()
    picture.imageScaling = .scaleAxesIndependently
    picture.image = layer.overlay.map { NSImage(cgImage: $0, size: .zero) }
    bound.marks = layer.bound
    bound.rings = layer.rings
    for view in [picture, bound] {
      view.frame = bounds
      view.autoresizingMask = [.width, .height]
      addSubview(view)
    }
  }
  required init?(coder: NSCoder) { fatalError() }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  /// Number, text and comment of each annotation where it was created.
  override func accessibilityChildren() -> [Any]? {
    guard let annotations else { return [] }
    let (x, y) = (bounds.width / CGFloat(annotations.video.width), bounds.height / CGFloat(annotations.video.height))
    return annotations.annotations.map { item in
      let element = NSAccessibilityElement()
      element.setAccessibilityParent(self)
      element.setAccessibilityRole(.staticText)
      element.setAccessibilityLabel(
        [
          item.number.map { LF("annotations.video.annotationNumber", $0) } ?? L("annotations.video.annotation"),
          item.text, item.comment,
        ].compactMap { $0 }.joined(separator: ", "))
      let r = item.rect.map(CGFloat.init)
      element.setAccessibilityFrameInParentSpace(
        NSRect(x: r[0] * x, y: bounds.height - (r[1] + r[3]) * y, width: r[2] * x, height: r[3] * y))
      return element
    }
  }
}
