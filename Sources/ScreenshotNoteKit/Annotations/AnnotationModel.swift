import AppKit
import ImageIO

enum Tool: Int, Codable { case pen, arrow, ellipse, rectangle, text, select, crop, element }
struct Mark: Codable, Equatable {
  var tool: Tool
  var points: [NSPoint]
  var color: NSColor
  var width: CGFloat
  var text: String
  var bold: Bool
  var italic: Bool
  var underline: Bool
  var fontSize: CGFloat
  var rotation: CGFloat = 0
  var textWidth: CGFloat?
  var textHeight: CGFloat?
  var element: ElementInfo?
  /// Numbered comment on a shape (not Element, which has its description in `text`).
  var comment: String?
  var number: Int?
  /// Rectangle and ellipse only: painted over the whole area in `color`.
  var filled = false
  enum CodingKeys: String, CodingKey {
    case tool, points, rgba, width, text, bold, italic, underline, fontSize, rotation, textWidth, textHeight, element,
      comment, number, filled
  }
  init(
    tool: Tool, points: [NSPoint], color: NSColor, width: CGFloat, text: String, bold: Bool, italic: Bool,
    underline: Bool, fontSize: CGFloat, rotation: CGFloat = 0
  ) {
    self.rotation = rotation
    self.tool = tool
    self.points = points
    self.color = color
    self.width = width
    self.text = text
    self.bold = bold
    self.italic = italic
    self.underline = underline
    self.fontSize = fontSize
  }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    tool = try c.decode(Tool.self, forKey: .tool)
    points = try c.decode([NSPoint].self, forKey: .points)
    let v = try c.decode([CGFloat].self, forKey: .rgba)
    guard v.count == 4 else {
      throw DecodingError.dataCorruptedError(forKey: .rgba, in: c, debugDescription: "Invalid color")
    }
    color = NSColor(srgbRed: v[0], green: v[1], blue: v[2], alpha: v[3])
    width = try c.decode(CGFloat.self, forKey: .width)
    text = try c.decode(String.self, forKey: .text)
    bold = try c.decode(Bool.self, forKey: .bold)
    italic = try c.decode(Bool.self, forKey: .italic)
    underline = try c.decode(Bool.self, forKey: .underline)
    fontSize = try c.decode(CGFloat.self, forKey: .fontSize)
    rotation = try c.decodeIfPresent(CGFloat.self, forKey: .rotation) ?? 0
    textWidth = try c.decodeIfPresent(CGFloat.self, forKey: .textWidth)
    textHeight = try c.decodeIfPresent(CGFloat.self, forKey: .textHeight)
    element = try c.decodeIfPresent(ElementInfo.self, forKey: .element)
    comment = try c.decodeIfPresent(String.self, forKey: .comment)
    number = try c.decodeIfPresent(Int.self, forKey: .number)
    filled = try c.decodeIfPresent(Bool.self, forKey: .filled) ?? false
  }
  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(tool, forKey: .tool)
    try c.encode(points, forKey: .points)
    let v = color.usingColorSpace(.sRGB) ?? .red
    try c.encode([v.redComponent, v.greenComponent, v.blueComponent, v.alphaComponent], forKey: .rgba)
    try c.encode(width, forKey: .width)
    try c.encode(text, forKey: .text)
    try c.encode(bold, forKey: .bold)
    try c.encode(italic, forKey: .italic)
    try c.encode(underline, forKey: .underline)
    try c.encode(fontSize, forKey: .fontSize)
    try c.encode(rotation, forKey: .rotation)
    try c.encodeIfPresent(textWidth, forKey: .textWidth)
    try c.encodeIfPresent(textHeight, forKey: .textHeight)
    try c.encodeIfPresent(element, forKey: .element)
    try c.encodeIfPresent(comment, forKey: .comment)
    try c.encodeIfPresent(number, forKey: .number)
    if filled { try c.encode(filled, forKey: .filled) }
  }
  var canFill: Bool { tool == .rectangle || tool == .ellipse }
  var font: NSFont {
    var f = NSFont.systemFont(ofSize: fontSize, weight: bold ? .bold : .regular)
    if italic { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
    return f
  }
  var attributes: [NSAttributedString.Key: Any] {
    var a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    if underline { a[.underlineStyle] = NSUnderlineStyle.single.rawValue }
    return a
  }
  var textContentSize: NSSize {
    let value = (text.isEmpty ? "Text" : text) as NSString
    if let textWidth {
      let height = value.boundingRect(
        with: NSSize(width: textWidth, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin],
        attributes: attributes
      ).height
      return NSSize(width: textWidth, height: ceil(height))
    }
    let size = value.size(withAttributes: attributes)
    return NSSize(width: max(30, size.width), height: size.height)
  }
  var bounds: NSRect {
    guard let first = points.first else { return .zero }
    if tool == .text {
      let size = textContentSize
      return NSRect(origin: first, size: NSSize(width: size.width, height: max(size.height, textHeight ?? 0)))
    }
    let xs = points.map { $0.x }
    let ys = points.map { $0.y }
    return NSRect(
      x: xs.min()!, y: ys.min()!, width: max(1, xs.max()! - xs.min()!), height: max(1, ys.max()! - ys.min()!))
  }
}
struct AnnotationDocument: Codable {
  var base: Data
  var marks: [Mark]
  var crop: NSRect
}
func annotationSidecar(_ image: URL) -> URL { image.appendingPathExtension("annotations.json") }
// Also copies the browser context and the video, which sit in the working folder next to the image.
func copyAnnotationSidecar(from: URL, to: URL) throws {
  for (side, target) in zip(
    [annotationSidecar(from)] + contextSidecars(from) + videoSidecars(from),
    [annotationSidecar(to)] + contextSidecars(to) + videoSidecars(to))
  where FileManager.default.fileExists(atPath: side.path) { try FileManager.default.copyItem(at: side, to: target) }
}
func removeAnnotatedImage(_ image: URL) {
  for url in [image, annotationSidecar(image)] + contextSidecars(image) + videoSidecars(image) {
    try? FileManager.default.removeItem(at: url)
  }
}
/// Scale from the base image's DPI; 1 when missing (72 dpi as before).
func annotationDensity(_ data: Data) -> CGFloat {
  guard let source = CGImageSourceCreateWithData(data as CFData, nil),
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any], let dpi = cloudDensity(props)
  else { return 1 }
  return CGFloat(dpi / 72)
}
