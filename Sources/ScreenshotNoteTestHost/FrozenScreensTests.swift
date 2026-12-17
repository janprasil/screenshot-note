import AppKit

@testable import ScreenshotNoteKit

// Region from a frozen screen: whole points, pixels by display scale, DPI and position from the top edge.
@MainActor func frozenScreensTests() throws {
  func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw BrowserBridgeError(message: message) }
  }
  // Retina display 100×50 points with a single red pixel at (20, 58) from the top left corner.
  func image(width: Int, height: Int, marker: (Int, Int)?) -> CGImage {
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    if let marker {
      context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
      context.fill(CGRect(x: marker.0, y: height - 1 - marker.1, width: 1, height: 1))
    }
    return context.makeImage()!
  }
  let frozen = FrozenScreens(shots: [
    (NSRect(x: 0, y: 0, width: 100, height: 50), image(width: 200, height: 100, marker: (20, 58))),
    (NSRect(x: 100, y: 0, width: 50, height: 50), image(width: 50, height: 50, marker: nil)),
  ])
  let folder = fm.temporaryDirectory.appendingPathComponent("freeze-test-" + UUID().uuidString)
  try fm.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: folder) }
  func read(_ file: URL) throws -> (CGImage, Double) {
    guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
      let picture = CGImageSourceCreateImageAtIndex(source, 0, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    else { throw BrowserBridgeError(message: "crop not readable") }
    return (picture, (properties[kCGImagePropertyDPIWidth] as? Double) ?? 0)
  }
  // Fractional points are widened to whole ones: (10.4, 10.6, 20, 10) → (10, 10, 21, 11) → 42×22 px, top edge at y=(50-21)*2=58.
  let retina = folder.appendingPathComponent("retina.png")
  try check(frozen.crop(NSRect(x: 10.4, y: 10.6, width: 20, height: 10), to: retina), "retina crop failed")
  let (picture, dpi) = try read(retina)
  try check(picture.width == 42 && picture.height == 22, "retina crop size \(picture.width)×\(picture.height)")
  try check(abs(dpi - 144) < 0.5, "retina crop DPI \(dpi)")
  let pixel = NSBitmapImageRep(cgImage: picture).colorAt(x: 0, y: 0)
  try check(
    (pixel?.redComponent ?? 0) > 0.9 && (pixel?.greenComponent ?? 1) < 0.5,
    "marker not at the top-left corner of the crop")
  // Second display without Retina.
  let plain = folder.appendingPathComponent("plain.png")
  try check(frozen.crop(NSRect(x: 110, y: 5, width: 10, height: 10), to: plain), "plain crop failed")
  let (second, plainDPI) = try read(plain)
  try check(
    second.width == 10 && second.height == 10 && abs(plainDPI - 72) < 0.5,
    "plain crop \(second.width)×\(second.height) @\(plainDPI)")
  // Outside all displays nothing is created.
  try check(
    !frozen.crop(NSRect(x: 500, y: 500, width: 10, height: 10), to: folder.appendingPathComponent("none.png")),
    "crop outside displays")
}
