import AppKit
import BridgeWire

// Mouse clicks and app switches during a recording (ADR 0010, step 2). None of it needs a permission; the clicked element
// of a native app is read only when Accessibility is already granted.

/// What was clicked: `role` is a lower-case word like in ARIA, or an HTML tag.
struct ClickTarget: Equatable {
  var role: String?
  var name: String?
}
/// One item of `mac.steps`; without `click` and `page` another app became active.
struct RecordedStep: Equatable {
  var t: Int
  var app: String?
  var click: VideoAnnotations.Click?
  var target: ClickTarget?
  /// The target comes from the element track of the browser.
  var inTrack = false
  /// The browser showed this page of the context (`pages[].id`, ADR 0013).
  var page: String?
}

/// Follows the clicks from the start of the stream until `stop`. Called on the main thread, only the lookups run elsewhere.
final class ClickRecorder {
  typealias App = (pid: pid_t, name: String?)
  static let maxSteps = 500
  /// A lookup that starts later than this after the click could find what the click opened.
  static let lookupDelay = 0.3
  private struct Event {
    /// Host clock, like the times of the frames.
    var at: Double
    var app: App?
    /// Place in the recorded area, 0..<1 from the top left, and the button.
    var click: (x: Double, y: Double, button: VideoAnnotations.Click.Button)?
  }
  private final class Targets: @unchecked Sendable {
    private let lock = NSLock()
    private var found: [Int: ClickTarget] = [:]
    subscript(index: Int) -> ClickTarget? {
      get { lock.withLock { found[index] } }
      set { lock.withLock { found[index] = newValue } }
    }
  }
  private let area: CGRect
  private let trackedApp: pid_t?
  private let steps: Bool
  private let appAt: (NSPoint) -> App?
  private let lookup: (pid_t, CGPoint) -> ClickTarget?
  private let targets = Targets()
  private let queue = DispatchQueue(label: AppEnvironment.current.identifier("click-targets"), qos: .userInitiated)
  private var events: [Event] = []
  private var monitor: Any?
  private var observer: NSObjectProtocol?

  /// `area`: the recorded area in global points with the origin top left.
  /// `trackedApp`: the browser with an element track, which knows its elements better.
  /// `steps` off: only the places of clicks for the rings, no apps and no elements. `names` off: elements without a name.
  init(
    area: CGRect, trackedApp: pid_t? = nil, steps: Bool = true, names: Bool = true,
    appAt: @escaping (NSPoint) -> App? = ClickRecorder.app(at:),
    lookup: ((pid_t, CGPoint) -> ClickTarget?)? = nil
  ) {
    self.area = area
    self.trackedApp = trackedApp
    self.steps = steps
    self.appAt = appAt
    self.lookup = lookup ?? { accessibilityTarget(pid: $0, at: $1, names: names) }
  }
  deinit { stop() }

  func start() {
    monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] in
      self?.handle($0)
    }
    guard steps else { return }
    activated(NSWorkspace.shared.frontmostApplication, at: hostSeconds())
    observer = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] in
      self?.activated($0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, at: hostSeconds())
    }
  }
  func stop() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    observer = nil
  }
  private func activated(_ app: NSRunningApplication?, at time: Double) {
    if let app { activated((app.processIdentifier, app.localizedName), at: time) }
  }
  func activated(_ app: App, at time: Double) {
    guard app.pid != ProcessInfo.processInfo.processIdentifier else { return }
    events.append(Event(at: time, app: app))
  }
  /// An event of the global monitor: without a window its location is on the screen, origin bottom left.
  func handle(_ event: NSEvent, primaryHeight: CGFloat = NSScreen.screens.first?.frame.height ?? 0) {
    let place = event.locationInWindow
    let point = CGPoint(x: place.x, y: primaryHeight - place.y)
    guard area.contains(point) else { return }
    let app = steps ? appAt(place) : nil
    let index = events.count
    events.append(
      Event(
        at: event.timestamp, app: app,
        click: (
          (point.x - area.minX) / area.width, (point.y - area.minY) / area.height,
          event.type == .rightMouseDown ? .right : .left
        )))
    guard let app, app.pid != trackedApp else { return }
    let (time, targets, lookup) = (event.timestamp, targets, lookup)
    queue.async {
      if hostSeconds() - time < Self.lookupDelay { targets[index] = lookup(app.pid, point) }
    }
  }

  /// Everything in the time and pixels of the video. A lookup that has not finished is not waited for.
  func results(for recording: RecordingResult) -> (clicks: [VideoAnnotations.Click], steps: [RecordedStep]) {
    guard let first = recording.firstFrame else { return ([], []) }
    var clicks: [VideoAnnotations.Click] = []
    var steps: [RecordedStep] = []
    var active: pid_t?
    // The app that was active when the video started.
    var before: RecordedStep?
    let ordered = events.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }
    for (index, event) in ordered {
      let ms = (event.at - first) * 1000
      let t = Int(ms.rounded())
      guard t <= recording.durationMs else { break }
      let name = event.app?.name.map { clippedText($0, MacContext.maxChars) }
      guard let place = event.click else {
        guard event.app?.pid != active, let name else { continue }
        active = event.app?.pid
        if ms <= 0 { before = RecordedStep(t: 0, app: name) } else { steps.append(RecordedStep(t: t, app: name)) }
        continue
      }
      guard ms >= 0 else { continue }
      let click = VideoAnnotations.Click(
        t: t, x: min(Int(place.x * Double(recording.width)), recording.width - 1),
        y: min(Int(place.y * Double(recording.height)), recording.height - 1), button: place.button)
      clicks.append(click)
      steps.append(
        RecordedStep(
          t: t, app: name, click: click, target: targets[index],
          inTrack: trackedApp != nil && event.app?.pid == trackedApp))
    }
    if clicks.count > VideoAnnotations.clicks {
      NSLog("Recorded clicks over the limit left out: \(clicks.count - VideoAnnotations.clicks)")
    }
    return (Array(clicks.prefix(VideoAnnotations.clicks)), self.steps ? (before.map { [$0] } ?? []) + steps : [])
  }

  /// App of the window under the click, the frontmost one when the window is gone already.
  static func app(at point: NSPoint) -> App? {
    let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
    let window =
      number > 0
      ? (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(number)) as? [[String: Any]])?.first : nil
    let app =
      window.flatMap { windowNumber($0, kCGWindowOwnerPID) }.flatMap {
        NSRunningApplication(processIdentifier: pid_t($0))
      } ?? NSWorkspace.shared.frontmostApplication
    guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
    return (app.processIdentifier, app.localizedName)
  }
}

/// `mac.steps`; nil without any. `names`: whether texts of elements may be there.
func macSteps(_ steps: [RecordedStep], names: Bool) -> [String: Any]? {
  if steps.isEmpty { return nil }
  let items = steps.prefix(ClickRecorder.maxSteps).map { step -> [String: Any] in
    var item: [String: Any] = ["t": step.t, "kind": step.page != nil ? "page" : step.click == nil ? "app" : "click"]
    item["pageref"] = step.page
    item["app"] = step.app
    item["button"] = step.click?.button.rawValue
    var target: [String: Any] = [:]
    target["role"] = step.target?.role
    if names { target["name"] = step.target?.name }
    if !target.isEmpty { item["target"] = target }
    return item
  }
  var result: [String: Any] = ["items": items]
  if steps.count > items.count { result["truncated"] = true }
  return result
}
/// Steps without the ones to pages, whose names are only in the browser part; nil when nothing is left.
func stepsWithoutPages(_ steps: Any?) -> Any? {
  guard var result = steps as? [String: Any], let items = result["items"] as? [[String: Any]] else { return nil }
  let left = items.filter { $0["kind"] as? String != "page" }
  result["items"] = left
  return left.isEmpty ? nil : result
}
/// Steps without the names of clicked elements.
func stepsWithoutNames(_ steps: Any?) -> Any? {
  guard var result = steps as? [String: Any], let items = result["items"] as? [[String: Any]] else { return nil }
  result["items"] = items.map { item in
    var item = item
    if var target = item["target"] as? [String: Any] {
      target["name"] = nil
      item["target"] = target.isEmpty ? nil : target
    }
    return item
  }
  return result
}

/// Controls the user operates: the smallest one under a click is its target. Only these have a name; anything else can be
/// content of the page or text the user typed.
private let namedControls: Set = [
  "button", "link", "checkbox", "radio", "switch", "tab", "menuitem", "menuitemcheckbox", "menuitemradio", "option",
  "summary", "label",
]
/// Text the user writes: nothing in it has a name.
private let editors: Set = ["textbox", "searchbox", "combobox"]
private let controls = namedControls.union(editors).union(["input", "select", "listbox", "slider", "spinbutton"])

extension VideoElementSidecar.Element {
  fileprivate var words: [String] { (role ?? "").lowercased().split(separator: " ").map(String.init) }
  fileprivate var word: String {
    words.first ?? tag.map { ["a": "link", "textarea": "textbox"][$0] ?? $0 } ?? ""
  }
  fileprivate var isEditor: Bool { tag == "textarea" || words.contains(where: editors.contains) }
}
extension VideoElementSidecar {
  /// The control under each click at its time, otherwise the smallest element.
  func targets(of clicks: [VideoAnnotations.Click]) -> [ClickTarget?] {
    // The middle of the pixel.
    let points = clicks.map { CGPoint(x: Double($0.x) + 0.5, y: Double($0.y) + 0.5) }
    let editing = Set(elements.filter { $0.value.isEditor }.keys)
    let near = rects(at: clicks.map { Double($0.t) }) { index, key, rect in
      rect.contains(points[index]) || editing.contains(key)
    }
    return zip(points, near).map { point, near in
      let under = near.filter { $0.rect.contains(point) }
      func smallest(_ list: [(key: String, rect: CGRect)]) -> (key: String, rect: CGRect)? {
        list.min { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }
      }
      guard
        let hit = smallest(under.filter { controls.contains(elements[$0.key]!.word) }) ?? smallest(under),
        let element = elements[hit.key]
      else { return nil }
      // An input can be a password whatever its role; an editor inside gives its text to the element around it.
      let named =
        namedControls.contains(element.word) && !["input", "textarea", "select"].contains(element.tag)
        && !near.contains { editing.contains($0.key) && ($0.rect.contains(point) || hit.rect.contains($0.rect)) }
      let name = named ? [element.name, element.text].compactMap { $0 }.first { !$0.isEmpty } : nil
      return ClickTarget(role: clippedText(element.word, 40), name: name.map { clippedText($0, 200) })
    }
  }
}
extension [RecordedStep] {
  /// Clicks in the browser with their elements from its track; steps over the limit are not looked up.
  func resolved(_ track: Data?) -> [RecordedStep] {
    let clicked = prefix(ClickRecorder.maxSteps).indices.filter { self[$0].inTrack && self[$0].click != nil }
    guard !clicked.isEmpty, let sidecar = track.flatMap({ try? VideoElementSidecar(data: $0) }) else { return self }
    var steps = self
    for (index, target) in zip(clicked, sidecar.targets(of: clicked.map { self[$0].click! })) {
      steps[index].target = target
    }
    return steps
  }
}

/// ARIA-like words for Accessibility roles and subroles.
private let accessibilityRoles = [
  "AXButton": "button", "AXMenuButton": "button", "AXDisclosureTriangle": "button", "AXLink": "link",
  "AXCheckBox": "checkbox", "AXSwitch": "switch", "AXRadioButton": "radio", "AXTabButton": "tab",
  "AXPopUpButton": "listbox", "AXComboBox": "combobox", "AXMenuItem": "menuitem", "AXMenuBarItem": "menuitem",
  "AXTextField": "textbox", "AXTextArea": "textbox", "AXSearchField": "searchbox", "AXSlider": "slider",
  "AXIncrementor": "spinbutton", "AXStaticText": "text", "AXImage": "img", "AXWebArea": "document",
]
/// The control at the clicked place, otherwise the element there. `read` returns an attribute and throws when its app does
/// not say, so an unknown element never counts as an ordinary one. The value (AXValue) is never read. A name needs the
/// whole way up to the window: a link in a text the user writes has none.
func accessibilityTarget<Node>(
  _ hit: Node, names: Bool = true, read: (Node, String) throws -> Any?, parent: (Node) -> Node?
) -> ClickTarget? {
  var node: Node? = hit
  var first: ClickTarget?
  var control: ClickTarget?
  func nameless() -> ClickTarget? { (control ?? first).map { ClickTarget(role: $0.role) } }
  // A web page can be deep.
  for _ in 0..<60 {
    guard let current = node, let role = try? read(current, kAXRoleAttribute) as? String,
      let subrole = try? read(current, kAXSubroleAttribute) as? String?
    else { return nameless() }
    let word =
      subrole.flatMap { accessibilityRoles[$0] } ?? accessibilityRoles[role]
      ?? clippedText(String(role.dropFirst(role.hasPrefix("AX") ? 2 : 0)).lowercased(), 40)
    if first == nil { first = ClickTarget(role: word) }
    if control == nil, controls.contains(word) {
      // A tab has the title of its page or document, a menu can have the selected text or recent files.
      let named = names && namedControls.contains(word) && !["tab", "menuitem"].contains(word)
      let attributes = named ? [kAXTitleAttribute, kAXDescriptionAttribute] : []
      let name = attributes.compactMap {
        (try? read(current, $0) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      }.first { !$0.isEmpty }
      control = ClickTarget(role: word, name: name.map { clippedText($0, 200) })
    }
    if editors.contains(word) || subrole == kAXSecureTextFieldSubrole as String { return nameless() }
    if [kAXWindowRole, kAXSheetRole, kAXApplicationRole].contains(role) { return control ?? first }
    node = parent(current)
  }
  return nameless()
}
/// From another process; nil without the permission, which is never asked for.
func accessibilityTarget(pid: pid_t, at point: CGPoint, names: Bool = true) -> ClickTarget? {
  guard AXIsProcessTrusted() else { return nil }
  // Per element: the limit of the system-wide element belongs to the search for page content.
  func limited(_ element: AXUIElement) -> AXUIElement {
    AXUIElementSetMessagingTimeout(element, 0.1)
    return element
  }
  func value(_ element: AXUIElement, _ attribute: String) throws -> Any? {
    var result: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &result)
    if [.noValue, .attributeUnsupported].contains(error) { return nil }
    guard error == .success else { throw CocoaError(.featureUnsupported) }
    return result
  }
  var hit: AXUIElement?
  let app = limited(AXUIElementCreateApplication(pid))
  guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success, let hit else {
    return nil
  }
  return accessibilityTarget(
    limited(hit), names: names, read: value,
    parent: { element in
      guard let next = (try? value(element, kAXParentAttribute)) as CFTypeRef?,
        CFGetTypeID(next) == AXUIElementGetTypeID()
      else { return nil }
      return limited(next as! AXUIElement)
    })
}
