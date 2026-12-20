import AppKit

@testable import ScreenshotNoteKit

// Element track of a recording → sidecar in video pixels (ADR 0007). tests/fixtures/video-elements is a copy of
// adr/fixtures/0007 from the project repo (track + recording → exactly sidecar).
@MainActor func videoElementTrackTests() throws {
  func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw BrowserBridgeError(message: message) }
  }
  let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("tests/fixtures/video-elements")
  func load(_ name: String) throws -> [String: Any] {
    guard
      let object = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent(name)))
        as? [String: Any]
    else { throw BrowserBridgeError(message: "\(name) is not an object") }
    return object
  }
  func cg(_ value: Any?) -> CGFloat { CGFloat((value as? NSNumber)?.doubleValue ?? .nan) }
  func rect(_ value: Any?) -> CGRect {
    let object = value as? [String: Any] ?? [:]
    return CGRect(x: cg(object["x"]), y: cg(object["y"]), width: cg(object["width"]), height: cg(object["height"]))
  }
  func sidecar(_ track: [String: Any], _ info: VideoElementRecordingInfo) -> [String: Any]? {
    (try? JSONSerialization.data(withJSONObject: track)).flatMap { videoElementSidecarData(track: $0, recording: info) }
      .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
  }
  func frames(_ sidecar: [String: Any]?) -> [[String: Any]] { sidecar?["frames"] as? [[String: Any]] ?? [] }
  func set(_ frame: [String: Any]?, _ key: String = "e1") -> [Int]? {
    (frame?["set"] as? [String: Any])?[key] as? [Int]
  }

  // Fixture: two segments, sticky header, element moved by JS, hidden tab, window moved at 2000 ms, zoom 125 % in segment 1.
  let recording = try load("recording.json")
  let video = recording["video"] as? [String: Any] ?? [:]
  let fixture = VideoElementRecordingInfo(
    region: rect(recording["region"]), browserScale: cg(recording["browserScale"]), width: video["width"] as? Int ?? 0,
    height: video["height"] as? Int ?? 0, durationMs: video["durationMs"] as? Int ?? 0,
    startOffsetMs: recording["startOffsetMs"] as? Int ?? 0,
    windows: (recording["windows"] as? [[String: Any]] ?? []).map { ($0["t"] as? Int ?? 0, rect($0["rect"])) })
  let produced = sidecar(try load("track.json"), fixture)
  let expected = try load("sidecar.json")
  try check(
    produced.map { NSDictionary(dictionary: $0).isEqual(to: expected) } == true,
    "fixture sidecar differs: \(String(describing: produced))")
  try check(
    frames(produced).allSatisfy { frame in
      (frame["set"] as? [String: Any])?.values.allSatisfy { ($0 as? [Int])?.count == 4 } == true
    }, "sidecar rects are not whole numbers")

  // A page 1000 × 700 CSS px at the bottom of an 800-point window, Retina, zoom 1; region = window, video 1:1.
  let window = CGRect(x: 0, y: 0, width: 1000, height: 800)
  let base = VideoElementRecordingInfo(
    region: window, browserScale: 2, width: 1000, height: 800, durationMs: 1000, startOffsetMs: 0,
    windows: [(0, window)])
  let geometry: [String: Any] = ["innerWidth": 1000, "innerHeight": 700, "devicePixelRatio": 2]
  func track(_ frames: [[String: Any]], elements: [String: Any]? = nil) -> [String: Any] {
    [
      "format": "screenshot-note-track", "version": 1, "intervalMs": 150,
      "elements": elements ?? [
        "e1": ["selector": "#a", "tag": "div", "segment": 0], "e2": ["selector": "#b", "tag": "p"],
      ],
      "frames": frames, "trimmed": ["frames": 0, "elements": 0],
    ]
  }

  // Scroll: the document rect minus scroll, below 100 points of browser bars.
  var result = sidecar(
    track([["t": 0, "segment": 0, "scroll": [0, 450], "geometry": geometry, "rects": ["e1": [10, 500, 100, 20]]]]), base
  )
  try check(set(frames(result).first) == [10, 150, 100, 20], "scroll: \(String(describing: result))")
  try check(
    (result?["elements"] as? [String: Any])?.keys.sorted() == ["e1"]
      && (result?["elements"] as? [String: [String: String]])?["e1"] == ["selector": "#a", "tag": "div"],
    "elements must hold only used keys without segment: \(String(describing: result))")

  // Zoom 150 %: devicePixelRatio 3 / display scale 2; the content is 699 points high.
  let zoomed: [String: Any] = ["innerWidth": 667, "innerHeight": 466, "devicePixelRatio": 3]
  result = sidecar(
    track([["t": 0, "segment": 0, "scroll": [0, 0], "geometry": zoomed, "rects": ["e1": [10, 10, 100, 20]]]]), base)
  try check(set(frames(result).first) == [15, 116, 150, 30], "zoom: \(String(describing: result))")

  // Region (crop) 400 × 300 points from 100,200 recorded at 800 × 600: clipped to the region, scaled 2×; outside = left out.
  var cropped = base
  cropped.region = CGRect(x: 100, y: 200, width: 400, height: 300)
  cropped.width = 800
  cropped.height = 600
  result = sidecar(
    track([
      [
        "t": 0, "segment": 0, "scroll": [0, 0], "geometry": geometry,
        "rects": ["e1": [50, 50, 200, 200], "e2": [600, 600, 10, 10]],
      ]
    ]), cropped)
  try check(
    set(frames(result).first) == [0, 0, 300, 300] && set(frames(result).first, "e2") == nil
      && (result?["elements"] as? [String: Any])?.keys.sorted() == ["e1"], "crop: \(String(describing: result))")

  // Window moved by 20 points at 500 ms without a track frame: a sidecar frame at the window change.
  var moved = base
  moved.windows = [(-200, window.offsetBy(dx: -50, dy: 0)), (0, window), (500, window.offsetBy(dx: 20, dy: 0))]
  result = sidecar(
    track([["t": 0, "segment": 0, "scroll": [0, 0], "geometry": geometry, "rects": ["e1": [10, 10, 100, 20]]]]), moved)
  try check(
    frames(result).map { $0["t"] as? Int } == [0, 500] && set(frames(result).first) == [10, 110, 100, 20]
      && set(frames(result).last) == [30, 110, 100, 20], "window move: \(String(describing: result))")

  // startOffsetMs: track frames before the first video frame merge into t = 0, frames after durationMs are dropped.
  var offset = base
  offset.startOffsetMs = 3000
  result = sidecar(
    track([
      ["t": 0, "segment": 0, "scroll": [0, 0], "geometry": geometry, "rects": ["e1": [10, 10, 100, 20]]],
      ["t": 2000, "segment": 0, "rects": ["e1": [10, 20, 100, 20]]],
      ["t": 3100, "segment": 0, "rects": ["e1": [10, 30, 100, 20]]],
      ["t": 4500, "segment": 0, "rects": ["e1": [10, 40, 100, 20]]],
    ]), offset)
  try check(
    frames(result).map { $0["t"] as? Int } == [0, 100] && set(frames(result).first) == [10, 120, 100, 20]
      && set(frames(result).last) == [10, 130, 100, 20], "start offset: \(String(describing: result))")
  // Offset and window times come from the host clock: record.start sent at 100 s, first frame at 103.25 s.
  let element = VideoElementRecording(
    folderID: "f", bridge: BrowserBridge(socketPath: "/nonexistent"), id: "x", sentAt: 100, browserScale: 2, pid: nil,
    bounds: window)
  let image = CGContext(
    data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
  var recorded = RecordingResult(
    video: URL(fileURLWithPath: "/nonexistent.mp4"), durationMs: 2000, width: 1000, height: 800, poster: image,
    frames: [], region: window, firstFrame: 103.25)
  let info = element.recordingInfo(recorded, windows: [(100, window), (104, window.offsetBy(dx: 20, dy: 0))])
  try check(
    info?.startOffsetMs == 3250 && info?.windows.map(\.t) == [-3250, 750] && info?.region == window
      && info?.browserScale == 2 && info?.durationMs == 2000, "recording info: \(String(describing: info))")
  // A window recording has no fixed area and gets no sidecar.
  recorded.region = nil
  try check(element.recordingInfo(recorded, windows: []) == nil, "window recording must not map")

  // No sidecar: no element visible, an invalid track, over the limits, elements turned off in the folder.
  try check(
    sidecar(track([["t": 0, "segment": 0, "scroll": [0, 0], "geometry": geometry]]), base) == nil, "no elements")
  try check(
    sidecar(
      track([["t": 0, "segment": 0, "scroll": [0, 0], "geometry": geometry, "rects": ["e1": [10, 2000, 100, 20]]]]),
      base) == nil, "element outside the viewport only")
  try check(
    sidecar(
      track([
        ["t": 100, "segment": 0, "scroll": [0, 0], "geometry": geometry, "rects": ["e1": [10, 10, 100, 20]]],
        ["t": 50, "segment": 0, "rects": ["e1": [10, 20, 100, 20]]],
      ]), base) == nil, "decreasing t must be refused")
  // Over the limits the sidecar is trimmed, not dropped: frames after the 4,000th and elements after the 5,000th are left out.
  var long = base
  long.durationMs = 10_000
  result = sidecar(
    track(
      [["t": 0, "segment": 0, "scroll": [0, 0], "geometry": geometry, "rects": ["e1": [10, 10, 100, 20]]]]
        + (1...4100).map { ["t": $0, "segment": 0, "rects": ["e1": [10, 10 + $0 % 2, 100, 20]]] }), long)
  try check(
    frames(result).count == VideoElementLimits.frames && frames(result).last?["t"] as? Int == 3999,
    "frames over the limit: \(frames(result).count)")
  var many: [String: Any] = [:]
  var rects: [String: Any] = [:]
  for number in 1...5001 {
    many["e\(number)"] = ["selector": "#x", "tag": "i"]
    if number <= 5000 { rects["e\(number)"] = [10, 10, 100, 20] }
  }
  result = sidecar(
    track(
      [
        ["t": 0, "segment": 0, "scroll": [0, 0], "geometry": geometry, "rects": rects],
        ["t": 100, "segment": 0, "rects": ["e5001": [10, 50, 100, 20], "e1": [10, 30, 100, 20]]],
      ], elements: many), base)
  try check(
    (result?["elements"] as? [String: Any])?.count == VideoElementLimits.elements
      && set(frames(result).last, "e5001") == nil && set(frames(result).last) == [10, 130, 100, 20],
    "elements over the limit: \(frames(result).count)")
  var folder = Topic(id: "video", name: "V", detail: "", folder: "/tmp", combined: false, combinedFile: "N.md")
  folder.contextPolicy = ContextPolicy()
  folder.contextPolicy?.includeElements = false
  let browser = BrowserWindow(
    pid: 0,
    target: ["windowBounds": ["x": 0, "y": 0, "width": 1000, "height": 800] as [String: CGFloat]])
  try check(
    VideoElementRecording.start(
      folder: folder, browser: browser, target: .region, bridge: BrowserBridge(socketPath: "/nonexistent"))
      == nil && VideoElementRecording.start(folder: nil, browser: browser, target: .region) == nil,
    "elements off or no folder must not start a track")
  // Long descriptions are cut to the sidecar limits.
  result = sidecar(
    track(
      [["t": 0, "segment": 0, "scroll": [0, 0], "geometry": geometry, "rects": ["e1": [10, 10, 100, 20]]]],
      elements: [
        "e1": [
          "selector": String(repeating: "s", count: 1200), "tag": "div", "text": String(repeating: "ž", count: 300),
        ]
      ]),
    base)
  let described = (result?["elements"] as? [String: [String: String]])?["e1"]
  try check(
    described?["selector"]?.count == 1000 && described?["text"]?.count == 200,
    "limits: \(String(describing: described))")
  print(
    "PASS: video element track maps to the ADR 0007 sidecar fixture; scroll, zoom, crop, window moves, start offset, trimming over the limits and no sidecar without visible elements, valid track or element policy"
  )
}
