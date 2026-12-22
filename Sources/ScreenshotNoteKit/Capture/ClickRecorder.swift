import AppKit
import BridgeWire

// Mouse clicks and app switches during a recording (ADR 0010, step 2). None of it needs a permission; the clicked element
// of a native app is read only when Accessibility is already granted.

/// What was clicked: `role` is a lower-case word like in ARIA, or an HTML tag.
struct ClickTarget: Equatable {
  var role: String?
  var name: String?
}
/// One item of `mac.steps`; without `click` another app became active.
struct RecordedStep: Equatable {
  var t: Int
  var app: String?
  var click: VideoAnnotations.Click?
  var target: ClickTarget?
  /// The target comes from the element track of the browser.
  var inTrack = false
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
  private let area: () -> CGRect?
  private let recordsSteps: Bool
  private let trackedApp: pid_t?
  private let appAt: (NSPoint) -> App?
  private let lookup: (pid_t, CGPoint) -> ClickTarget?
  private let targets = Targets()
  private let queue = DispatchQueue(label: AppEnvironment.current.identifier("click-targets"), qos: .userInitiated)
  private var events: [Event] = []
  private var monitor: Any?
  private var observer: NSObjectProtocol?

  /// `area`: the recorded area at the moment of a click, in global points with the origin top left.
  /// `steps`: whether the folder wants `mac.steps`; without it no app or element is looked at.
  /// `trackedApp`: the browser with an element track, which knows its elements better.
  init(
    area: @escaping () -> CGRect?, steps: Bool, trackedApp: pid_t? = nil,
    appAt: @escaping (NSPoint) -> App? = ClickRecorder.app(at:),
    lookup: @escaping (pid_t, CGPoint) -> ClickTarget? = accessibilityTarget(pid:at:)
  ) {
    self.area = area
    recordsSteps = steps
    self.trackedApp = trackedApp
    self.appAt = appAt
    self.lookup = lookup
  }
  deinit { stop() }

  func start() {
    monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] in
      self?.handle($0)
    }
    guard recordsSteps else { return }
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
    guard recordsSteps, app.pid != ProcessInfo.processInfo.processIdentifier else { return }
    events.append(Event(at: time, app: app))
  }
  /// An event of the global monitor: without a window its location is on the screen, origin bottom left.
  func handle(_ event: NSEvent, primaryHeight: CGFloat = NSScreen.screens.first?.frame.height ?? 0) {
    let place = event.locationInWindow
    let point = CGPoint(x: place.x, y: primaryHeight - place.y)
    guard let area = area(), area.width > 0, area.height > 0, area.contains(point) else { return }
    let app = recordsSteps ? appAt(place) : nil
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
      if recordsSteps {
        steps.append(
          RecordedStep(
            t: t, app: name, click: click, target: targets[index],
            inTrack: trackedApp != nil && event.app?.pid == trackedApp))
      }
    }
    return (Array(clicks.prefix(VideoAnnotations.clicks)), (before.map { [$0] } ?? []) + steps)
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
    var item: [String: Any] = ["t": step.t, "kind": step.click == nil ? "app" : "click"]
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

extension VideoElementSidecar {
  /// The smallest element under the click at its time.
  func target(of click: VideoAnnotations.Click) -> ClickTarget? {
    // The middle of the pixel, in coordinates with the origin bottom left.
    let point = NSPoint(x: CGFloat(click.x) + 0.5, y: CGFloat(height - click.y) - 0.5)
    guard
      let key = smallestElement(
        at: point, in: targets(at: Double(click.t), imageSize: NSSize(width: width, height: height)))?.key,
      let element = elements[key]
    else { return nil }
    let role = element.role.flatMap { $0.isEmpty ? nil : $0.lowercased() }
    let editable = ["input", "textarea"].contains(element.tag) || ["textbox", "searchbox"].contains(role)
    // The track does not say which input is a password, so an input without a role has no name.
    var name = element.tag == "input" && role == nil ? nil : element.name
    if name?.isEmpty != false, !editable { name = element.text }
    let word = role ?? ["a": "link", "textarea": "textbox"][element.tag] ?? element.tag
    return ClickTarget(
      role: clippedText(word, 40), name: name.flatMap { $0.isEmpty ? nil : clippedText($0, 200) })
  }
}
extension [RecordedStep] {
  /// Clicks in the browser with their elements from its track.
  func resolved(_ track: Data?) -> [RecordedStep] {
    guard contains(where: { $0.inTrack && $0.click != nil }),
      let sidecar = track.flatMap({ try? VideoElementSidecar(data: $0) })
    else { return self }
    return map { step in
      var step = step
      if step.inTrack { step.target = step.click.flatMap(sidecar.target) }
      return step
    }
  }
}

/// ARIA-like words for Accessibility roles and subroles.
private let accessibilityRoles = [
  "AXButton": "button", "AXMenuButton": "button", "AXDisclosureTriangle": "button", "AXDockItem": "button",
  "AXLink": "link", "AXCheckBox": "checkbox", "AXSwitch": "switch", "AXRadioButton": "radio", "AXTabButton": "tab",
  "AXPopUpButton": "combobox", "AXComboBox": "combobox", "AXMenuItem": "menuitem", "AXMenuBarItem": "menuitem",
  "AXTextField": "textbox", "AXTextArea": "textbox", "AXSearchField": "searchbox", "AXSlider": "slider",
  "AXIncrementor": "spinbutton", "AXStaticText": "text", "AXImage": "img", "AXCell": "cell", "AXRow": "row",
  "AXWebArea": "document",
]
/// The clicked element, or the control around it. `read` returns an attribute and throws when its app does not say, so an
/// unknown element never counts as an ordinary one. The value (AXValue) is never read, a password field has no name.
func accessibilityTarget<Node>(
  _ hit: Node, read: (Node, String) throws -> Any?, parent: (Node) -> Node?
) -> ClickTarget? {
  var node: Node? = hit
  var first: ClickTarget?
  for _ in 0..<6 {
    guard let current = node, let role = try? read(current, kAXRoleAttribute) as? String else { break }
    guard let subrole = try? read(current, kAXSubroleAttribute) as? String? else { break }
    if subrole == kAXSecureTextFieldSubrole as String { return ClickTarget(role: "textbox") }
    let known = subrole.flatMap { accessibilityRoles[$0] } ?? accessibilityRoles[role]
    let name = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap {
      (try? read(current, $0) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }.first { !$0.isEmpty }
    let target = ClickTarget(
      role: known ?? clippedText(String(role.dropFirst(role.hasPrefix("AX") ? 2 : 0)).lowercased(), 40),
      name: name.map { clippedText($0, 200) })
    let inside = ["AXStaticText", "AXImage", "AXGroup", "AXUnknown"].contains(role)
    if !inside { return first == nil || !["cell", "row", "document", nil].contains(known) ? target : first }
    if first == nil { first = target }
    node = parent(current)
  }
  return first
}
/// From another process; nil without the permission, which is never asked for.
func accessibilityTarget(pid: pid_t, at point: CGPoint) -> ClickTarget? {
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
    limited(hit), read: value,
    parent: { element in
      guard let next = (try? value(element, kAXParentAttribute)) as CFTypeRef?,
        CFGetTypeID(next) == AXUIElementGetTypeID()
      else { return nil }
      return limited(next as! AXUIElement)
    })
}
