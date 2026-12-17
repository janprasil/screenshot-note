// Icon of staging and local builds: the production icon with a colored badge and a letter in the corner.
// swift scripts/badge-icon.swift <AppIcon.icns> <output.icns> <letter> <color RRGGBB>
import AppKit

let arguments = CommandLine.arguments
guard arguments.count == 5, let source = NSImage(contentsOfFile: arguments[1]),
  let rgb = UInt32(arguments[4], radix: 16)
else {
  FileHandle.standardError.write(Data("usage: badge-icon.swift <in.icns> <out.icns> <letter> <RRGGBB>\n".utf8))
  exit(2)
}
let output = URL(fileURLWithPath: arguments[2])
let letter = arguments[3]
let color = NSColor(
  srgbRed: CGFloat(rgb >> 16 & 0xff) / 255, green: CGFloat(rgb >> 8 & 0xff) / 255, blue: CGFloat(rgb & 0xff) / 255,
  alpha: 1)
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent(
  "badge-\(UUID().uuidString).iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }

func render(_ pixels: Int) -> Data {
  let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  rep.size = NSSize(width: pixels, height: pixels)
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  let size = CGFloat(pixels)
  source.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
  // Badge at the bottom right, over the tile edge, so it is visible even at small sizes.
  let diameter = size * 0.46
  let badge = NSRect(x: size - diameter - size * 0.01, y: size * 0.01, width: diameter, height: diameter)
  let circle = NSBezierPath(ovalIn: badge)
  color.setFill()
  circle.fill()
  NSColor.white.setStroke()
  circle.lineWidth = max(1, size * 0.025)
  circle.stroke()
  let font = NSFont.systemFont(ofSize: diameter * 0.62, weight: .heavy)
  let text = NSAttributedString(string: letter, attributes: [.font: font, .foregroundColor: NSColor.white])
  let bounds = text.size()
  text.draw(at: NSPoint(x: badge.midX - bounds.width / 2, y: badge.midY - bounds.height / 2))
  NSGraphicsContext.restoreGraphicsState()
  return rep.representation(using: .png, properties: [:])!
}

for points in [16, 32, 128, 256, 512] {
  try render(points).write(to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
  try render(points * 2).write(to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try process.run()
process.waitUntilExit()
// exit() skips the defer above.
try? FileManager.default.removeItem(at: iconset)
exit(process.terminationStatus)
