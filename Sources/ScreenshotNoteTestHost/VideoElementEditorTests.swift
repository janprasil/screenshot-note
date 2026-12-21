import AVFoundation
import AppKit

@testable import ScreenshotNoteKit

// Video annotations bound to page elements (ADR 0007): sidecar reading and validation, interpolation against the shared
// fixtures (tests/fixtures/video-elements, copy of adr/fixtures/0007), the sn:track marker, the editor and the burn.
@MainActor func videoElementEditorTests() throws {
  func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw BrowserBridgeError(message: message) }
  }
  let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("tests/fixtures/video-elements")
  let sidecar = try Data(contentsOf: dir.appendingPathComponent("sidecar.json"))
  let track = try VideoElementSidecar(data: sidecar)
  guard
    let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("samples.json")))
      as? [String: Any], let samples = expected["samples"] as? [[String: Any]],
    let first = expected["firstVisible"] as? [String: Any]
  else { throw BrowserBridgeError(message: "samples.json shape") }
  var compared = 0
  for sample in samples {
    let t = (sample["t"] as! NSNumber).doubleValue
    for (key, value) in sample["rects"] as! [String: Any] {
      let rect = track.rect(key, at: t)
      if let want = value as? [NSNumber] {
        guard let rect else { throw BrowserBridgeError(message: "\(key) at \(t) hidden, expected \(want)") }
        let got = [rect.minX, rect.minY, rect.width, rect.height]
        try check(
          zip(got, want).allSatisfy { abs($0 - CGFloat($1.doubleValue)) <= 0.01 }, "\(key) at \(t): \(got) vs \(want)")
      } else {
        try check(rect == nil, "\(key) at \(t) should be hidden, got \(String(describing: rect))")
      }
      compared += 1
    }
  }
  try check(compared == 17 * 7, "sample count \(compared)")
  for (key, value) in first {
    try check(track.firstVisible(key) == (value as? NSNumber)?.intValue, "firstVisible \(key)")
  }
  // Editor coordinates: flipped and scaled to the poster.
  try check(
    track.editorRect("e6", at: 0, imageSize: NSSize(width: 750, height: 600))
      == NSRect(x: 375, y: 600 - 405, width: 75, height: 30), "editor rect flipped and scaled")
  print(
    "PASS: video element sidecar interpolation matches the ADR 0007 fixtures (samples, firstVisible, editor coordinates)"
  )

  // Validation: limits and consistency of ADR 0007, point 3.
  let base = try JSONSerialization.jsonObject(with: sidecar) as! [String: Any]
  func rejects(_ name: String, _ change: (inout [String: Any]) -> Void) throws {
    var object = base
    change(&object)
    let data = try JSONSerialization.data(withJSONObject: object)
    try check((try? VideoElementSidecar(data: data)) == nil, "accepted: \(name)")
  }
  func frames(_ object: [String: Any]) -> [[String: Any]] { object["frames"] as! [[String: Any]] }
  try rejects("format") { $0["format"] = "screenshot-note-track" }
  try rejects("version") { $0["version"] = 2 }
  try rejects("interval") { $0["intervalMs"] = 10 }
  try rejects("duration") { $0["video"] = ["width": 1500, "height": 1200, "durationMs": 600_001] }
  try rejects("width") { $0["video"] = ["width": 8193, "height": 1200, "durationMs": 4000] }
  try rejects("unknown key") {
    var list = frames($0)
    list[3]["set"] = ["e99": [0, 0, 10, 10]]
    $0["frames"] = list
  }
  try rejects("unknown gone key") {
    var list = frames($0)
    list[5]["gone"] = ["e99"]
    $0["frames"] = list
  }
  try rejects("decreasing t") {
    var list = frames($0)
    list[2]["t"] = 100
    $0["frames"] = list
  }
  try rejects("t past the end") {
    var list = frames($0)
    list[7]["t"] = 4001
    $0["frames"] = list
  }
  try rejects("segment decreasing") {
    var list = frames($0)
    list[7]["segment"] = 0
    list[6]["segment"] = 1
    $0["frames"] = list
  }
  try rejects("rect outside") {
    var list = frames($0)
    list[3]["set"] = ["e6": [1400, 300, 150, 60]]
    $0["frames"] = list
  }
  try rejects("empty rect") {
    var list = frames($0)
    list[3]["set"] = ["e6": [10, 10, 0, 60]]
    $0["frames"] = list
  }
  try rejects("fractional rect") {
    var list = frames($0)
    list[3]["set"] = ["e6": [10.5, 10, 20, 60]]
    $0["frames"] = list
  }
  try rejects("bad key") { $0["elements"] = ["x1": ["selector": "a", "tag": "a"]] }
  try rejects("long selector") {
    $0["elements"] = (base["elements"] as! [String: Any]).merging([
      "e1": ["selector": String(repeating: "a", count: 1001), "tag": "header"]
    ]) { $1 }
  }
  try rejects("too many elements") {
    var elements: [String: Any] = [:]
    for n in 1...5001 { elements["e\(n)"] = ["selector": "a", "tag": "a"] }
    $0["elements"] = elements
  }
  try rejects("too many frames") {
    $0["video"] = ["width": 1500, "height": 1200, "durationMs": 600_000]
    $0["frames"] = (0...4000).map { ["t": $0, "segment": 0, "set": [String: Any]()] }
  }
  try check(
    (try? VideoElementSidecar(data: Data(count: VideoElementLimits.bytes + 1))) == nil, "over 8 MiB is rejected")
  // Missing or broken sidecar: no element track, the editor works as before.
  let root = fm.temporaryDirectory.appendingPathComponent("video-elements-\(UUID().uuidString)", isDirectory: true)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let poster = root.appendingPathComponent("item.png")
  try check(VideoElementSidecar.load(poster: poster) == nil, "missing sidecar")
  try Data("{".utf8).write(to: videoElementsSidecar(poster))
  try check(VideoElementSidecar.load(poster: poster) == nil, "broken sidecar")
  try sidecar.write(to: videoElementsSidecar(poster))
  try check(VideoElementSidecar.load(poster: poster) != nil, "valid sidecar loads")
  print(
    "PASS: video element sidecar validation rejects limits, unknown keys, decreasing time and rects outside the video")

  // A sidecar at the limits (5,000 elements, 4,000 frames): one second of playback (30 ticks) of the editor's element map
  // stays well under the frame budget.
  var big: [[String: Any]] = [
    ["t": 0, "segment": 0, "set": Dictionary(uniqueKeysWithValues: (1...1001).map { ("e\($0)", [0, 0, 10, 10]) })]
  ]
  big += (1..<4000).map { ["t": $0, "segment": 0, "set": ["e\(1001 + $0)": [0, 0, 10, 10]]] }
  let atLimits = try VideoElementSidecar(
    data: JSONSerialization.data(withJSONObject: [
      "format": "screenshot-note-elements", "version": 1,
      "video": ["width": 100, "height": 100, "durationMs": 4000], "intervalMs": 150,
      "elements": Dictionary(uniqueKeysWithValues: (1...5000).map { ("e\($0)", ["selector": "a", "tag": "a"]) }),
      "frames": big,
    ]))
  let tick = Date()
  var visible = 0
  for n in 0..<30 { visible += atLimits.targets(at: Double(n * 33), imageSize: NSSize(width: 100, height: 100)).count }
  let elapsed = Date().timeIntervalSince(tick)
  try check(visible == (0..<30).map { 1001 + $0 * 33 }.reduce(0, +), "targets at the limits: \(visible)")
  try check(elapsed < 2, "30 element map ticks took \(elapsed) s")
  print("PASS: video element map of a sidecar at the limits is cheap enough for every playback tick")

  // Annotation model: an old mark without key decodes, the key round-trips; caption gets sn:track after sn:area.
  var mark = Mark(
    tool: .element, points: [NSPoint(x: 100, y: 200), NSPoint(x: 400, y: 300)], color: .red, width: 4, text: "Note",
    bold: false, italic: false, underline: false, fontSize: 28)
  mark.element = ElementInfo(number: 3, selector: "#list > li", tag: "li", name: "Save", text: "")
  let legacy = try JSONEncoder().encode(mark)
  try check(!String(decoding: legacy, as: UTF8.self).contains("\"key\""), "no key written without a key")
  try check(try JSONDecoder().decode(Mark.self, from: legacy).element?.key == nil, "legacy mark decodes without key")
  mark.element?.key = "e12"
  try check(
    try JSONDecoder().decode(Mark.self, from: JSONEncoder().encode(mark)).element?.key == "e12", "key round-trips")
  let crop = NSRect(x: 0, y: 0, width: 1000, height: 1000)
  let line = elementMarkdownLines([mark], crop: crop, areas: true, track: true)
  try check(
    line
      == "- **[3] Element** <!-- sn:area 0.1000,0.7000,0.3000,0.1000 --> <!-- sn:track e12 --> `#list > li` „Save“: Note",
    "sn:track right after sn:area: \(line)")
  try check(stripAreas(line) == elementMarkdownLines([mark], crop: crop), "stripAreas removes both markers")
  try check(highestElementNumber(in: line) == 3, "caption numbering with sn:track")
  try check(!elementMarkdownLines([mark], crop: crop).contains("sn:"), "no markers without areas")
  var forged = mark
  forged.element?.key = "e1 --> <b>"
  try check(
    !elementMarkdownLines([forged], crop: crop, areas: true, track: true).contains("sn:track"),
    "invalid key not written")
  print(
    "PASS: Element annotation key: legacy marks decode, sn:track follows sn:area in the caption and stripAreas removes both"
  )

  // Editor: hover targets at the current time, a click binds the annotation to the key, it follows and hides.
  let (width, height) = (320, 240)
  let small = try VideoElementSidecar(
    data: JSONSerialization.data(withJSONObject: [
      "format": "screenshot-note-elements", "version": 1,
      "video": ["width": width, "height": height, "durationMs": 1000], "intervalMs": 500,
      "segments": [["index": 0, "t": 0]],
      "elements": ["e1": ["selector": "#save", "tag": "button", "name": "Save"]],
      "frames": [
        ["t": 0, "segment": 0, "set": ["e1": [40, 40, 60, 40]]],
        ["t": 500, "segment": 0, "set": ["e1": [200, 40, 60, 40]]],
        ["t": 800, "segment": 0, "set": [String: Any](), "gone": ["e1"]],
      ],
    ]))
  let canvas = DrawingView(
    image: NSImage(size: NSSize(width: width, height: height)), frame: NSRect(x: 0, y: 0, width: 320, height: 240))
  canvas.videoElements = small
  canvas.videoTime = 250
  try check(
    canvas.elementMap.count == 1 && canvas.elementMap[0].key == "e1"
      && canvas.elementMap[0].rect == NSRect(x: 120, y: 160, width: 60, height: 40), "targets at the current time")
  canvas.tool = .element
  canvas.elementClick(NSPoint(x: 150, y: 180), parent: false)
  try check(
    canvas.marks.count == 1 && canvas.marks[0].element?.key == "e1"
      && canvas.marks[0].bounds == NSRect(x: 120, y: 160, width: 60, height: 40), "click binds to the key")
  canvas.confirmElementNote()
  canvas.tool = .select
  canvas.videoTime = 500
  try check(canvas.placed(canvas.marks[0])?.bounds == NSRect(x: 200, y: 160, width: 60, height: 40), "follows")
  try check(canvas.hit(NSPoint(x: 200, y: 180)) == 0 && canvas.hit(NSPoint(x: 120, y: 180)) == nil, "hit follows")
  canvas.videoTime = 900
  try check(canvas.placed(canvas.marks[0]) == nil && canvas.hit(NSPoint(x: 200, y: 180)) == nil, "hidden when gone")
  try check(canvas.videoBoundMarks()?.marks.count == 1, "bound marks for the burn")
  // The static overlay leaves bound annotations out; the burn draws them per frame.
  var pixels = [UInt8](repeating: 0, count: width * height * 4)
  CGContext(
    data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.draw(
      canvas.overlay()!, in: CGRect(x: 0, y: 0, width: width, height: height))
  try check(pixels.enumerated().allSatisfy { $0.offset % 4 != 3 || $0.element == 0 }, "overlay without bound marks")
  print(
    "PASS: video Element tool picks elements at the current time, bound annotations follow, hide and stay out of the static overlay"
  )

  // Burn: a black 1 s video at 10 fps; the badge of the bound annotation sits at the rect's top left corner at each time.
  let source = root.appendingPathComponent("source.mp4")
  let writer = try AVAssetWriter(outputURL: source, fileType: .mp4)
  let input = AVAssetWriterInput(
    mediaType: .video,
    outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
  let adaptor = AVAssetWriterInputPixelBufferAdaptor(
    assetWriterInput: input,
    sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height,
    ])
  writer.add(input)
  try check(writer.startWriting(), "writer")
  writer.startSession(atSourceTime: .zero)
  for frame in 0..<10 {
    var buffer: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
    CVPixelBufferLockBaseAddress(buffer!, [])
    memset(CVPixelBufferGetBaseAddress(buffer!), 0, CVPixelBufferGetDataSize(buffer!))
    CVPixelBufferUnlockBaseAddress(buffer!, [])
    while !input.isReadyForMoreMediaData { usleep(1000) }
    try check(adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10)), "frame")
  }
  input.markAsFinished()
  writer.endSession(atSourceTime: CMTime(value: 10, timescale: 10))
  let done = DispatchSemaphore(value: 0)
  writer.finishWriting { done.signal() }
  done.wait()
  try check(writer.status == .completed, "source video")
  let bound = canvas.videoBoundMarks()!
  let overlay = canvas.overlay()!
  let burned = root.appendingPathComponent("burned.mp4")
  // Off the main thread like in the editor.
  var failure: Error?
  let finished = DispatchSemaphore(value: 0)
  DispatchQueue.global().async {
    do { try burnVideoOverlay(overlay, bound: bound, source: source, to: burned) } catch {
      failure = error
    }
    finished.signal()
  }
  finished.wait()
  if let failure { throw failure }
  func red(_ image: CGImage, x: Int, y: Int) -> Bool {
    var data = [UInt8](repeating: 0, count: width * height * 4)
    CGContext(
      data: &data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.draw(
        image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let i = (y * width + x) * 4
    return data[i] > 150 && data[i + 1] < 90
  }
  let generator = AVAssetImageGenerator(asset: AVURLAsset(url: burned))
  generator.requestedTimeToleranceBefore = .zero
  generator.requestedTimeToleranceAfter = .zero
  func frame(_ ms: Int) throws -> CGImage {
    try generator.copyCGImage(at: CMTime(value: CMTimeValue(ms), timescale: 1000), actualTime: nil)
  }
  // Badge centre = rect top left (video pixels); 8 px to its left is inside the 24 px badge and off the digit.
  let at0 = try frame(0)
  let at200 = try frame(200)
  let at500 = try frame(500)
  let at900 = try frame(900)
  try check(red(at0, x: 32, y: 40) && !red(at0, x: 192, y: 40), "t=0 at the first rect")
  try check(red(at200, x: 96, y: 40) && !red(at200, x: 32, y: 40), "t=200 interpolated (x 104)")
  try check(red(at500, x: 192, y: 40) && !red(at500, x: 32, y: 40), "t=500 at the second rect")
  try check(!red(at900, x: 192, y: 40) && !red(at900, x: 32, y: 40), "t=900 hidden")
  // Key frames get the bound annotation at their own time.
  let item = root.appendingPathComponent("item.png")
  let sides = videoSidecars(item)
  try fm.createDirectory(at: sides[1], withIntermediateDirectories: true)
  try fm.copyItem(at: source, to: sides[0])
  let black = CGContext(
    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  black.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
  black.fill(CGRect(x: 0, y: 0, width: width, height: height))
  try writePNG(black.makeImage()!, to: sides[1].appendingPathComponent("1.png"))
  try writePNG(black.makeImage()!, to: sides[1].appendingPathComponent("2.png"))
  try JSONEncoder().encode(
    VideoInfo(
      durationMs: 1000, width: width, height: height,
      frames: [.init(file: "1.png", ms: 0), .init(file: "2.png", ms: 900)])
  ).write(to: sides[1].appendingPathComponent("video.json"))
  let prepared = try prepareVideoAnnotations(poster: item, overlay: overlay, bound: bound)!
  defer { try? fm.removeItem(at: prepared) }
  func png(_ name: String) -> CGImage {
    NSBitmapImageRep(data: try! Data(contentsOf: prepared.appendingPathComponent(name)))!.cgImage!
  }
  try check(
    red(png("1.png"), x: 32, y: 40) && !red(png("2.png"), x: 192, y: 40) && !red(png("2.png"), x: 32, y: 40),
    "key frames at their time")
  print(
    "PASS: burn draws bound annotations per frame at the interpolated rect, hides them when gone, key frames at their time"
  )
}
