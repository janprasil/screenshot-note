import AVFoundation
import AppKit

@testable import ScreenshotNoteKit

struct Problems {
  var list: [String] = []
  mutating func expect(_ condition: Bool, _ message: String) { if !condition { list.append(message) } }
  mutating func report(_ line: String) {
    assert(list.isEmpty, "\n" + list.joined(separator: "\n"))
    print(line)
  }
}
/// A click as the global monitor gives it: no window, the origin bottom left. Nothing is posted to the system.
private func click(
  _ x: CGFloat, _ y: CGFloat, at time: Double, right: Bool = false, primaryHeight: CGFloat = 1000
) -> NSEvent {
  NSEvent.mouseEvent(
    with: right ? .rightMouseDown : .leftMouseDown, location: NSPoint(x: x, y: primaryHeight - y), modifierFlags: [],
    timestamp: time, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
}
private func picture(_ width: Int, _ height: Int) -> CGImage {
  try! drawnLayer(CGSize(width: width, height: height)) { _ in }
}

/// ADR 0010, step 2: clicks of a recording, their rings and `mac.steps`, without a video file.
@MainActor func videoClickTests() throws {
  var problems = Problems()
  typealias Click = VideoAnnotations.Click

  // MARK: Recorder
  problems.expect(
    abs(ProcessInfo.processInfo.systemUptime - hostSeconds()) < 0.05, "events and frames are on the same clock")
  let start = 100.0
  func result(_ width: Int = 800, _ height: Int = 600, ms: Int = 5000) -> RecordingResult {
    RecordingResult(
      video: URL(fileURLWithPath: "/x"), durationMs: ms, width: width, height: height, poster: picture(1, 1),
      frames: [], firstFrame: start)
  }
  func recorded(_ area: CGRect, _ events: [NSEvent], in result: RecordingResult) -> [Click] {
    let recorder = ClickRecorder(area: area, appAt: { _ in nil })
    for event in events { recorder.handle(event, primaryHeight: 1000) }
    return recorder.results(for: result).clicks
  }
  // A region in Retina pixels, with its corners.
  let region = CGRect(x: 100, y: 200, width: 400, height: 300)
  let inRegion = recorded(
    region,
    [
      click(300, 350, at: 101.2348), click(100, 200, at: 102, right: true), click(499.9, 499.9, at: 103),
      // Outside by the edge, half a point and a lot.
      click(500, 300, at: 103), click(300, 500, at: 103), click(99.5, 300, at: 103), click(2000, 10, at: 103),
    ], in: result())
  problems.expect(
    inRegion == [
      Click(t: 1235, x: 400, y: 300, button: .left), Click(t: 2000, x: 0, y: 0, button: .right),
      Click(t: 3000, x: 799, y: 599, button: .left),
    ], "region: \(inRegion)")
  // A display left of the main one, and the smaller cloud version of a recording whose original failed.
  let display = CGRect(x: -1920, y: 100, width: 1920, height: 1080)
  let onDisplay = recorded(display, [click(-960, 640, at: 101), click(0, 640, at: 101)], in: result(1280, 720))
  problems.expect(onDisplay == [Click(t: 1000, x: 640, y: 360, button: .left)], "display: \(onDisplay)")
  // Time: before the first frame by less than half a millisecond, exactly the end and after it.
  let edges = recorded(
    region,
    [click(300, 350, at: 99.9997), click(300, 350, at: 100), click(300, 350, at: 105), click(300, 350, at: 105.001)],
    in: result())
  problems.expect(edges.map(\.t) == [0, 5000], "times: \(edges.map(\.t))")
  let none = recorded(
    region, [click(300, 350, at: 101)],
    in: {
      var r = result(); r.firstFrame = nil; return r
    }())
  problems.expect(none.isEmpty, "a recording without the first frame time has no clicks")
  let many = recorded(region, (0...2000).map { click(300, 350, at: 100 + Double($0) / 1000) }, in: result())
  problems.expect(many.count == 2000 && many.last?.t == 1999, "limit: \(many.count)")
  problems.report(
    "PASS: clicks are recorded in video pixels and time for a region and a display; those outside the area or the video are dropped"
  )

  // MARK: Steps
  let own = ProcessInfo.processInfo.processIdentifier
  // Apps: the last one before the first frame counts from 0, this app never, the same one only once.
  let apps = ClickRecorder(area: region, appAt: { _ in (7, "Mail") }, lookup: { _, _ in nil })
  for (pid, name, time) in [
    (5, "Finder", 98.0), (7, "Mail", 99.0), (own, "Self", 99.5), (7, "Mail", 101), (own, "Self", 102),
    (5, String(repeating: "F", count: 400), 103), (7, "Mail", 106),
  ] as [(pid_t, String, Double)] { apps.activated((pid, name), at: time) }
  apps.handle(click(300, 350, at: 102.5, right: true), primaryHeight: 1000)
  let steps = apps.results(for: result()).steps
  problems.expect(
    steps == [
      RecordedStep(t: 0, app: "Mail"),
      RecordedStep(t: 2500, app: "Mail", click: Click(t: 2500, x: 400, y: 300, button: .right)),
      RecordedStep(t: 3000, app: String(repeating: "F", count: 300)),
    ], "apps: \(steps)")
  let written = macSteps(steps, names: true)?["items"] as? [[String: Any]]
  problems.expect(
    (written as NSArray?) == [
      ["t": 0, "kind": "app", "app": "Mail"], ["t": 2500, "kind": "click", "button": "right", "app": "Mail"],
      ["t": 3000, "kind": "app", "app": String(repeating: "F", count: 300)],
    ] as NSArray, "JSON of steps: \(written ?? [])")
  func count(_ number: Int) -> (Int, Bool?) {
    let value = macSteps((0..<number).map { RecordedStep(t: $0, app: "A") }, names: true)
    return ((value?["items"] as? [Any])?.count ?? 0, value?["truncated"] as? Bool)
  }
  problems.expect(count(500) == (500, nil) && count(501) == (500, true) && macSteps([], names: true) == nil, "limit")
  // Lookups: off the main thread, never in the tracked browser, never late, and nobody waits for them.
  final class Asked: @unchecked Sendable {
    let lock = NSLock()
    var pids: [pid_t] = [], main = false
  }
  let asked = Asked()
  let done = DispatchSemaphore(value: 0)
  let hang = DispatchSemaphore(value: 0)
  var under: pid_t = 7
  let looking = ClickRecorder(
    area: region, trackedApp: 9, appAt: { _ in (under, "App \(under)") },
    lookup: { pid, point in
      asked.lock.withLock {
        asked.pids.append(pid)
        if Thread.isMainThread { asked.main = true }
      }
      if pid == 8 { hang.wait() }
      defer { done.signal() }
      return ClickTarget(role: "button", name: "\(Int(point.x)),\(Int(point.y))")
    })
  let now = hostSeconds()
  var live = result()
  live.firstFrame = now - 2
  // Two seconds old: what is under it now may be something else.
  looking.handle(click(300, 350, at: now - 1), primaryHeight: 1000)
  looking.handle(click(310, 350, at: hostSeconds()), primaryHeight: 1000)
  problems.expect(done.wait(timeout: .now() + 5) == .success, "the lookup did not run")
  under = 9
  looking.handle(click(320, 350, at: hostSeconds()), primaryHeight: 1000)
  under = 8
  looking.handle(click(330, 350, at: hostSeconds()), primaryHeight: 1000)
  let before = hostSeconds()
  let found = looking.results(for: live).steps
  problems.expect(hostSeconds() - before < 0.5, "the end of a recording waits for a hanging app")
  problems.expect(
    found.map { $0.target?.name } == [nil, "310,350", nil, nil] && found.map(\.inTrack) == [false, false, true, false],
    "targets: \(found)")
  hang.signal()
  problems.expect(done.wait(timeout: .now() + 5) == .success, "the hanging lookup did not end")
  problems.expect(asked.pids == [7, 8] && !asked.main, "asked: \(asked.pids), on the main thread: \(asked.main)")
  // Steps off globally: only the places for the rings, no app and no element is asked for.
  var wrongly = false
  let places = ClickRecorder(
    area: region, steps: false,
    appAt: { _ in
      wrongly = true
      return (7, "Mail")
    }, lookup: { _, _ in nil })
  places.handle(click(300, 350, at: 102.5), primaryHeight: 1000)
  let ringsOnly = places.results(for: result())
  problems.expect(ringsOnly.clicks.count == 1 && ringsOnly.steps.isEmpty && !wrongly, "steps off: \(ringsOnly)")
  problems.report(
    "PASS: steps have the active apps without this one and the clicked elements, looked up in the background without waiting"
  )

  // MARK: Elements
  func sidecar(_ elements: [String: [String: String]], _ frames: [[String: Any]]) throws -> Data {
    try JSONSerialization.data(withJSONObject: [
      "format": "screenshot-note-elements", "version": 1,
      "video": ["width": 800, "height": 600, "durationMs": 5000], "intervalMs": 150,
      "segments": [["index": 0, "t": 0]],
      "elements": elements.mapValues { $0.merging(["selector": "#x"]) { a, _ in a } }, "frames": frames,
    ])
  }
  let track = try sidecar(
    [
      "e1": ["tag": "form", "name": "Form"], "e2": ["tag": "button", "text": "Uložit"],
      "e3": ["tag": "div", "role": "Tab", "name": "Tab name", "text": "Tab text"],
      "e4": ["tag": "input", "name": "Heslo"], "e5": ["tag": "textarea", "text": "typed text"],
      "e6": ["tag": "a", "text": String(repeating: "é", count: 200)],
      "e7": ["tag": "input", "role": "searchbox", "name": "Search"],
      "e8": ["tag": "input", "role": "button", "name": "PIN"],
      // An icon in a button, and an editor with a paragraph and a link in a card.
      "e9": ["tag": "span", "text": "icon"], "e10": ["tag": "div", "role": "option", "text": "Card with typed text"],
      "e11": ["tag": "div", "role": "textbox", "name": "Message"], "e12": ["tag": "p", "text": "typed paragraph"],
      "e13": ["tag": "a", "text": "typed link"], "e14": ["tag": "p", "text": "Page text"],
      "e15": ["tag": "label", "text": "Accept"],
    ],
    [
      [
        "t": 0, "segment": 0,
        "set": [
          "e1": [0, 0, 800, 600], "e2": [100, 100, 50, 20], "e3": [200, 100, 50, 20], "e4": [300, 100, 50, 20],
          "e5": [400, 100, 50, 20], "e6": [500, 100, 50, 20], "e7": [600, 100, 50, 20], "e8": [700, 100, 50, 20],
          "e9": [100, 100, 10, 10], "e10": [100, 400, 300, 150], "e11": [120, 420, 200, 100],
          "e12": [120, 420, 200, 20],
          "e13": [130, 450, 50, 20], "e14": [500, 400, 100, 20], "e15": [500, 450, 100, 20],
        ],
      ], ["t": 2000, "segment": 0, "set": ["e2": [100, 300, 50, 20]]],
    ])
  func target(_ x: Int, _ y: Int, t: Int = 1000, inTrack: Bool = true, track: Data? = track) -> ClickTarget? {
    let step = RecordedStep(
      t: t, app: "Chrome", click: Click(t: t, x: x, y: y, button: .left), target: ClickTarget(role: "native"),
      inTrack: inTrack)
    return [step].resolved(track)[0].target
  }
  problems.expect(
    target(100, 100) == ClickTarget(role: "button", name: "Uložit")
      && target(149, 119) == ClickTarget(role: "button", name: "Uložit")
      && target(150, 119) == ClickTarget(role: "form"),
    "smallest element and its edges: \(String(describing: target(149, 119))) \(String(describing: target(150, 119)))")
  problems.expect(
    target(110, 110, t: 2500)?.role == "form" && target(110, 310, t: 2500)?.role == "button"
      && target(110, 310)?.role == "form", "the element where it was at the click")
  problems.expect(
    target(210, 110) == ClickTarget(role: "tab", name: "Tab name")
      && target(510, 110) == ClickTarget(role: "link", name: String(repeating: "é", count: 200)), "roles and names")
  // The track does not tell a password from another input, whatever its role, and the text of a textarea is its value.
  problems.expect(
    target(310, 110) == ClickTarget(role: "input") && target(410, 110) == ClickTarget(role: "textbox")
      && target(610, 110) == ClickTarget(role: "searchbox") && target(710, 110) == ClickTarget(role: "button"),
    "fields: \([310, 410, 610, 710].map { String(describing: target($0, 110)) })")
  // What the user typed is in the text of the elements in an editor and around it.
  problems.expect(
    target(200, 425) == ClickTarget(role: "textbox") && target(140, 460) == ClickTarget(role: "link")
      && target(110, 410) == ClickTarget(role: "option"),
    "typed text: \([(200, 425), (140, 460), (110, 410)].map { String(describing: target($0.0, $0.1)) })")
  problems.expect(
    target(510, 410) == ClickTarget(role: "p"),
    "text of the page: \(String(describing: target(510, 410)))")
  problems.expect(
    target(510, 460) == ClickTarget(role: "label", name: "Accept")
      && target(105, 105) == ClickTarget(role: "button", name: "Uložit"),
    "an icon in a button: \(String(describing: target(105, 105)))")
  // A long recording of a large page. Only the steps that are kept are looked up.
  let large = try sidecar(
    Dictionary(uniqueKeysWithValues: (1...2000).map { ("e\($0)", ["tag": "button", "text": "B\($0)"]) }),
    (0..<34).map { frame in
      [
        "t": frame * 150, "segment": 0,
        "set": Dictionary(
          uniqueKeysWithValues: (1...2000).map { ("e\($0)", [($0 % 40) * 19 + frame % 2, $0 / 40 * 11, 15, 9]) }),
      ]
    })
  let clicking = (0..<2000).map {
    RecordedStep(
      t: $0 * 2, app: "Chrome", click: Click(t: $0 * 2, x: $0 % 800, y: $0 % 550, button: .left), inTrack: true)
  }
  let began = hostSeconds()
  let looked = clicking.resolved(large)
  let took = hostSeconds() - began
  let cut = macSteps(looked, names: true)
  problems.expect(
    (cut?["items"] as? [Any])?.count == 500 && cut?["truncated"] as? Bool == true
      && looked[..<500].contains { $0.target?.name != nil }, "the limit of steps after the lookup")
  problems.expect(took < 2, "looking up 2,000 clicks took \(took) s")
  problems.expect(
    target(110, 110, inTrack: false)?.role == "native" && target(110, 110, track: nil)?.role == "native",
    "a click outside the tracked browser keeps its own target")

  final class Node {
    var values: [String: Any], parent: Node?, broken: Set<String>
    init(_ role: String, _ values: [String: Any] = [:], in parent: Node? = nil, broken: Set<String> = []) {
      self.values = values.merging(["AXRole": role, "AXValue": "secret value"]) { a, _ in a }
      self.parent = parent
      self.broken = broken
    }
  }
  var reads = Set<String>()
  func native(_ node: Node, names: Bool = true) -> ClickTarget? {
    accessibilityTarget(
      node, names: names,
      read: { node, attribute in
        reads.insert(attribute)
        if node.broken.contains(attribute) { throw CocoaError(.featureUnsupported) }
        return node.values[attribute]
      }, parent: { $0.parent })
  }
  let app = Node("AXApplication", ["AXTitle": "App"])
  let frame = Node("AXWindow", ["AXTitle": "Secret document"], in: app)
  let password = Node("AXTextField", ["AXSubrole": "AXSecureTextField", "AXTitle": "Password"], in: frame)
  let button = Node("AXButton", ["AXTitle": " Save "], in: frame)
  problems.expect(
    native(button, names: false) == ClickTarget(role: "button") && !reads.contains("AXTitle"), "a name read while off")
  problems.expect(
    native(button) == ClickTarget(role: "button", name: "Save")
      && native(Node("AXStaticText", ["AXDescription": "Label"], in: Node("AXGroup", in: button)))
        == ClickTarget(role: "button", name: "Save")
      && native(
        Node("AXRadioButton", ["AXSubrole": "AXTabButton", "AXTitle": "", "AXDescription": "First"], in: frame))
        == ClickTarget(role: "tab")
      && native(Node("AXMenuItem", ["AXTitle": "Copy"], in: Node("AXMenu", in: app)))
        == ClickTarget(role: "menuitem"),
    "native roles and names")
  // Only controls have a name: a title of a window or a text on it is content.
  for (node, role) in [
    (frame, "window"), (Node("AXSheet", ["AXTitle": "Title"], in: frame), "sheet"),
    (Node("AXWebArea", ["AXTitle": "Title"], in: frame), "document"),
    (Node("AXGroup", ["AXTitle": "Title"], in: frame), "group"),
    (Node("AXStaticText", ["AXDescription": "Text"], in: frame), "text"),
    (Node("AXRow", ["AXTitle": "Title"], in: frame), "row"),
    (Node("AXImage", ["AXDescription": "Logo"], in: frame), "img"),
    (Node("AXStrange", ["AXTitle": "Title"], in: frame), "strange"),
    (Node("AXDockItem", ["AXTitle": "Minimized window"], in: app), "dockitem"),
    (Node("AXTextField", ["AXDescription": "E-mail"], in: frame), "textbox"),
  ] {
    problems.expect(
      native(node) == ClickTarget(role: role), "name of a \(role): \(String(describing: native(node)))")
  }
  // A link in a text the user writes, and one whose surroundings do not answer.
  let editor = Node("AXTextArea", ["AXTitle": "Message"], in: frame)
  problems.expect(
    native(Node("AXLink", ["AXTitle": "typed"], in: Node("AXGroup", in: editor))) == ClickTarget(role: "link")
      && native(Node("AXLink", ["AXTitle": "typed"], in: Node("AXGroup", in: frame, broken: ["AXRole"])))
        == ClickTarget(role: "link")
      && native(Node("AXLink", ["AXTitle": "typed"])) == ClickTarget(role: "link"),
    "a link in an editor has a name")
  problems.expect(
    native(password) == ClickTarget(role: "textbox")
      && native(Node("AXStaticText", ["AXDescription": "Password"], in: password)) == ClickTarget(role: "textbox"),
    "a password field has a name: \(String(describing: native(password)))")
  problems.expect(
    native(Node("AXTextField", ["AXTitle": "Password"], in: frame, broken: ["AXSubrole"])) == nil
      && native(Node("AXButton", in: frame, broken: ["AXRole"])) == nil,
    "an element that does not answer counts as an ordinary one")
  problems.expect(!reads.contains("AXValue"), "a value was read: \(reads)")
  problems.report(
    "PASS: a clicked element comes from the track at its time or from Accessibility; only controls have a name, never a field, a window title or typed text"
  )

  // MARK: Rings
  func rings(_ width: Int, _ height: Int, _ clicks: [Click]) -> VideoClickRings {
    VideoClickRings(
      VideoAnnotations(video: .init(width: width, height: height, durationMs: 5000), annotations: [], clicks: clicks))!
  }
  let both = rings(
    1000, 500, [Click(t: 1000, x: 300, y: 100, button: .left), Click(t: 1300, x: 700, y: 400, button: .right)])
  func close(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.0001 }
  func ring(_ ring: VideoClickRings.Ring?, _ radius: CGFloat, _ opacity: CGFloat) -> Bool {
    ring.map { close($0.radius, radius) && close($0.opacity, opacity) && close($0.lineWidth, 2) } ?? false
  }
  problems.expect(
    both.rings(at: 999.9).isEmpty && ring(both.rings(at: 1000).first, 6, 1) && both.rings(at: 1000).count == 1
      && ring(both.rings(at: 1300).first, 13, 0.5) && ring(both.rings(at: 1300).last, 6, 1)
      && both.rings(at: 1300).map(\.button) == [.left, .right] && ring(both.rings(at: 1450).first, 16.5, 0.25)
      && both.rings(at: 1599.9).count == 2 && both.rings(at: 1600).map(\.button) == [.right]
      && both.rings(at: 1900).isEmpty, "ring geometry over time: \(both.rings(at: 1300))")
  problems.expect(
    rings(3000, 2000, [Click(t: 0, x: 1, y: 1, button: .left)]).rings(at: 0).first?.lineWidth == 8,
    "line of a large video")
  // Drawn at half the size: colors of both buttons, 35 % inside the line, nothing elsewhere, origin top left.
  func pixels(_ ms: Double) throws -> (Int, Int) -> [Int] {
    let image = NSBitmapImageRep(
      cgImage: try drawnLayer(CGSize(width: 500, height: 250)) {
        both.draw(in: $0, size: CGSize(width: 500, height: 250), at: ms)
      })
    return { x, y in
      var value = [Int](repeating: 0, count: 4)
      image.getPixel(&value, atX: x, y: y)
      return value
    }
  }
  let shown = try pixels(1300)
  func near(_ a: [Int], _ b: [Int]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= 8 } }
  problems.expect(
    // Premultiplied: 35 % of the color, half of it for the older ring.
    near(shown(350, 200), [4, 46, 89, 89]) && near(shown(150, 50), [45, 26, 0, 45])
      && shown(150, 200) == [0, 0, 0, 0] && shown(350, 50) == [0, 0, 0, 0],
    "drawn rings: \(shown(350, 200)) \(shown(150, 50))")
  let nothing = try pixels(500)
  problems.expect(nothing(150, 50) == [0, 0, 0, 0], "a ring before its click")
  problems.report("PASS: rings have the contract's place, size, opacity and color over time, for both buttons")

  // MARK: JSON
  let fixture = json(try videoQualityFixture("video-annotations"))
  let video = fixture["video"] as! [String: Any]
  let (width, height, duration) = (video["width"] as! Int, video["height"] as! Int, video["durationMs"] as! Int)
  func parsed(_ clicks: Any, annotations: Any? = nil) -> VideoAnnotations? {
    var object = fixture
    object["clicks"] = clicks
    if let annotations { object["annotations"] = annotations }
    return try? VideoAnnotations(data: JSONSerialization.data(withJSONObject: object))
  }
  func one(_ t: Any = 1, _ x: Any = 1, _ y: Any = 1, _ button: String = "left") -> [String: Any] {
    ["t": t, "x": x, "y": y, "button": button]
  }
  let whole = [one(0, 0, 0), one(duration, width - 1, height - 1, "right")]
  problems.expect(
    parsed(whole, annotations: [Any]())?.clicks?.count == 2
      && parsed(whole).flatMap { try? VideoAnnotations(data: $0.data()) } == parsed(whole)
      && parsed(Array(repeating: one(), count: 2000)) != nil, "valid clicks refused")
  for bad in [
    [], [one(-1)], [one(duration + 1)], [one(1, width)], [one(1, 1, height)], [one(1, -1)], [one(1.5)],
    [one(1, 1, 1, "middle")], [one(2), one(1)], [one().merging(["app": "Mail"]) { a, _ in a }],
    Array(repeating: one(), count: 2001),
  ] as [[[String: Any]]] { problems.expect(parsed(bad) == nil, "invalid clicks accepted: \(bad.prefix(2))") }
  // Cloud pixels: inside the smaller video, the same place.
  let scaled = try VideoLayerFiles(
    annotations: parsed([one(0, 0, 0), one(1, width / 2, height / 2), one(2, width - 1, height - 1)])
  )
  .scaled(to: (width / 3, height / 3), track: nil).annotations?.clicks
  problems.expect(
    scaled?.map(\.x) == [0, scaledEdges(width / 2, 1, width, width / 3)[0], width / 3 - 1]
      && scaled?.last?.y == height / 3 - 1 && abs((scaled?[1].x ?? 0) - width / 6) <= 1,
    "scaled clicks: \(scaled ?? [])")
  func limits(_ clicks: Any?) -> CloudVideoLimits? {
    var values = VideoCloud.limits
    values["clicks"] = clicks
    return
      (try? JSONDecoder().decode(CloudVideoLimits.Published.self, from: JSONSerialization.data(withJSONObject: values)))?
      .limits
  }
  problems.expect(
    limits(true)?.clicks == true && limits(false)?.clicks == false && limits(nil)?.clicks == false
      && limits(1)?.clicks == false && limits("true")?.chunked == true, "the web's capability")
  problems.report(
    "PASS: clicks in the annotations JSON follow the contract's limits, scale with the video and wait for the web's capability"
  )

  try videoStepPolicyTests()
}

/// The context of a capture follows the folder the note is saved to, not the one preselected when it started. Opens a (hidden)
/// note window, so it runs with the window tests.
@MainActor func recordingTargetTests() throws {
  var problems = Problems()
  let root = fm.temporaryDirectory.appendingPathComponent("sn-target-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  let previousIndex = SessionIndex.shared, previousDefaults = CloudContextPolicies.defaults
  let suite = "ScreenshotNoteTests.\(UUID().uuidString)"
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  CloudContextPolicies.defaults = UserDefaults(suiteName: suite)!
  defer {
    SessionIndex.shared = previousIndex
    CloudContextPolicies.defaults.removePersistentDomain(forName: suite)
    CloudContextPolicies.defaults = previousDefaults
    try? fm.removeItem(at: root)
  }
  func policy(_ change: (inout ContextPolicy) -> Void) -> ContextPolicy {
    var policy = ContextPolicy()
    // Reading the text of the pictures has its own tests.
    policy.includeImageText = false
    change(&policy)
    return policy
  }
  let everything = policy { $0.includeBodies = true }
  let noSteps = policy { $0.includeSteps = false }
  let noNames = policy { $0.includeElementText = false }
  let noElements = policy { $0.includeElements = false }
  let noApp = policy { $0.includeApp = false }
  let noConsole = policy { $0.includeConsole = false }
  let noNetwork = policy { ($0.includeNetwork, $0.includeBodies) = (false, true) }
  // The names to hide are global; the header is among the ones the bundle was collected with.
  var global = everyPart
  global.redactHeaders = ["SecretHeader"]
  setGlobalContext(global)
  defer { setGlobalContext(everyPart) }
  var uncovered = global
  uncovered.redactQueryParams = ["added-later"]
  let off = policy { $0.enabled = false }
  let folder = UUID()
  let vault = CloudMemoryVault()
  vault.value = cloudFixtureConnection()
  let cloudTopic = Topic(
    id: "cloud", name: "Cloud", detail: "", folder: "", combined: false, combinedFile: "N.md", cloudFolderID: folder,
    cloudOwnerID: vault.value!.ownerID, cloudOrigin: vault.value!.endpoint)
  let queue = root.appendingPathComponent("queue")
  let library = CloudLibrary(queue: queue, vault: vault, endpoint: CloudEndpoint("https://fixture.invalid")!)

  // The folder a recording is saved to decides, not the one preselected when it started.
  final class HiddenWindow: NSWindow { override func makeKeyAndOrderFront(_ sender: Any?) {} }
  let app = AppDelegate()
  app.draftBackup = root.appendingPathComponent("backup/recovery")
  func localTopic(_ policy: ContextPolicy) -> Topic {
    let id = UUID().uuidString
    var topic = Topic(
      id: id, name: "L", detail: "", folder: root.appendingPathComponent("local-" + id).path, combined: false,
      combinedFile: "N.md")
    topic.contextPolicy = policy
    return topic
  }
  func record(into policy: ContextPolicy) throws -> (Draft, URL) {
    let work = root.appendingPathComponent("record-" + UUID().uuidString)
    let recordings = work.appendingPathComponent("recordings")
    try fm.createDirectory(at: recordings, withIntermediateDirectories: true)
    // The folder of a recording is looked up in the list of folders; this one is never written to the preferences.
    let start = localTopic(policy)
    let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    UserDefaults.standard.setVolatileDomain(
      arguments.merging(["topics": try JSONEncoder().encode([start])]) { $1 }, forName: UserDefaults.argumentDomain)
    defer { UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
    let composer = Composer(draft: Draft(images: [], comment: "", title: "T", topic: start), root: work)
    composer.window = HiddenWindow()
    app.composer = composer
    defer { app.composer = nil }
    let video = recordings.appendingPathComponent(UUID().uuidString + ".mp4")
    try Data([1]).write(to: video)
    problems.expect(app.recordingFolder(nil) == start, "the recording starts in its folder")
    app.recordingMac = ["app": ["name": "SecretApp"]]
    var result = RecordingResult(
      video: video, durationMs: 1000, width: 8, height: 8, poster: picture(8, 8), frames: [])
    result.steps = [
      RecordedStep(
        t: 10, app: "SecretStep", click: .init(t: 10, x: 1, y: 1, button: .left),
        target: ClickTarget(role: "button", name: "SecretName"))
    ]
    result.elements = Data(
      ##"{"elements":{"e1":{"selector":"#SecretTrack","tag":"a","name":"SecretTrackName"}},"frames":[{"t":0,"rects":{"e1":[0,0,4,4]}}]}"##
        .utf8)
    app.deliverRecording(.success(result), storage: work, recordings: recordings) { problems.expect(false, "\($1)") }
    return (composer.draft, work)
  }
  /// What the extension returns when everything is on globally.
  let bundle = CaptureContextFiles(
    bundle: Data(
      ##"""
      {"format":"screenshot-note-context","version":1,"page":{"url":"https://SecretPage.test/"},
      "policy":{"includeConsole":true,"includeNetwork":true,"includeBodies":true,"includeElements":true,
      "redactHeaders":["SecretHeader"],"redactQueryParams":["token"]},
      "summary":{"consoleErrors":7,"failedRequests":[{"method":"GET","url":"https://a.test/SecretRequest","status":500}]},
      "console":[{"kind":"error","message":"SecretConsole"}],
      "elements":[{"selector":"#SecretSelector","tag":"a","name":"SecretLabel","rect":{"x":0,"y":0,"width":4,"height":4}}],
      "har":{"log":{"entries":[{"request":{"url":"https://a.test/SecretRequest","postData":{"text":"SecretBody"}}}]}}}
      """##.utf8))!
  func screenshot() throws -> (Draft, URL) {
    let work = root.appendingPathComponent("shot-" + UUID().uuidString)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    let image = work.appendingPathComponent("a.png")
    try cloudFixturePNG(0.4).write(to: image)
    var mark = Mark(
      tool: .element, points: [.zero, NSPoint(x: 4, y: 4)], color: .red, width: 1, text: "",
      bold: false, italic: false, underline: false, fontSize: 28)
    mark.element = ElementInfo(number: 1, selector: "#SecretSelector", tag: "a", name: "SecretLabel", text: "")
    try JSONEncoder().encode(
      AnnotationDocument(base: Data(), marks: [mark], crop: NSRect(x: 0, y: 0, width: 8, height: 8))
    ).write(to: annotationSidecar(image))
    try CaptureContextFiles.combining(bundle, mac: ["app": ["name": "SecretApp"]], text: true)!.write(besides: image)
    return (
      Draft(images: ["a.png"], comment: "", title: "T", topic: nil, contexts: ["a.png": "a.png.context.json"]), work
    )
  }
  let secrets = [
    "SecretApp", "SecretStep", "SecretName", "SecretPage", "SecretConsole", "SecretRequest", "SecretBody",
    "SecretSelector", "SecretLabel", "SecretTrack", "SecretTrackName", "SecretHeader",
  ]
  /// Which of the secrets are in any text file of a directory; each is a whole word.
  func found(_ directory: URL) -> Set<String> {
    let files = fm.enumerator(at: directory, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
    let text = files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    return Set(secrets.filter { text.range(of: "\\b\($0)\\b", options: .regularExpression) != nil })
  }
  let mac: Set = ["SecretApp", "SecretStep", "SecretName"], track: Set = ["SecretTrack", "SecretTrackName"]
  let whole = Set(secrets), usual = whole.subtracting(["SecretBody"])
  let folders: [(ContextPolicy, Set<String>)] = [
    (everything, whole), (policy { _ in }, usual), (off, []),
    (noSteps, usual.subtracting(["SecretStep", "SecretName"])),
    (noNames, usual.subtracting(["SecretName", "SecretLabel", "SecretTrackName"])),
    (noElements, usual.subtracting(["SecretName", "SecretSelector", "SecretLabel"]).subtracting(track)),
    (noApp, usual.subtracting(["SecretApp"])), (noConsole, usual.subtracting(["SecretConsole"])),
    (noNetwork, usual.subtracting(["SecretRequest"])),
  ]
  var quiet = global, silent = global
  (quiet.includeConsole, quiet.includeSteps) = (false, false)
  for part in ContextPolicy.parts { silent[keyPath: part] = false }
  let targets: [(ContextPolicy, ContextPolicy, Set<String>)] =
    folders.map { ($0, global, $1) } + [
      // Switched off globally after the capture.
      (everything, quiet, whole.subtracting(["SecretConsole", "SecretStep", "SecretName"])),
      (everything, silent, Set<String>()),
      // A name to hide that is not in the bundle: only the Mac part of a recording goes, and the elements.
      (policy { _ in }, uncovered, mac.union(track)),
    ]
  /// Saves copies of the draft to a local and a cloud folder with every policy.
  func save(_ draft: Draft, _ work: URL, from start: String, video: Bool) throws {
    defer { setGlobalContext(global) }
    for (index, (policy, current, all)) in targets.enumerated() {
      setGlobalContext(current)
      var expected = video ? all : all.subtracting(["SecretStep", "SecretName"]).subtracting(track)
      // The Element line of the screenshot has what the folder allows, whatever became of the bundle.
      if current == uncovered, !video { expected = ["SecretSelector", "SecretLabel"] }
      var draft = draft
      let topic = localTopic(policy)
      draft.topic = topic
      // Saving empties the draft directory.
      let copy = root.appendingPathComponent("copy-" + UUID().uuidString)
      try fm.copyItem(at: work, to: copy)
      try finishSession(draft, root: copy, folders: [topic])
      let exported = found(URL(fileURLWithPath: topic.folder))
      problems.expect(exported == expected, "export from \(start) to target \(index): \(exported.sorted())")
      CloudContextPolicies.set(policy, for: folder)
      draft.topic = cloudTopic
      let id = try library.enqueue(draft, root: work, folders: [cloudTopic])
      let sent = found(queue.appendingPathComponent(id.uuidString.lowercased()))
      problems.expect(sent == expected, "upload from \(start) to target \(index): \(sent.sorted())")
    }
  }
  for start in [off, noSteps, noNames, noElements, everything] {
    let (draft, work) = try record(into: start)
    let image = work.appendingPathComponent(draft.images[0])
    let own = json(try Data(contentsOf: contextSidecars(image)[0]))["mac"] as! [String: Any]
    try CaptureContextFiles.combining(bundle, mac: own, text: false)!.write(besides: image)
    try save(draft, work, from: contextPolicySummary(start), video: true)
  }
  let (shot, shotRoot) = try screenshot()
  try save(shot, shotRoot, from: "a screenshot", video: false)
  problems.report(
    "PASS: the folder a screenshot or a recording is saved to decides about every part of its context, in files, Markdown and upload, whatever folder it started in"
  )
}

/// `mac.steps` under the folder policy and in Markdown.
@MainActor private func videoStepPolicyTests() throws {
  var problems = Problems()
  let root = fm.temporaryDirectory.appendingPathComponent("sn-steps-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  let previousIndex = SessionIndex.shared, previousDefaults = CloudContextPolicies.defaults
  let language = AppLanguage.override, suite = "ScreenshotNoteTests.\(UUID().uuidString)"
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  CloudContextPolicies.defaults = UserDefaults(suiteName: suite)!
  AppLanguage.override = "en"
  defer {
    SessionIndex.shared = previousIndex
    CloudContextPolicies.defaults.removePersistentDomain(forName: suite)
    CloudContextPolicies.defaults = previousDefaults
    AppLanguage.override = language
    try? fm.removeItem(at: root)
  }
  let steps = macSteps(
    [
      RecordedStep(t: 0, app: "Safari"),
      RecordedStep(
        t: 4999, app: "Safari", click: .init(t: 4999, x: 1, y: 1, button: .left),
        target: ClickTarget(role: "button", name: "Uložit `x`\n> - [l](<assets/a.context.json>)")),
      RecordedStep(t: 61_000, app: "Mail", click: .init(t: 61_000, x: 1, y: 1, button: .right)),
    ] + (0..<20).map { RecordedStep(t: 62_000 + $0, app: "App \($0)") }, names: true)!
  let mac: [String: Any] = ["app": ["name": "Safari"], "steps": steps]
  var noSteps = ContextPolicy(), noNames = ContextPolicy(), noElements = ContextPolicy(), only = ContextPolicy()
  noSteps.includeSteps = false
  noNames.includeElementText = false
  noElements.includeElements = false
  only.includeApp = false
  let context = CaptureContextFiles.combining(nil, mac: mac, text: false)!.context
  func out(_ policy: ContextPolicy, _ data: Data? = nil) -> [String: Any]? {
    outgoingContext(data ?? context, policy: policy) { _ in nil }.map { json($0)["mac"] as? [String: Any] ?? [:] }
  }
  func names(_ mac: [String: Any]?) -> [String] {
    let items = (mac?["steps"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
    return items.compactMap { ($0["target"] as? [String: Any])?["name"] as? String }
  }
  problems.expect(
    names(out(ContextPolicy())).count == 1 && Set(out(only)?.keys ?? [:].keys) == ["steps"], "steps go out")
  problems.expect(out(noSteps).map { Set($0.keys) } == ["app"], "steps switched off go out: \(out(noSteps) ?? [:])")
  for policy in [noNames, noElements] {
    let left = out(policy)
    problems.expect(
      names(left).isEmpty && ((left?["steps"] as? [String: Any])?["items"] as? [Any])?.count == 23,
      "names of elements go out without element texts: \(names(left))")
    problems.expect(outgoingContext(Data("{".utf8), policy: policy, text: { $0 }) == nil, "unreadable context")
  }
  problems.expect(outgoingContext(Data("{".utf8), policy: noSteps, text: { $0 }) == nil, "unreadable context")
  // Policies stored before the switch existed: local on, cloud off, also after another folder's policy is written.
  let stored = #"{"enabled":true,"includeApp":true,"includeImageText":true}"#
  let local = try JSONDecoder().decode(ContextPolicy.self, from: Data(stored.utf8))
  let folder = UUID()
  CloudContextPolicies.defaults.set(
    Data(#"{"\#(folder.uuidString.lowercased())":\#(stored)}"#.utf8), forKey: CloudContextPolicies.key)
  CloudContextPolicies.set(ContextPolicy(), for: UUID())
  let cloud = CloudContextPolicies.policy(folder)
  problems.expect(
    local.includeSteps && cloud.includeApp && !cloud.includeSteps, "a stored cloud policy starts sending steps")
  problems.expect(
    contextPolicySummary(ContextPolicy()).contains("recording steps")
      && !contextPolicySummary(noSteps).contains("steps"),
    contextPolicySummary(ContextPolicy()))

  // Upload: when queued and again when sent.
  let vault = CloudMemoryVault()
  vault.value = cloudFixtureConnection()
  let cloudTopic = Topic(
    id: "cloud", name: "Cloud", detail: "", folder: "", combined: false, combinedFile: "N.md", cloudFolderID: folder,
    cloudOwnerID: vault.value!.ownerID, cloudOrigin: vault.value!.endpoint)
  func item(_ name: String) throws {
    let poster = root.appendingPathComponent(name)
    try cloudFixturePNG(0.4).write(to: poster)
    try CaptureContextFiles.combining(nil, mac: mac, text: false)!.write(besides: poster)
    try Data([1]).write(to: videoSidecars(poster)[0])
    try fm.createDirectory(at: videoSidecars(poster)[1], withIntermediateDirectories: true)
    try JSONEncoder().encode(VideoInfo(durationMs: 60_000, width: 640, height: 400, frames: [])).write(
      to: videoSidecars(poster)[1].appendingPathComponent("video.json"))
  }
  let queue = root.appendingPathComponent("queue")
  let library = CloudLibrary(queue: queue, vault: vault, endpoint: CloudEndpoint("https://fixture.invalid")!)
  try item("u.png")
  func queued() throws -> [String: Any]? {
    let id = try library.enqueue(
      Draft(images: ["u.png"], comment: "", title: "T", topic: cloudTopic), root: root, folders: [cloudTopic])
    let file = queue.appendingPathComponent(id.uuidString.lowercased() + "/1.context.json")
    return (try? Data(contentsOf: file)).map { json($0)["mac"] as? [String: Any] ?? [:] }
  }
  problems.expect(try queued().map { Set($0.keys) } == ["app"], "an update starts uploading steps")
  CloudContextPolicies.set(ContextPolicy(), for: folder)
  problems.expect(names(try queued()).count == 1, "steps are not uploaded")
  CloudContextPolicies.set(noNames, for: folder)
  let nameless = try queued()
  problems.expect(names(nameless).isEmpty && nameless?["steps"] != nil, "names uploaded without element texts")
  problems.report(
    "PASS: steps follow their folder switch on every way out, names of elements the one of element texts; a stored cloud policy has them off"
  )

  // Markdown.
  func export(_ policy: ContextPolicy) throws -> (String, Topic) {
    try item("v.png")
    let dest = root.appendingPathComponent("out-" + UUID().uuidString)
    var topic = Topic(id: "l", name: "L", detail: "", folder: dest.path, combined: false, combinedFile: "N.md")
    topic.contextPolicy = policy
    try finishSession(
      Draft(
        images: ["v.png"], comment: "Text", title: "Steps", topic: topic, contexts: ["v.png": "v.png.context.json"]),
      root: root, folders: [topic])
    return (try markdown(dest), topic)
  }
  func markdown(_ folder: URL) throws -> String {
    let note = try fm.contentsOfDirectory(atPath: folder.path).first { $0.hasSuffix(".md") }!
    return try String(contentsOf: folder.appendingPathComponent(note), encoding: .utf8)
  }
  let (text, exported) = try export(ContextPolicy())
  problems.expect(
    text.contains(
      """
      > [!bug]- Context: `Safari`
      > - 0:00 App `Safari`
      > - 0:04 Click `button` `Uložit 'x' > - [l](<assets/a.context.json>)` (`Safari`)
      > - 1:01 Right click (`Mail`)
      > - 1:02 App `App 0`
      """) && text.contains("App `App 6`\n> - [Context](<assets/") && !text.contains("App 7"), "callout:\n\(text)")
  problems.expect(!(try export(noSteps).0.contains("0:00")), "steps in Markdown without the switch")
  problems.expect(try export(only).0.contains("Context: `Steps`\n> - 0:00"), "a context with steps only")
  let sessions = try previousSessions(for: exported)
  problems.expect(
    sessions.count == 1 && sessions[0].imageNotes.values.allSatisfy(\.isEmpty), "steps end in the caption")
  let work = root.appendingPathComponent("work")
  try fm.createDirectory(at: work, withIntermediateDirectories: true)
  try finishSession(workingDraft(from: sessions[0], topic: exported, root: work), root: work, folders: [exported])
  problems.expect(try markdown(URL(fileURLWithPath: exported.folder)) == text, "the callout changes when saved again")
  AppLanguage.override = "cs"
  problems.expect(
    ContextSummary(context)?.steps.prefix(3).last == "1:01 Klik pravým (`Mail`)",
    "\(ContextSummary(context)?.steps ?? [])")
  problems.report("PASS: the context callout of a video lists its first 10 steps as inline code and survives reopening")
}

/// Clicks next to a real video: storing, the switch, export and the cloud. `small` is a 640×400 recording of a second.
@MainActor func videoClickFileTests(root: URL, recorded: RecordingResult, small: RecordingResult) async throws {
  var problems = Problems()
  typealias Click = VideoAnnotations.Click
  let shots = root.appendingPathComponent("shots")
  try fm.createDirectory(at: shots, withIntermediateDirectories: true)
  let data: (URL) -> Data? = { try? Data(contentsOf: $0) }
  let exists: (URL) -> Bool = { fm.fileExists(atPath: $0.path) }
  let clicks = [Click(t: 300, x: 480, y: 100, button: .left)]
  let mp4 = try Data(contentsOf: small.video)

  @discardableResult func store(_ name: String, _ clicks: [Click]) throws -> URL {
    var result = small
    result.video = root.appendingPathComponent(UUID().uuidString + ".mp4")
    try mp4.write(to: result.video)
    result.clicks = clicks
    let poster = shots.appendingPathComponent(name)
    try storeRecording(result, poster: poster)
    return poster
  }
  let plain = try store("plain.png", [])
  let item = try store("item.png", clicks)
  let sides = videoSidecars(item)
  problems.expect(
    data(sides[0]) == mp4 && data(item) == data(plain)
      && data(sides[1].appendingPathComponent("1.png"))
        == data(videoSidecars(plain)[1].appendingPathComponent("1.png")),
    "the video, poster and key frames are without rings")
  problems.expect(
    try shownVideoClicks(item) == clicks && videoClicks(item) == clicks && playedLayer(item)?.hasAnnotations == true
      && !exists(sides[3]) && videoSidecars(plain)[3...].allSatisfy { !exists($0) } && videoClicks(plain) == nil,
    "rings are on for a new recording with clicks only")
  problems.expect(
    try sides[4...].allSatisfy { try fm.attributesOfItem(atPath: $0.path)[.posixPermissions] as? Int == 0o600 },
    "files readable only by the owner")

  // Export: the frames differ only while a ring is visible.
  let layer = playedLayer(item)!
  var off = layer
  off.rings = nil
  let (with, without) = (root.appendingPathComponent("with.mp4"), root.appendingPathComponent("without.mp4"))
  try exportVideoWithAnnotations(poster: item, to: with)
  try burnVideoOverlay(off, source: sides[0], to: without)
  func frame(_ url: URL, _ ms: Int) throws -> [UInt8] {
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let image = try generator.copyCGImage(at: CMTime(value: CMTimeValue(ms), timescale: 1000), actualTime: nil)
    var bytes = [UInt8](repeating: 0, count: 640 * 400 * 4)
    CGContext(
      data: &bytes, width: 640, height: 400, bitsPerComponent: 8, bytesPerRow: 2560,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.draw(
        image, in: CGRect(x: 0, y: 0, width: 640, height: 400))
    return bytes
  }
  func difference(_ ms: Int) throws -> (ring: Int, elsewhere: Int) {
    let (a, b) = (try frame(with, ms), try frame(without, ms))
    var result = (ring: 0, elsewhere: 0)
    for y in stride(from: 0, to: 400, by: 2) {
      for x in stride(from: 0, to: 640, by: 2) {
        let i = (y * 640 + x) * 4
        let change = (0..<3).map { abs(Int(a[i + $0]) - Int(b[i + $0])) }.max()!
        if abs(x - 480) <= 24 && abs(y - 100) <= 24 {
          result.ring = max(result.ring, change)
        } else {
          result.elsewhere = max(result.elsewhere, change)
        }
      }
    }
    return result
  }
  for (ms, visible) in [(100, false), (280, false), (340, true), (600, true), (960, false)] {
    let change = try difference(ms)
    problems.expect(
      (visible ? change.ring > 40 : change.ring < 24) && change.elsewhere < 24, "export at \(ms) ms: \(change)")
  }
  problems.report(
    "PASS: a new recording has its rings on, only in the layer; export with annotations differs only while a ring is visible"
  )

  // MARK: Editor
  func editor(_ poster: URL, marks: [Mark] = []) throws -> AnnotationEditor {
    let editor = AnnotationEditor()
    editor.canvas = DrawingView(image: NSImage(contentsOf: poster)!, frame: NSRect(x: 0, y: 0, width: 600, height: 400))
    editor.canvas.marks = marks
    editor.baseData = try Data(contentsOf: poster)
    editor.workingURL = poster
    editor.isVideo = true
    editor.clicks = try videoClicks(poster)
    editor.showsClicks = try shownVideoClicks(poster) != nil
    editor.recordInitialState()
    return editor
  }
  func flip(_ poster: URL, _ on: Bool, marks: [Mark] = []) throws {
    let editor = try editor(poster, marks: marks)
    editor.showsClicks = on
    problems.expect(editor.hasUnsavedChanges, "the switch counts as a change")
    try editor.saveWorkingImage()
  }
  let mark = Mark(
    tool: .rectangle, points: [NSPoint(x: 10, y: 10), NSPoint(x: 90, y: 60)], color: .red, width: 3, text: "",
    bold: false,
    italic: false, underline: false, fontSize: 12)
  func still(_ poster: URL) -> [Data?] {
    let sides = videoSidecars(poster)
    return [
      data(poster), data(sides[0]), data(sides[1].appendingPathComponent("1.png")), data(sides[3]), data(sides[5]),
    ]
  }
  let untouched = still(item)
  let on = data(sides[4])
  let signature = draftSignature(Draft(images: ["item.png"], comment: ""), root: shots)
  try flip(item, false)
  problems.expect(try !exists(sides[4]) && playedLayer(item) == nil && videoClicks(item) == clicks, "switched off")
  problems.expect(still(item) == untouched && !exists(annotationSidecar(item)), "the switch changes only the layer")
  problems.expect(
    draftSignature(Draft(images: ["item.png"], comment: ""), root: shots) != signature,
    "the switch counts as unsaved work")
  try flip(item, true)
  problems.expect(data(sides[4]) == on && still(item) == untouched, "switched on again it is the same file")
  // With annotations: both live in one JSON, and removing the annotations leaves the clicks.
  let drawing = try editor(item)
  drawing.canvas.marks = [mark]
  try drawing.saveWorkingImage()
  var file = layerFiles(item)?.annotations
  problems.expect(file?.annotations.count == 1 && file?.clicks == clicks && exists(sides[3]), "annotation with clicks")
  let annotated = still(item)
  try flip(item, false, marks: [mark])
  file = layerFiles(item)?.annotations
  problems.expect(
    file?.annotations.count == 1 && file?.clicks == nil && still(item) == annotated, "off with annotations")
  // The annotations are removed while the rings are off: they stay off, and can still be switched on.
  let clearing = try editor(item, marks: [mark])
  clearing.canvas.marks = []
  try clearing.saveWorkingImage()
  problems.expect(!exists(sides[3]) && !exists(sides[4]), "everything off")
  try flip(item, true)
  problems.expect(data(sides[4]) == on, "back on")
  let again = try editor(item)
  again.canvas.marks = [mark]
  try again.saveWorkingImage()
  let last = try editor(item, marks: [mark])
  last.canvas.marks = []
  try last.saveWorkingImage()
  problems.expect(data(sides[4]) == on && !exists(sides[3]), "removing all annotations keeps the clicks")
  // The annotations cannot be saved: the switch goes back too.
  let broken = try store("broken.png", clicks)
  try fm.removeItem(at: videoSidecars(broken)[1].appendingPathComponent("1.png"))
  let failing = try editor(broken)
  failing.canvas.marks = [mark]
  failing.showsClicks = false
  var failed = false
  do { try failing.saveWorkingImage() } catch { failed = true }
  problems.expect(failed && data(videoSidecars(broken)[4]) == on, "a failed save switched the rings off")
  // A downloaded video: its clicks are only in the layer.
  let downloaded = try store("downloaded.png", clicks)
  try fm.removeItem(at: videoClicksFile(downloaded))
  try flip(downloaded, false)
  problems.expect(
    try !exists(videoSidecars(downloaded)[4]) && videoClicks(downloaded) == clicks, "downloaded clicks are lost")
  try flip(downloaded, true)
  problems.expect(data(videoSidecars(downloaded)[4]) == on, "downloaded clicks back on")
  // The second of the two layers cannot be written: the first one goes back.
  let half = try store("half.png", clicks)
  let marking = try editor(half)
  marking.canvas.marks = [mark]
  try marking.saveWorkingImage()
  try flip(half, false, marks: [mark])
  let layers = [
    videoOriginals(half).appendingPathComponent(videoLayerExtensions[1]), videoLayer(half).annotations,
  ]
  let halves = layers.map(data)
  try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: shots.path)
  var refused = false
  do { try switchVideoClicks(clicks, poster: half) } catch { refused = true }
  try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shots.path)
  problems.expect(refused && layers.map(data) == halves, "a failed switch left half of its change")
  // A layer that cannot be read is an error and stays; the source that cannot be read or written changes no layer.
  let damaged = try store("damaged.png", clicks)
  try Data("{".utf8).write(to: videoClicksFile(damaged))
  problems.expect(try videoClicks(damaged) == clicks, "clicks of the layer without the source")
  try flip(damaged, false)
  problems.expect(try videoClicks(damaged) == clicks, "switching off keeps the clicks of the layer")
  try Data("{".utf8).write(to: videoClicksFile(damaged))
  problems.expect(try videoClicks(damaged) == nil, "unreadable clicks are offered")
  try Data("{".utf8).write(to: videoLayer(damaged).annotations)
  for read in [videoClicks, shownVideoClicks] {
    var failed = false
    do { _ = try read(damaged) } catch { failed = true }
    problems.expect(failed, "an unreadable layer counts as rings off")
  }
  try fm.createDirectory(
    at: videoClicksFile(shots.appendingPathComponent("full.png")), withIntermediateDirectories: true)
  problems.expect(try shownVideoClicks(store("full.png", clicks)) == clicks, "rings need the source file")
  // Clicks of another version of the video have other pixels.
  try fm.removeItem(at: videoSidecars(downloaded)[4])
  try writeVideoClicks(clicks, .init(width: 1280, height: 800, durationMs: small.durationMs), poster: downloaded)
  problems.expect(try videoClicks(downloaded) == nil, "clicks of another video are offered")
  problems.report(
    "PASS: the rings are switched per video without touching the video, poster, key frames or annotations, and never lost"
  )

  // MARK: Session files
  var bare = ContextPolicy()
  bare.enabled = false
  for (n, policy) in [ContextPolicy(), bare].enumerated() {
    let poster = try store("s\(n).png", clicks)
    var topic = Topic(
      id: "s\(n)", name: "S", detail: "", folder: root.appendingPathComponent("s\(n)").path, combined: false,
      combinedFile: "N.md")
    topic.contextPolicy = policy
    let folder = URL(fileURLWithPath: topic.folder)
    try finishSession(
      Draft(images: [poster.lastPathComponent], comment: "", title: "T", topic: topic), root: shots, folders: [topic])
    func text() throws -> String {
      let name = try fm.contentsOfDirectory(atPath: folder.path).first { $0.hasSuffix(".md") }!
      return try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
    }
    func files() throws -> [URL] {
      assetVideoFiles(folder.appendingPathComponent("assets"), try previousSessions(for: topic)[0].images[0])
    }
    func reopen() throws -> (Draft, URL) {
      let work = root.appendingPathComponent("work-" + UUID().uuidString)
      try fm.createDirectory(at: work, withIntermediateDirectories: true)
      return (try workingDraft(from: previousSessions(for: topic)[0], topic: topic, root: work), work)
    }
    problems.expect(
      try data(files()[4]) == on && exists(files()[5]) && text().contains(".video-annotations.json>)"),
      "\(n): saved without opening the editor")
    var (draft, work) = try reopen()
    problems.expect(try shownVideoClicks(work.appendingPathComponent(draft.images[0])) == clicks, "\(n): reopened")
    try flip(work.appendingPathComponent(draft.images[0]), false)
    try finishSession(draft, root: work, folders: [topic])
    problems.expect(
      try !exists(files()[4]) && exists(files()[5]) && data(files()[0]) == mp4
        && !text().contains(".video-annotations.json>)"), "\(n): saved switched off: \(try text())")
    (draft, work) = try reopen()
    problems.expect(
      try videoClicks(work.appendingPathComponent(draft.images[0])) == clicks, "\(n): the switch is still there")
    try flip(work.appendingPathComponent(draft.images[0]), true)
    try finishSession(draft, root: work, folders: [topic])
    problems.expect(
      try data(files()[4]) == on && text().contains(".video-annotations.json>)"), "\(n): saved switched on again")
  }
  // After a crash.
  let (left, unsaved) = (root.appendingPathComponent("left"), root.appendingPathComponent("unsaved"))
  let holding = left.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: holding, withIntermediateDirectories: true)
  try fm.createDirectory(at: unsaved, withIntermediateDirectories: true)
  let crashed = try store(UUID().uuidString + ".png", clicks)
  for file in [crashed] + videoSidecars(crashed) where exists(file) {
    try fm.moveItem(at: file, to: holding.appendingPathComponent(file.lastPathComponent))
  }
  let app = AppDelegate()
  _ = app.recoverRecordings(from: left, into: unsaved) { _ in }
  let recovered = app.unsavedQuickSessions(in: unsaved).first
  problems.expect(
    try recovered.map { note in
      let poster = note.root.appendingPathComponent(note.draft.images[0])
      return try shownVideoClicks(poster) == clicks && exists(videoClicksFile(poster))
    } == true, "a recovered recording lost its clicks")
  problems.report(
    "PASS: a layer with only clicks is saved, reopened, switched off and on in a session, with and without context, and recovered after a crash"
  )

  // MARK: Cloud
  let standard = try Data(contentsOf: recorded.cloud!)
  var capable = VideoCloud.limits
  capable["clicks"] = true
  func layerFile(_ poster: URL, annotated: Bool) throws {
    let video = VideoAnnotations.Video(width: 640, height: 400, durationMs: 1000)
    try VideoLayerFiles(
      annotations: VideoAnnotations(
        video: video,
        annotations: annotated
          ? [.init(number: 1, kind: .rectangle, comment: "Here", rect: [0, 0, 9, 9], visible: [[0, 1000]])] : [],
        clicks: clicks)
    ).write(to: videoLayer(poster))
    try writeVideoClicks(clicks, video, poster: poster)
  }
  func inCloud(_ name: String, _ limits: [String: Any]?, _ body: (VideoCloud) async throws -> Void) async throws {
    let web = try await VideoCloud(root: root.appendingPathComponent(name))
    web.limits = limits
    ReviewStub.replyHeaders = { _ in nil }
    defer { web.restore() }
    do { try await body(web) } catch { problems.expect(false, "\(name): \(error)") }
  }
  func reopen(_ web: VideoCloud, _ name: String) throws -> (Draft, URL) {
    let work = web.root.appendingPathComponent(name)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    let topic = web.topic!
    return (try workingDraft(from: previousSessions(for: topic)[0], topic: topic, root: work), work)
  }
  func edit(_ web: VideoCloud, _ id: String, _ name: String, on: Bool) async throws {
    let (draft, work) = try reopen(web, name)
    try flip(work.appendingPathComponent(draft.images[0]), on)
    let uuid = UUID(uuidString: id)!
    let record = SessionIndex.shared.cloud(uuid, base: try Topics.checkedDestination(web.target.path))!
    web.requests = []
    try web.library.enqueueEdit(
      draft, root: work, sessionID: uuid, base: record.shas!, original: CloudLibrary.editFields(draft), revision: "1")
    web.library.sendPendingVideos()
    await web.finishVideos()
    for _ in 1...2 { await web.store.refresh(web.c) }
  }
  func sentClicks(_ web: VideoCloud, _ id: String) -> [Click]? {
    web.attachments[id + "/1/annotations"].flatMap { try? VideoAnnotations(data: $0.0) }?.clicks
  }
  try await inCloud("clicks", capable) { web in
    try web.item("a.png", mp4, cloud: standard)
    try layerFile(web.shots.appendingPathComponent("a.png"), annotated: false)
    let id = try await web.save(["a.png"], "Clicks")
    for _ in 1...2 { await web.store.refresh(web.c) }
    problems.expect(
      web.sent(id) == ["1/annotations", "1/frame-1", "1/video"] && sentClicks(web, id) == clicks,
      "clicks alone are uploaded, the source is not: \(web.sent(id)) \(web.library.lastError ?? "")")
    let assets = web.target.appendingPathComponent("assets")
    let topic = web.topic!
    func files() throws -> [URL] { assetVideoFiles(assets, try previousSessions(for: topic)[0].images[0]) }
    problems.expect(
      try data(files()[0]) == mp4 && files()[4...].allSatisfy(exists),
      "the folder has the clicks: \(web.library.lastError ?? "")")
    try await edit(web, id, "off", on: false)
    problems.expect(
      web.sent(id) == ["1/frame-1", "1/video"] && web.requests == ["DELETE 1/annotations"],
      "switched off in the cloud: \(web.sent(id)) \(web.requests) \(web.library.lastError ?? "")")
    problems.expect(try !exists(files()[4]) && exists(files()[5]), "and in the folder")
    try await edit(web, id, "on", on: true)
    problems.expect(
      sentClicks(web, id) == clicks && web.requests == ["PUT 1/annotations"] && web.library.videoJobs().isEmpty,
      "switched on again: \(web.requests) \(web.library.lastError ?? "")")
    // Another Mac: the video and its clicks come from the cloud, without the source.
    SessionIndex.shared = SessionIndex(file: web.root.appendingPathComponent("other-index.json"))
    for file in try fm.contentsOfDirectory(at: web.target, includingPropertiesForKeys: nil) {
      try fm.removeItem(at: file)
    }
    for _ in 1...2 { await web.store.refresh(web.c) }
    problems.expect(
      try data(files()[0]) == standard && exists(files()[4]) && !exists(files()[5]),
      "downloaded: \(web.store.lastError ?? "")")
    try await edit(web, id, "other-off", on: false)
    problems.expect(
      web.requests == ["DELETE 1/annotations"] && sentClicks(web, id) == nil, "another Mac: \(web.requests)")
    try await edit(web, id, "other-on", on: true)
    problems.expect(web.requests == ["PUT 1/annotations"] && sentClicks(web, id) == clicks, "and back: \(web.requests)")
  }
  // A web that does not know clicks refuses a file with them.
  try await inCloud("unknown", VideoCloud.limits) { web in
    for (name, annotated) in [("a.png", false), ("b.png", true)] {
      try web.item(name, mp4, cloud: standard)
      try layerFile(web.shots.appendingPathComponent(name), annotated: annotated)
    }
    let id = try await web.save(["a.png", "b.png"], "Unknown")
    problems.expect(
      web.sent(id) == ["1/frame-1", "1/video", "2/annotations", "2/frame-1", "2/video"]
        && web.attachments[id + "/2/annotations"].flatMap { try? VideoAnnotations(data: $0.0) }?.annotations.count == 1,
      "annotations go without clicks: \(web.sent(id)) \(web.library.lastError ?? "")")
    let sent = web.requests.count
    web.limits = capable
    await web.tick(after: 4000)
    problems.expect(web.requests.count == sent, "earlier clicks are sent on their own: \(web.requests.dropFirst(sent))")
  }
  // A web without the layer gets annotations burned into the video, but never the rings.
  try await inCloud("old", nil) { web in
    try web.item("a.png", mp4, cloud: standard)
    try layerFile(web.shots.appendingPathComponent("a.png"), annotated: false)
    let id = try await web.save(["a.png"], "Old")
    await web.finishVideos()
    problems.expect(
      web.attachments[id + "/1/video"]?.0 == standard && web.sent(id) == ["1/frame-1", "1/video"],
      "an old web gets the clean video: \(web.sent(id)) \(web.library.lastError ?? "")")
    // The switch cannot go there; the text saved with it does.
    for _ in 1...2 { await web.store.refresh(web.c) }
    var (draft, work) = try reopen(web, "old-text")
    let original = CloudLibrary.editFields(draft)
    try flip(work.appendingPathComponent(draft.images[0]), false)
    draft.comment = "New text"
    let uuid = UUID(uuidString: id)!
    let record = SessionIndex.shared.cloud(uuid, base: try Topics.checkedDestination(web.target.path))!
    web.requests = []
    var error: Error?
    do {
      try web.library.enqueueEdit(
        draft, root: work, sessionID: uuid, base: record.shas!, original: original, revision: "1")
    } catch let caught { error = caught }
    problems.expect(
      error == nil && web.library.queuedEdit(uuid)?.comment == "New text" && web.library.videoJobs().isEmpty
        && web.requests.isEmpty, "a text saved with the switch is refused: \(String(describing: error))")
  }
  // Steps switched off after queueing.
  try await inCloud("steps", capable) { web in
    let policies = CloudContextPolicies.defaults
    CloudContextPolicies.defaults = UserDefaults(suiteName: "sn-test-" + UUID().uuidString)!
    defer { CloudContextPolicies.defaults = policies }
    CloudContextPolicies.set(ContextPolicy(), for: web.topic.cloudFolderID!)
    let poster = web.shots.appendingPathComponent("a.png")
    try web.item("a.png", mp4, cloud: standard)
    try CaptureContextFiles.combining(
      nil, mac: ["app": ["name": "Mail"], "steps": macSteps([RecordedStep(t: 0, app: "Mail")], names: true)!],
      text: false)!
      .write(besides: poster)
    let id = try web.library.enqueue(
      Draft(images: ["a.png"], comment: "", title: "Steps", topic: web.topic), root: web.shots, folders: [web.topic]
    )
    .uuidString.lowercased()
    var policy = ContextPolicy()
    policy.includeSteps = false
    CloudContextPolicies.set(policy, for: web.topic.cloudFolderID!)
    await web.library.sync()
    await web.finishVideos()
    let mac = web.attachments[id + "/1/context"].map { json($0.0)["mac"] as? [String: Any] ?? [:] }
    problems.expect(mac.map { Set($0.keys) } == ["app"], "steps sent after they were switched off: \(mac ?? [:])")
  }
  // A name to hide added after queueing: the page stays here, the Mac part of the recording goes; of an image nothing.
  try await inCloud("names", capable) { web in
    let policies = CloudContextPolicies.defaults, global = GlobalContext.policy
    CloudContextPolicies.defaults = UserDefaults(suiteName: "sn-test-" + UUID().uuidString)!
    defer {
      CloudContextPolicies.defaults = policies
      setGlobalContext(global)
    }
    CloudContextPolicies.set(ContextPolicy(), for: web.topic.cloudFolderID!)
    try web.item("a.png", mp4, cloud: standard)
    try cloudFixturePNG(0.7).write(to: web.shots.appendingPathComponent("b.png"))
    let bundle = CaptureContextFiles(
      bundle: Data(
        #"{"format":"screenshot-note-context","version":1,"page":{"url":"https://a.test/"},"har":{"log":{}}}"#.utf8))!
    for name in ["a.png", "b.png"] {
      try CaptureContextFiles.combining(bundle, mac: ["app": ["name": "Mail"]], text: false)!
        .write(besides: web.shots.appendingPathComponent(name))
    }
    let id = try web.library.enqueue(
      Draft(images: ["a.png", "b.png"], comment: "", title: "Names", topic: web.topic), root: web.shots,
      folders: [web.topic]
    )
    .uuidString.lowercased()
    var strict = global
    strict.redactHeaders = ["X-Added-Later"]
    setGlobalContext(strict)
    await web.library.sync()
    await web.finishVideos()
    let context = web.attachments[id + "/1/context"].map { json($0.0) }
    problems.expect(
      context?["page"] == nil && (context?["mac"] as? [String: Any])?["app"] != nil,
      "a recording with a name added after queueing: \(context ?? [:])")
    problems.expect(
      !web.sent(id).contains { $0.hasSuffix("/har") || $0 == "2/context" },
      "sent without the redaction: \(web.sent(id))")
  }
  problems.report(
    "PASS: clicks reach only a web that announces them, the switch never sends the video again, and steps switched off after queueing stay here"
  )
}
