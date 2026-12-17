import AppKit

@testable import ScreenshotNoteKit

// Mapping the element map to image pixels with fixed numbers, region geometry in the context and debug rendering.
@MainActor func elementMappingTests() throws {
  func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw BrowserBridgeError(message: message) }
  }
  func near(_ a: CGRect?, _ b: CGRect) -> Bool {
    guard let a else { return false }
    return abs(a.minX - b.minX) < 0.01 && abs(a.minY - b.minY) < 0.01 && abs(a.width - b.width) < 0.01
      && abs(a.height - b.height) < 0.01
  }
  func rect(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> [String: Any] {
    ["x": x, "y": y, "width": width, "height": height]
  }
  func context(
    ratio: Double, inner: (Double, Double), screen: (Double, Double, Double) = (0, 0, 0),
    viewport: [String: Any]? = nil, elements: [[String: Any]]
  ) -> [String: Any] {
    var geometry: [String: Any] = [
      "devicePixelRatio": ratio, "innerWidth": inner.0, "innerHeight": inner.1, "screenX": screen.0,
      "screenY": screen.1, "outerHeight": screen.2, "outerWidth": inner.0,
    ]
    if let viewport { geometry["visualViewport"] = viewport }
    return [
      "format": "screenshot-note-context", "version": 1,
      "page": ["url": "https://example.test/", "geometry": geometry], "elements": elements,
    ]
  }
  func element(_ x: Double, _ y: Double, _ width: Double, _ height: Double, depth: Int = 1) -> [String: Any] {
    ["selector": "#e\(x)", "tag": "div", "rect": rect(x, y, width, height), "depth": depth]
  }

  // Non-Retina, zoom 1: 700 points of content at the bottom edge of an 800-point window.
  let plain = CaptureGeometry(
    rect: CGRect(x: 0, y: 0, width: 1440, height: 900), backingScale: 1, imageScale: 1,
    window: CGRect(x: 100, y: 50, width: 1000, height: 800))
  var mapped = mapElements(context(ratio: 1, inner: (1000, 700), elements: [element(10, 20, 100, 30)]), capture: plain)
  try check(
    mapped.count == 1 && near(mapped.first?.rect, CGRect(x: 110, y: 170, width: 100, height: 30)),
    "zoom 1 non-Retina: \(mapped)")

  // Retina, zoom 1,25: devicePixelRatio 2,5 / backingScale 2.
  let retina = CaptureGeometry(
    rect: CGRect(x: 0, y: 0, width: 1440, height: 900), backingScale: 2, imageScale: 2,
    window: CGRect(x: 100, y: 50, width: 1000, height: 800))
  mapped = mapElements(context(ratio: 2.5, inner: (800, 560), elements: [element(10, 20, 100, 30)]), capture: retina)
  try check(
    mapped.count == 1 && near(mapped.first?.rect, CGRect(x: 225, y: 350, width: 250, height: 75)),
    "zoom 1.25 Retina: \(mapped)")

  // Retina, zoom 1 a ne-Retina, zoom 1,25.
  mapped = mapElements(context(ratio: 2, inner: (1000, 700), elements: [element(10, 20, 100, 30)]), capture: retina)
  try check(near(mapped.first?.rect, CGRect(x: 220, y: 340, width: 200, height: 60)), "zoom 1 Retina: \(mapped)")
  mapped = mapElements(context(ratio: 1.25, inner: (800, 560), elements: [element(10, 20, 100, 30)]), capture: plain)
  try check(
    near(mapped.first?.rect, CGRect(x: 112.5, y: 175, width: 125, height: 37.5)), "zoom 1.25 non-Retina: \(mapped)")

  // Shifted region (second display): elements outside the region and viewport are skipped, overflow is trimmed.
  let shifted = CaptureGeometry(
    rect: CGRect(x: 1440, y: -200, width: 1920, height: 1080), backingScale: 1, imageScale: 1,
    window: CGRect(x: 1500, y: 0, width: 800, height: 600))
  mapped = mapElements(
    context(
      ratio: 1, inner: (800, 500),
      elements: [
        element(0, 0, 50, 50), element(-1000, 0, 50, 50), element(0, -100, 50, 50), element(780, 0, 100, 10),
        element(0, 600, 10, 10), element(5, 5, 0, 10),
      ]), capture: shifted)
  try check(mapped.map(\.index) == [0, 3], "shifted indexes: \(mapped)")
  try check(
    near(mapped.first?.rect, CGRect(x: 60, y: 300, width: 50, height: 50))
      && near(mapped.last?.rect, CGRect(x: 840, y: 300, width: 20, height: 10)), "shifted rects: \(mapped)")
  // The window extends past the display's left edge: the part outside the region is trimmed.
  let partial = CaptureGeometry(
    rect: CGRect(x: 0, y: 0, width: 1440, height: 900), backingScale: 2, imageScale: 2,
    window: CGRect(x: -100, y: -100, width: 800, height: 600))
  mapped = mapElements(context(ratio: 2, inner: (800, 500), elements: [element(50, 0, 100, 100)]), capture: partial)
  try check(near(mapped.first?.rect, CGRect(x: 0, y: 0, width: 100, height: 200)), "partial window: \(mapped)")

  // The exact position from Accessibility takes precedence over the calculation from the window.
  // A side panel of a different size is skipped; the area of the viewport's size applies.
  var accessible = retina
  accessible.webAreas = [
    CGRect(x: 1000, y: 100, width: 300, height: 700), CGRect(x: 200, y: 300, width: 1000, height: 700),
  ]
  mapped = mapElements(context(ratio: 2, inner: (1000, 700), elements: [element(0, 0, 10, 10)]), capture: accessible)
  try check(near(mapped.first?.rect, CGRect(x: 400, y: 600, width: 20, height: 20)), "web area: \(mapped)")
  // DevTools docked to the side: without an exact area no map is created.
  try check(
    mapElements(context(ratio: 2, inner: (700, 700), elements: [element(0, 0, 10, 10)]), capture: retina).isEmpty,
    "side DevTools mapped")
  // Window on a non-Retina display, screenshot of a Retina display: zoom by the window's display.
  var mixed = retina
  mixed.browserScale = 1
  mapped = mapElements(context(ratio: 1, inner: (1000, 700), elements: [element(10, 20, 100, 30)]), capture: mixed)
  try check(near(mapped.first?.rect, CGRect(x: 220, y: 340, width: 200, height: 60)), "mixed DPI: \(mapped)")
  try check(
    CaptureGeometry.dominant(
      CGRect(x: 1400, y: 0, width: 800, height: 600),
      displays: [
        (CGRect(x: 0, y: 0, width: 1440, height: 900), 2), (CGRect(x: 1440, y: 0, width: 1920, height: 1080), 1),
      ]) == 1, "dominant display")
  try check(
    CaptureGeometry(json: mixed.json) == mixed && CaptureGeometry(json: accessible.json) == accessible,
    "geometry JSON round trip")
  // Extreme numbers from the extension are rejected.
  try check(
    mapElements(context(ratio: 1, inner: (1000, 700), elements: [element(-1e300, 0, 1e300, 10)]), capture: plain)
      .isEmpty, "huge rect mapped")
  // Without a window, the calculation from the page geometry per PROTOCOL.md is used.
  var bare = plain
  bare.window = nil
  mapped = mapElements(
    context(ratio: 1, inner: (1000, 700), screen: (100, 50, 800), elements: [element(10, 20, 100, 30)]), capture: bare)
  try check(near(mapped.first?.rect, CGRect(x: 110, y: 170, width: 100, height: 30)), "protocol fallback: \(mapped)")
  mapped = mapElements(
    context(ratio: 1.25, inner: (800, 560), screen: (80, 40, 640), elements: [element(10, 20, 100, 30)]), capture: bare)
  try check(
    near(mapped.first?.rect, CGRect(x: 112.5, y: 175, width: 125, height: 37.5)), "protocol fallback zoom: \(mapped)")
  // Pinch zoom shifts and enlarges elements per visualViewport.
  mapped = mapElements(
    context(
      ratio: 1, inner: (1000, 700), viewport: ["scale": 2, "offsetLeft": 10, "offsetTop": 20],
      elements: [element(10, 20, 100, 30)]), capture: plain)
  try check(near(mapped.first?.rect, CGRect(x: 100, y: 150, width: 200, height: 60)), "pinch zoom: \(mapped)")
  // Fallback geometry without a content script (devicePixelRatio 0) has no map.
  try check(
    mapElements(context(ratio: 0, inner: (1000, 700), elements: [element(10, 20, 100, 30)]), capture: plain).isEmpty,
    "zero ratio maps elements")

  // Display geometry: an image of a different size than the display is rejected.
  try check(
    CaptureGeometry.display(
      bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), backingScale: 2,
      pixelSize: CGSize(width: 2880, height: 1800), window: nil)?.imageScale == 2, "display geometry")
  try check(
    CaptureGeometry.display(
      bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), backingScale: 2,
      pixelSize: CGSize(width: 3840, height: 2160), window: nil) == nil, "mismatched display accepted")

  // The geometry is saved into the context; a forged capture key from the extension is dropped.
  var bundle = context(ratio: 2, inner: (1000, 700), elements: [element(10, 20, 100, 30)])
  bundle["capture"] = ["rect": rect(0, 0, 1, 1), "backingScale": 1, "imageScale": 1]
  bundle["har"] = ["log": [:]]
  let raw = try JSONSerialization.data(withJSONObject: bundle)
  guard let files = CaptureContextFiles(bundle: raw) else { throw BrowserBridgeError(message: "bundle rejected") }
  try check(
    ((try JSONSerialization.jsonObject(with: files.context)) as? [String: Any])?["capture"] == nil,
    "extension capture kept")
  let root = fm.temporaryDirectory.appendingPathComponent("sn-elements-" + UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  let image = root.appendingPathComponent("shot.png")
  let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: 2880, pixelsHigh: 1800, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  try bitmap.representation(using: .png, properties: [:])!.write(to: image)
  try files.attaching(retina).write(besides: image)
  let stored = (try JSONSerialization.jsonObject(with: Data(contentsOf: contextSidecars(image)[0]))) as? [String: Any]
  try check(
    CaptureGeometry(json: stored?["capture"]) == retina && stored?["format"] as? String == "screenshot-note-context",
    "stored capture geometry")
  try check(ContextSummary(try Data(contentsOf: contextSidecars(image)[0])) != nil, "summary of context with capture")
  mapped = mapElements(contextFile: contextSidecars(image)[0])
  try check(near(mapped.first?.rect, CGRect(x: 220, y: 340, width: 200, height: 60)), "mapping from file: \(mapped)")
  try check(files.attaching(nil).context == files.context, "nil geometry changes context")

  // Debug rendering creates a copy of the same size and does not change the original.
  let before = try Data(contentsOf: image)
  guard let debug = ElementDebug.render(image: image, elements: mapped, to: root.appendingPathComponent("debug")),
    let copy = NSImageRep(contentsOf: debug)
  else { throw BrowserBridgeError(message: "debug render failed") }
  try check(
    copy.pixelsWide == 2880 && copy.pixelsHigh == 1800 && (try Data(contentsOf: image)) == before,
    "debug render size or original changed")
  // Region selected in the app: AppKit → Quartz, geometry from the image, and only elements from the region in the context.
  try check(
    quartzRect(CGRect(x: 100, y: 600, width: 300, height: 200), primaryHeight: 900)
      == CGRect(x: 100, y: 100, width: 300, height: 200), "quartz rect")
  try check(
    quartzRect(CGRect(x: 1440.4, y: -100.2, width: 99.5, height: 50), primaryHeight: 900).origin.x == 1440,
    "quartz integral")
  let area = fm.temporaryDirectory.appendingPathComponent("area-\(UUID().uuidString).png")
  defer { try? fm.removeItem(at: area) }
  let picture = CGContext(
    data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
  try writePNG(picture, to: area)
  let window = CGRect(x: 100, y: 50, width: 1000, height: 800)
  let region = CaptureGeometry.region(CGRect(x: 200, y: 150, width: 300, height: 200), image: area, window: window)
  try check(
    region?.rect == CGRect(x: 200, y: 150, width: 300, height: 200) && region?.imageScale == 2,
    "region geometry: \(String(describing:region))")
  // Page content starts at (100,150); element 0 is in the region, 1 outside, 2 crosses the edge.
  let page = context(
    ratio: 2, inner: (1000, 700),
    elements: [element(150, 50, 50, 20), element(700, 500, 50, 50), element(380, 190, 100, 50)])
  let areaFiles = CaptureContextFiles(bundle: try JSONSerialization.data(withJSONObject: page))!
  // Filtering with fixed geometry (the test Mac's display scales differ).
  let fixed = CaptureGeometry(
    rect: CGRect(x: 200, y: 150, width: 300, height: 200), backingScale: 2, imageScale: 2, browserScale: 2,
    window: window)
  let kept = areaFiles.restrictingElements(to: fixed).attaching(fixed)
  let areaStored = try JSONSerialization.jsonObject(with: kept.context) as! [String: Any]
  try check(
    (areaStored["elements"] as? [[String: Any]])?.compactMap { $0["selector"] as? String } == ["#e150.0", "#e380.0"],
    "area elements: \(areaStored["elements"] ?? "")")
  try check(
    areaStored["elementsOutsideCapture"] as? Int == 1 && areaStored["trimmed"] == nil
      && CaptureGeometry(json: areaStored["capture"]) == fixed, "area metadata")
  // Without geometry (no browser window) the context stays unchanged.
  try check(areaFiles.restrictingElements(to: nil).context == areaFiles.context, "no geometry keeps the bundle")
  // An unknown page position (no window geometry) does not delete elements.
  var unmapped = page
  unmapped["page"] = ["url": "https://example.test/"]
  let unmappedFiles = CaptureContextFiles(bundle: try JSONSerialization.data(withJSONObject: unmapped))!
  try check(
    unmappedFiles.restrictingElements(to: fixed).context == unmappedFiles.context, "unmapped page keeps the elements")
  print("PASS: area capture maps elements of the selected region only and stores its geometry")
  print("PASS element mapping")
}
