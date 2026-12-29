import AppKit
import BridgeWire
import CoreGraphics
import os

// Context diagnostics: only geometry and reasons, no URLs or titles (NSLog would hide the content as <private>).
let contextLog = Logger(subsystem: AppEnvironment.current.bundleID, category: "context")

// Browser context for a screenshot: window target, concurrent request, files next to the image and the Markdown summary.
let chromiumBundleIDs: Set<String> = [
  "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary", "com.microsoft.edgemac",
  "com.brave.Browser", "company.thebrowser.Browser", "org.chromium.Chromium",
]
// The extension caps the bundle at 16 MiB; it may grow a little after re-serialization.
let maxContextBytes = 32 << 20

/// Context files in the working folder: `<image>.context.json` and `<image>.har`.
func contextSidecars(_ image: URL) -> [URL] {
  [image.appendingPathExtension("context.json"), image.appendingPathExtension("har")]
}
/// Context files in assets/: `<name>.context.json` and `<name>.har` next to `<name>.png`.
func assetContextFiles(_ assets: URL, _ image: String) -> [URL] {
  let base = (image as NSString).deletingPathExtension
  return [assets.appendingPathComponent(base + ".context.json"), assets.appendingPathComponent(base + ".har")]
}

/// Frontmost browser window: process, bounds and the target for capture.request.
struct BrowserWindow {
  let pid: pid_t, target: [String: Any]
  var bounds: CGRect? {
    guard let b = target["windowBounds"] as? [String: CGFloat], let x = b["x"], let y = b["y"], let width = b["width"],
      let height = b["height"]
    else { return nil }
    return CGRect(x: x, y: y, width: width, height: height)
  }
}
/// Target for capture.request when a Chromium browser is frontmost; otherwise nil.
func browserCaptureTarget() -> [String: Any]? { browserCaptureWindow()?.target }
func browserCaptureWindow() -> BrowserWindow? {
  let own = ProcessInfo.processInfo.processIdentifier
  let windows =
    (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]])
    ?? []
  var app = NSWorkspace.shared.frontmostApplication
  // With the composer open, the app itself is frontmost; the topmost foreign window decides.
  if app?.processIdentifier == own,
    let pid = windows.lazy.filter({ windowNumber($0, kCGWindowLayer) == 0 }).compactMap({
      windowNumber($0, kCGWindowOwnerPID)
    }).first(where: { $0 != Int(own) })
  {
    app = NSRunningApplication(processIdentifier: pid_t(pid))
  }
  guard let app, let id = app.bundleIdentifier, chromiumBundleIDs.contains(id) else {
    contextLog.notice("front app \(app?.bundleIdentifier ?? "none", privacy: .public) is not a supported browser")
    return nil
  }
  let target = captureTarget(windows: windows, pid: app.processIdentifier)
  // Context diagnostics (fullscreen): only geometry, no URLs or titles.
  let screens = displayBounds().map { "\(Int($0.width))x\(Int($0.height))@\(Int($0.minX)),\(Int($0.minY))" }.joined(
    separator: " ")
  if let b = target?["windowBounds"] as? [String: CGFloat] {
    contextLog.notice(
      "browser window \(Int(b["x"] ?? 0), privacy: .public),\(Int(b["y"] ?? 0), privacy: .public) \(Int(b["width"] ?? 0), privacy: .public)x\(Int(b["height"] ?? 0), privacy: .public), displays \(screens, privacy: .public)"
    )
  } else {
    contextLog.notice("no browser window found for \(id, privacy: .public), displays \(screens, privacy: .public)")
  }
  return target.map { BrowserWindow(pid: app.processIdentifier, target: $0) }
}
func windowNumber(_ window: [String: Any], _ key: CFString) -> Int? {
  (window[key as String] as? NSNumber)?.intValue
}
/// Displays in window coordinates (origin at the top left of the main display).
func displayBounds() -> [CGRect] {
  var count: UInt32 = 0
  guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
  var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
  guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
  return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
}
func windowBounds(_ window: [String: Any]) -> CGRect? {
  (window[kCGWindowBounds as String] as? NSDictionary).flatMap {
    CGRect(dictionaryRepresentation: $0 as CFDictionary)
  }
}
/// Windows worth describing, front to back: helper windows of apps are smaller.
func largeWindows(_ windows: [[String: Any]]) -> [(window: [String: Any], rect: CGRect)] {
  windows.compactMap { window in
    windowBounds(window).flatMap { $0.width >= 100 && $0.height >= 100 ? (window, $0) : nil }
  }
}
/// The process's topmost regular window (layer 0) in points with the origin at the top left.
func captureTarget(windows: [[String: Any]], pid: pid_t, screens: [CGRect] = displayBounds()) -> [String: Any]? {
  let own = windows.filter { windowNumber($0, kCGWindowLayer) == 0 && windowNumber($0, kCGWindowOwnerPID) == Int(pid) }
  for (window, bounds) in largeWindows(own) {
    var rect = bounds
    // Full screen: Chrome splits the window into strips that cover the display (the strip below the camera notch may be missing at the top); its window (chrome.windows, window.screenY) is the largest strip with content.
    // The content strip lies below the top strip and adjoins it; so two separate windows (a front one and a maximized one behind it) are not confused.
    if let screen = screens.first(where: { $0.contains(CGPoint(x: rect.midX, y: rect.midY)) }) {
      let parts = own.compactMap(windowBounds).filter { screen.insetBy(dx: -1, dy: -1).contains($0) }
      let union = parts.reduce(CGRect.null) { $0.union($1) }
      if rect.width >= screen.width - 1, parts.count > 1, union.minY - screen.minY <= 64, union.minY >= screen.minY - 1,
        abs(union.maxY - screen.maxY) <= 1, abs(union.width - screen.width) <= 1,
        let content = parts.max(by: { $0.width * $0.height < $1.width * $1.height }),
        content.minY > rect.minY + 1, content.minY <= rect.maxY, abs(content.maxY - screen.maxY) <= 1
      {
        rect = content
      }
    }
    var target: [String: Any] = [
      "windowBounds": ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]
    ]
    if let title = window[kCGWindowName as String] as? String, !title.isEmpty { target["windowTitle"] = title }
    return target
  }
  return nil
}

/// Window match tolerance in points, same as in the extension (the extension's docs/fixtures/contract.json).
let bridgeWindowTolerance: CGFloat = 8
/// The bundle comes from the window with the given bounds (tolerance `bridgeWindowTolerance`, the page zoom rescales the geometry).
/// A context bundle has the geometry in `page`, an element track (ADR 0007) in its first frame.
func bundleMatches(_ data: Data, bounds: [String: CGFloat]?) -> Bool {
  guard bounds != nil else { return true }
  return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]).map { bundleMatches($0, bounds: bounds) }
    ?? false
}
func bundleMatches(_ object: [String: Any], bounds: [String: CGFloat]?) -> Bool {
  guard let bounds else { return true }
  guard let x = bounds["x"], let y = bounds["y"], let width = bounds["width"], let height = bounds["height"], width > 0,
    let geometry = ((object["page"] as? [String: Any]) ?? (object["frames"] as? [[String: Any]])?.first)?["geometry"]
      as? [String: Any]
  else { return false }
  func value(_ key: String) -> CGFloat? { (geometry[key] as? NSNumber).map { CGFloat($0.doubleValue) } }
  guard let left = value("screenX"), let top = value("screenY"), let outerWidth = value("outerWidth"),
    let outerHeight = value("outerHeight"), outerWidth > 0
  else { return false }
  let scale = width / outerWidth
  guard (0.2...5).contains(scale) else { return false }
  let ok =
    abs(left * scale - x) <= bridgeWindowTolerance && abs(top * scale - y) <= bridgeWindowTolerance
    && abs(outerHeight * scale - height) <= bridgeWindowTolerance
  if !ok {
    contextLog.notice(
      "bundle geometry \(Int(left), privacy: .public),\(Int(top), privacy: .public) \(Int(outerWidth), privacy: .public)x\(Int(outerHeight), privacy: .public) does not match window \(Int(x), privacy: .public),\(Int(y), privacy: .public) \(Int(width), privacy: .public)x\(Int(height), privacy: .public)"
    )
  }
  return ok
}
/// Steps to the pages of a video bundle: the start of each time a page was visible except the first one.
/// nil when `recording` or `pages` do not follow the contract (ADR 0013).
func recordedPageSteps(_ bundle: [String: Any]) -> [RecordedStep]? {
  func whole(_ value: Any?) -> Int? { (value as? NSNumber).flatMap { Int(exactly: $0.doubleValue) } }
  guard let recording = bundle["recording"] as? [String: Any], whole(recording["startedAt"]) != nil,
    let duration = whole(recording["durationMs"]), let pages = bundle["pages"] as? [[String: Any]],
    (1...maxRecordedPages).contains(pages.count)
  else { return nil }
  var spans: [(from: Int, to: Int, page: String)] = []
  for (index, page) in pages.enumerated() {
    guard let id = page["id"] as? String, id == "page_\(index + 1)", page["url"] is String, page["title"] is String,
      page["summary"] is [String: Any], let visible = page["visible"] as? [[Any]], !visible.isEmpty
    else { return nil }
    for span in visible {
      guard span.count == 2, let from = whole(span[0]), let to = whole(span[1]), 0 <= from, from < to, to <= duration
      else { return nil }
      spans.append((from, to, id))
    }
  }
  spans.sort { $0.from < $1.from }
  guard zip(spans, spans.dropFirst()).allSatisfy({ $0.to <= $1.from }) else { return nil }
  return spans.dropFirst().map { RecordedStep(t: $0.from, page: $0.page) }
}
/// Pages in one bundle, as in the extension.
let maxRecordedPages = 500
/// The bundle split into the context without HAR and the HAR itself.
struct CaptureContextFiles {
  let context: Data
  let har: Data?
  /// Steps to the pages seen in the video (ADR 0013); empty with one page, a screenshot or an older extension.
  private(set) var pageSteps: [RecordedStep] = []
  init?(bundle: Data) {
    guard bundle.count <= maxContextBytes,
      var object = (try? JSONSerialization.jsonObject(with: bundle)) as? [String: Any],
      object["format"] as? String == "screenshot-note-context", (object["version"] as? NSNumber)?.intValue == 1
    else { return nil }
    let har = object.removeValue(forKey: "har") as? [String: Any]
    // Only the Mac adds the region geometry and its own part, not the extension.
    object.removeValue(forKey: "capture")
    object.removeValue(forKey: "elementsOutsideCapture")
    object.removeValue(forKey: "mac")
    if object["pages"] != nil || object["recording"] != nil {
      if let steps = recordedPageSteps(object) {
        pageSteps = steps
      } else {
        // Without them it is a context of the last page, as from an older extension.
        contextLog.error("pages of the recording left out: invalid")
        object.removeValue(forKey: "pages")
        object.removeValue(forKey: "recording")
      }
    }
    guard
      let context = try? JSONSerialization.data(
        withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    else { return nil }
    self.context = context
    self.har = har.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.withoutEscapingSlashes]) }
  }
  private init(context: Data, har: Data?) {
    self.context = context
    self.har = har
  }
  /// The browser bundle, or a context without one, with the Mac part. nil when there is nothing to keep: `text` says that
  /// the text of the image will be added on the way out (`outgoingContext`), so the file is needed even without `mac`.
  static func combining(_ bundle: CaptureContextFiles?, mac: [String: Any], text: Bool) -> CaptureContextFiles? {
    let extra = mac.isEmpty ? [:] : ["mac": mac]
    if let bundle { return bundle.inserting(extra) }
    guard text || !mac.isEmpty else { return nil }
    let time = ISO8601DateFormatter()
    time.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let object: [String: Any] = [
      "format": "screenshot-note-context", "version": 1, "capturedAt": time.string(from: Date()),
    ]
    return
      (try? JSONSerialization.data(
        withJSONObject: object.merging(extra) { a, _ in a },
        options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]))
      .map { CaptureContextFiles(context: $0, har: nil) }
  }
  /// Only elements visible in the region (mapped by geometry); unchanged without geometry or a map.
  /// The order stays, so the index in annotations matches the new list.
  func restrictingElements(to capture: CaptureGeometry?) -> CaptureContextFiles {
    guard let capture, var object = (try? JSONSerialization.jsonObject(with: context)) as? [String: Any],
      let elements = object["elements"] as? [Any], !elements.isEmpty,
      // An uncertain page content position (e.g. DevTools without Accessibility) does not prove the elements are outside the region.
      let geometry = (object["page"] as? [String: Any])?["geometry"] as? [String: Any],
      pageContentFrame(geometry, capture: capture) != nil
    else { return self }
    let visible = Set(mapElements(object, capture: capture).map(\.index))
    guard visible.count < elements.count else { return self }
    object["elements"] = elements.enumerated().filter { visible.contains($0.offset) }.map(\.element)
    // How many elements were outside the region (own key; `trimmed` means cut for size).
    object["elementsOutsideCapture"] = elements.count - visible.count
    guard
      let data = try? JSONSerialization.data(
        withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    else { return self }
    return CaptureContextFiles(context: data, har: har)
  }
  /// Context with the region geometry under the `capture` key.
  func attaching(_ capture: CaptureGeometry?) -> CaptureContextFiles {
    capture.map { inserting(["capture": $0.json]) } ?? self
  }
  /// A large object is not parsed again, the keys are inserted at the start.
  private func inserting(_ keys: [String: Any]) -> CaptureContextFiles {
    // An empty object would end with a comma after the insert.
    guard !keys.isEmpty, context.first == UInt8(ascii: "{"),
      let body = context.dropFirst().first(where: { !" \n\r\t".utf8.contains($0) }), body != UInt8(ascii: "}"),
      let extra = try? JSONSerialization.data(withJSONObject: keys, options: [.sortedKeys])
    else { return self }
    return CaptureContextFiles(context: extra.dropLast() + Data(",".utf8) + context.dropFirst(), har: har)
  }
  /// Writes the files next to the image in the working folder, readable only by the owner.
  func write(besides image: URL) throws {
    let sides = contextSidecars(image)
    do {
      // The file is created with 0600 right away, not after writing.
      for (data, url) in zip([context, har], sides) {
        guard let data else { continue }
        try? fm.removeItem(at: url)
        guard fm.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
          throw CloudFailure(L("browser.notSaveBrowserContext"))
        }
      }
    } catch {
      for url in sides { try? fm.removeItem(at: url) }
      throw error
    }
  }
}

/// Context policy of a folder, or the global one (`GlobalContext`), whose names to hide apply to all. The extension may only add redaction to it; it always hides cookies and authorization headers.
struct ContextPolicy: Codable, Equatable {
  var enabled = true, includeConsole = true, includeNetwork = true, includeElements = true, includeElementText = true,
    includeBodies = false
  /// Parts from the Mac: the captured app with system info, the text read from the image, and the steps of a recording.
  var includeApp = true, includeImageText = true, includeSteps = true
  var redactHeaders: [String] = [], redactQueryParams: [String] = []
  init() {}
  /// Which switch a key of the `mac` part belongs to; a key without one never leaves the draft.
  func allowsMac(_ key: String) -> Bool {
    switch key {
    case "app", "system": includeApp
    case "text": includeImageText
    case "steps": includeSteps
    default: false
    }
  }
  /// Names of clicked elements are element texts like those of the page.
  var includeTargetNames: Bool { includeElements && includeElementText }
  /// This policy without any part the other one does not allow; the names to hide are global.
  func narrowed(to other: ContextPolicy) -> ContextPolicy {
    var result = self
    for key in Self.parts + [\.enabled] { result[keyPath: key] = result[keyPath: key] && other[keyPath: key] }
    return result
  }
  /// Set when decoding policies of cloud folders: one stored before a Mac part existed must not start uploading it.
  static let cloudKey = CodingUserInfoKey(rawValue: "cloudContextPolicy")!
  // A missing or damaged field gets the default, so the whole folder list does not fail.
  init(from decoder: Decoder) throws {
    let addsMac = decoder.userInfo[Self.cloudKey] == nil
    includeApp = addsMac
    includeImageText = addsMac
    includeSteps = addsMac
    // A shape other than an object (older or newer version) means the default policy.
    guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
    let d = ContextPolicy()
    func flag(_ key: CodingKeys, _ fallback: Bool) -> Bool {
      ((try? c.decodeIfPresent(Bool.self, forKey: key)) ?? nil) ?? fallback
    }
    func list(_ key: CodingKeys) -> [String] {
      // Never cut here: a name left out would not be hidden (`fitsExtension`).
      Self.names(((try? c.decodeIfPresent([String].self, forKey: key)) ?? nil) ?? [], limit: .max)
    }
    enabled = flag(.enabled, d.enabled)
    includeConsole = flag(.includeConsole, d.includeConsole)
    includeNetwork = flag(.includeNetwork, d.includeNetwork)
    includeElements = flag(.includeElements, d.includeElements)
    includeElementText = flag(.includeElementText, d.includeElementText)
    includeBodies = flag(.includeBodies, d.includeBodies)
    includeApp = flag(.includeApp, addsMac)
    includeImageText = flag(.includeImageText, addsMac)
    includeSteps = flag(.includeSteps, addsMac)
    redactHeaders = list(.redactHeaders)
    redactQueryParams = list(.redactQueryParams)
  }
  /// List limits as in the extension (docs/fixtures/contract.json): at most this many names, each at most this many characters.
  static let maxNames = 200, maxNameChars = 200
  /// Names from a comma- or newline-separated list; without empty ones, control characters and case-insensitive duplicates.
  static func names(_ values: [String], limit: Int = maxNames) -> [String] {
    var result: [String] = []
    for value in values.flatMap({ $0.components(separatedBy: CharacterSet(charactersIn: ",;").union(.newlines)) }) {
      let name = value.trimmingCharacters(in: .whitespaces)
      if !name.isEmpty, name.count <= maxNameChars,
        !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
        !result.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame })
      {
        result.append(name)
      }
      if result.count == limit { break }
    }
    return result
  }
  /// The extension takes `maxNames` per list and leaves out the rest without a word, so with more it is not asked at all.
  var fitsExtension: Bool { redactHeaders.count <= Self.maxNames && redactQueryParams.count <= Self.maxNames }
  /// One switch per part with its title, in the order of the settings; bodies belong to network and element texts to elements.
  static var titledParts: [(part: WritableKeyPath<ContextPolicy, Bool>, title: String)] {
    [
      (\.includeConsole, L("common.context.consolePageErrors")),
      (\.includeNetwork, L("common.context.networkRequestsResponses")),
      (\.includeBodies, L("common.context.requestResponseBodies")),
      (\.includeElements, L("common.context.pageElementMap")),
      (\.includeElementText, L("common.context.includingElementText")),
      (\.includeApp, L("common.context.appAndSystem")),
      (\.includeImageText, L("common.context.textFromImage")),
      (\.includeSteps, L("common.context.recordingSteps")),
    ]
  }
  static let parts = titledParts.map(\.part)
  var hasParts: Bool { Self.parts.contains { self[keyPath: $0] } }
  /// Bodies and element texts are off without the part they belong to.
  var normalized: ContextPolicy {
    var policy = self
    policy.includeBodies = includeNetwork && includeBodies
    policy.includeElementText = includeTargetNames
    return policy
  }
  /// What the global setting leaves of a folder's one: the parts that are on in both, with the global names hidden.
  func limited(by global: ContextPolicy) -> ContextPolicy {
    var policy = self
    for part in Self.parts { policy[keyPath: part] = self[keyPath: part] && global[keyPath: part] }
    policy.enabled = enabled && global.hasParts
    (policy.redactHeaders, policy.redactQueryParams) = (global.redactHeaders, global.redactQueryParams)
    return policy
  }
  /// `CapturePolicy` for capture.request per PROTOCOL.md.
  var protocolJSON: [String: Any] {
    [
      "includeConsole": includeConsole, "includeNetwork": includeNetwork,
      "includeBodies": includeNetwork && includeBodies, "includeElements": includeElements,
      "includeElementText": includeElements && includeElementText,
      "redactCookies": true, "redactAuthHeaders": true, "redactHeaders": redactHeaders,
      "redactQueryParams": redactQueryParams,
    ]
  }
}
/// What a capture collects (ADR 0010). A folder decides only what of it is saved and sent.
enum GlobalContext {
  static let key = "GlobalContextPolicy"
  static var defaults = UserDefaults.standard
  private static var stored: ContextPolicy? {
    defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(ContextPolicy.self, from: $0) }
  }
  /// Until the first `migrate` it follows the folders.
  static var policy: ContextPolicy { stored ?? merged() }
  /// The parts to collect; nil when all of them are off, then nothing is asked for.
  static var collected: ContextPolicy? {
    let policy = policy
    return policy.hasParts ? policy : nil
  }
  /// The first global setting: the parts of all folders with the context on and the names of all folders, however many.
  static func merged(
    local: [Topic] = Topics.local, stored: [Topic] = Topics.storedLocal,
    cloud: [ContextPolicy] = Array(CloudContextPolicies.all.values)
  ) -> ContextPolicy {
    let on = (local.map { $0.contextPolicy ?? ContextPolicy() } + cloud).filter(\.enabled).map(\.normalized)
    let every = stored.compactMap(\.contextPolicy) + cloud
    var policy = ContextPolicy()
    for part in ContextPolicy.parts { policy[keyPath: part] = on.contains { $0[keyPath: part] } }
    policy.redactHeaders = ContextPolicy.names(every.flatMap(\.redactHeaders), limit: .max)
    policy.redactQueryParams = ContextPolicy.names(every.flatMap(\.redactQueryParams), limit: .max)
    return policy
  }
  /// Once after the update that brought the global setting; folders stay as they are.
  static func migrate() { if stored == nil { bestEffort("global context migration") { try store(merged()) } } }
  /// Throws rather than remove the stored setting: without one everything folders have on would be collected.
  private static func store(_ policy: ContextPolicy) throws {
    defaults.set(try JSONEncoder().encode(policy), forKey: key)
  }

  /// Saves the setting. In folders with the context on, a part switched off goes off, and one switched on goes on only in
  /// local folders: a cloud folder starts to upload it only through `everywhere`. Folders with the context off stay as they are.
  static func save(
    _ setting: ContextPolicy, everywhere: Bool = false, local: [Topic] = Topics.storedLocal,
    cloud: [Topic] = CloudFolders.shared.allTopics, storeLocal: ([Topic]) throws -> Void = Topics.storeLocal
  ) throws {
    let old = policy, new = setting.normalized
    func updated(_ policy: ContextPolicy, cloud: Bool, everywhere: Bool) -> ContextPolicy {
      guard policy.enabled else { return policy }
      var policy = policy
      for part in ContextPolicy.parts {
        if !new[keyPath: part] {
          policy[keyPath: part] = false
        } else if everywhere || !old[keyPath: part] {
          policy[keyPath: part] = everywhere || !cloud
        }
      }
      return policy
    }
    let topics = local.map { topic in
      var topic = topic
      let policy = updated(topic.contextPolicy ?? ContextPolicy(), cloud: false, everywhere: everywhere)
      topic.contextPolicy = policy == ContextPolicy() ? nil : policy
      return topic
    }
    if topics.map(\.contextPolicy) != local.map({ $0.contextPolicy == ContextPolicy() ? nil : $0.contextPolicy }) {
      try storeLocal(topics)
    }
    // A folder this Mac no longer knows was not in the confirmation, so it does not get anything new.
    let known = Set(cloud.compactMap(\.cloudFolderID))
    for (id, policy) in CloudContextPolicies.all {
      guard let folder = UUID(uuidString: id) else { continue }
      let changed = updated(policy, cloud: true, everywhere: everywhere && known.contains(folder))
      if changed != policy { CloudContextPolicies.set(changed, for: folder) }
    }
    try store(new)
    NotificationCenter.default.post(name: .globalContextChanged, object: nil)
  }
  /// Cloud folders that `save(_:everywhere:)` would make upload more than now, with everything they would upload then.
  static func newUploads(_ setting: ContextPolicy, cloud: [Topic] = CloudFolders.shared.allTopics) -> [(
    folder: Topic, policy: ContextPolicy
  )] {
    let old = policy, new = setting.normalized
    var seen = Set<UUID>()
    return cloud.compactMap { topic in
      guard let id = topic.cloudFolderID, seen.insert(id).inserted else { return nil }
      let stored = CloudContextPolicies.policy(id)
      let before = stored.limited(by: old).normalized
      guard stored.enabled, ContextPolicy.parts.contains(where: { new[keyPath: $0] && !before[keyPath: $0] })
      else { return nil }
      return (topic, new)
    }
  }
}
extension Notification.Name {
  /// The global context setting and with it possibly the folders changed.
  static let globalContextChanged = Notification.Name("ScreenshotNoteGlobalContextChanged")
}
/// Context policy of cloud folders stored in this Mac's UserDefaults; without an entry, context is off.
enum CloudContextPolicies {
  static let key = "CloudContextPolicies"
  static var defaults = UserDefaults.standard
  static var all: [String: ContextPolicy] {
    let decoder = JSONDecoder()
    decoder.userInfo[ContextPolicy.cloudKey] = true
    return defaults.data(forKey: key).flatMap { try? decoder.decode([String: ContextPolicy].self, from: $0) } ?? [:]
  }
  /// The folder's own setting; what may be sent is `effective`.
  static func policy(_ folder: UUID) -> ContextPolicy {
    all[folder.uuidString.lowercased()]
      ?? {
        var off = ContextPolicy()
        off.enabled = false
        return off
      }()
  }
  static func effective(_ folder: UUID) -> ContextPolicy { policy(folder).limited(by: GlobalContext.policy) }
  static func has(_ folder: UUID) -> Bool { all[folder.uuidString.lowercased()] != nil }
  /// True once, on the first launch of a version that uploads all pages of a video, when a cloud folder already had context
  /// on. Who turns it on later reads about the pages in the confirmation.
  static func announcesPages() -> Bool {
    let shown = "CloudContextPagesAnnounced"
    guard !defaults.bool(forKey: shown) else { return false }
    defaults.set(true, forKey: shown)
    return all.values.contains { $0.enabled }
  }
  static func set(_ policy: ContextPolicy, for folder: UUID) {
    var value = all
    value[folder.uuidString.lowercased()] = policy
    defaults.set(try? JSONEncoder().encode(value), forKey: key)
  }
}
extension Topic {
  /// The folder's own setting, nil when off. A cloud folder has it only on this Mac (off by default); a draft being saved
  /// carries the effective one in `contextPolicy`.
  var ownContextPolicy: ContextPolicy? {
    let policy = contextPolicy ?? cloudFolderID.map { CloudContextPolicies.policy($0) } ?? ContextPolicy()
    return policy.enabled ? policy : nil
  }
  /// What the folder saves and sends: its own setting limited by the global one.
  var effectiveContextPolicy: ContextPolicy? {
    ownContextPolicy.map { $0.limited(by: GlobalContext.policy) }.flatMap { $0.enabled ? $0 : nil }
  }
  /// The folder's current setting from the list; a folder that no longer exists or moved to the cloud attaches no context.
  func currentContextPolicy(in folders: [Topic]) -> ContextPolicy? {
    folders.first { $0.id == id }?.effectiveContextPolicy
  }
}

/// Context requested alongside screencapture. Without a connection to the extension there is no wait at all.
final class PendingCaptureContext: @unchecked Sendable {
  private let lock = NSLock()
  private var done = false
  private var files: CaptureContextFiles?
  private var waiters: [(CaptureContextFiles?) -> Void] = []
  /// `policy` is `GlobalContext.collected`; without one the request is not sent at all.
  /// For video, `windowMs` covers the whole recording; the element map does not belong to a video.
  /// `pages`: the page recording of the video, from `startPages`.
  static func start(
    policy: ContextPolicy?, bridge: BrowserBridge = .shared, windowMs: Int? = nil, pages: PageRecordingRequest? = nil,
    target: () -> [String: Any]? = browserCaptureTarget
  ) -> PendingCaptureContext? {
    guard let policy else {
      contextLog.notice("skipped: context off in Settings")
      return nil
    }
    guard policy.fitsExtension else {
      contextLog.error("skipped: more than \(ContextPolicy.maxNames) headers or parameters to hide")
      return nil
    }
    guard bridge.isRunning, !bridge.clients.isEmpty else {
      contextLog.notice("skipped: no browser extension connected")
      return nil
    }
    guard let target = target() else { return nil }
    var json = policy.protocolJSON
    if let windowMs {
      json["windowMs"] = windowMs
      json["includeElements"] = false
    }
    return PendingCaptureContext(
      bridge: bridge, target: target, policy: json, pages: pages, timeout: windowMs == nil ? 30 : 5)
  }
  /// Starts following the pages of the recorded browser window before the countdown, also without page elements and for a
  /// recording of a window. nil when there is nothing to collect or no extension that can do it.
  static func startPages(policy: ContextPolicy?, target: [String: Any]?, bridge: BrowserBridge = .shared) -> String? {
    guard let policy, policy.fitsExtension, let target else { return nil }
    return bridge.startPages(target: target, policy: policy.protocolJSON)
  }
  /// How long a finished recording waits for its context. The extension builds the bundle of a long recording for up to
  /// 2 s before it sends anything, so it gets 5 s to start and up to 3 s more once the bundle is arriving.
  static func patience(pages: Bool) -> TimeInterval { pages ? 8 : 1 }
  /// The deadline also covers interactive region selection; after the capture only `wait(upTo:)` waits.
  init(
    bridge: BrowserBridge, target: [String: Any]?, policy: [String: Any]? = nil, pages: PageRecordingRequest? = nil,
    timeout: TimeInterval = 30
  ) {
    // Several browsers answer at once; only the bundle from the target window counts.
    let bounds = target?["windowBounds"] as? [String: CGFloat]
    Task.detached {
      let data = await bridge.request(
        policy: policy, target: target, pages: pages, timeout: pages == nil ? timeout : 5, grace: pages == nil ? 0 : 3,
        accept: { bundleMatches($0, bounds: bounds) })
      if data == nil { contextLog.notice("no matching bundle from the extension") }
      self.finish(data.flatMap(CaptureContextFiles.init(bundle:)))
    }
  }
  private func finish(_ result: CaptureContextFiles?) {
    lock.lock()
    guard !done else {
      lock.unlock()
      return
    }
    done = true
    files = result
    let pending = waiters
    waiters = []
    lock.unlock()
    DispatchQueue.main.async { for waiter in pending { waiter(result) } }
  }
  /// Called on the main thread; passes the result right away, or nil after `limit` seconds at the latest.
  func wait(upTo limit: TimeInterval, _ completion: @escaping (CaptureContextFiles?) -> Void) {
    dispatchPrecondition(condition: .onQueue(.main))
    var called = false
    let once: (CaptureContextFiles?) -> Void = {
      if !called {
        called = true
        completion($0)
      }
    }
    lock.lock()
    if done {
      let result = files
      lock.unlock()
      once(result)
      return
    }
    waiters.append(once)
    lock.unlock()
    DispatchQueue.main.asyncAfter(deadline: .now() + limit) { once(nil) }
  }
}

/// Page text as single-line code; creates no link or formatting.
func inlineCode(_ text: String, limit: Int = 200) -> String {
  "`" + inlineText(text.replacingOccurrences(of: "`", with: "'"), limit: limit) + "`"
}
/// Page text on a single line, for menus and labels.
func inlineText(_ text: String, limit: Int = 200) -> String {
  var plain = text.components(separatedBy: CharacterSet.controlCharacters.union(.newlines)).joined(separator: " ")
    .trimmingCharacters(in: .whitespaces)
  // The limit also applies to scalar values, so combining characters cannot inflate the line.
  if plain.count > limit || plain.unicodeScalars.count > limit * 4 {
    var scalars = String.UnicodeScalarView()
    scalars.append(contentsOf: plain.unicodeScalars.prefix(limit * 4))
    plain = String(String(scalars).prefix(limit)) + "…"
  }
  return plain.isEmpty ? "?" : plain
}
/// Context summary for the callout and {context}. The extension's `summary` always describes the full data.
struct ContextSummary {
  var url = "", errors = 0, failedCount = 0
  var failed: [String] = [], messages: [String] = []
  var trimmed: String?
  /// App name and version (or what else is known) of a context without a browser; nil with a browser bundle.
  var mac: String?
  /// First steps of a recording.
  var steps: [String] = []
  /// Pages seen in a video by the time they first appeared; empty for a screenshot or an older extension.
  var pages: [(title: String, url: String)] = []
  /// The first pages for the menu; the last line says how many more there are.
  func pageRows(limit: Int = 10) -> [(title: String, tip: String?)] {
    let rows = pages.prefix(limit).map { (title: $0.title, tip: Optional($0.url)) }
    return pages.count > limit
      ? rows + [(title: LF("session.thumbnails.morePages", String(pages.count - limit)), tip: nil)] : rows
  }
  init?(_ data: Data) {
    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      object["format"] as? String == "screenshot-note-context"
    else { return nil }
    steps = Self.steps((object["mac"] as? [String: Any])?["steps"], pages: object["pages"])
    if isMacOnlyContext(object) {
      let part = object["mac"] as? [String: Any]
      let app = part?["app"] as? [String: Any]
      let system = (part?["system"] as? [String: Any])?["macos"] as? String
      let name = [app?["name"], app?["version"]].compactMap { $0 as? String }.joined(separator: " ")
      mac =
        name.isEmpty ? system.map { "macOS " + $0 } ?? L(steps.isEmpty ? "browser.imageText" : "browser.steps") : name
      return
    }
    func int(_ value: Any?) -> Int { max(0, (value as? NSNumber)?.intValue ?? 0) }
    let summary = object["summary"] as? [String: Any] ?? [:]
    url = (object["page"] as? [String: Any])?["url"] as? String ?? ""
    pages = (object["pages"] as? [[String: Any]] ?? []).map { page in
      let url = page["url"] as? String ?? ""
      let name = (page["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let start = int((page["visible"] as? [[NSNumber]])?.first?.first)
      return (videoDuration(start / 1000 * 1000) + "  " + inlineText(name.isEmpty ? url : name, limit: 70), url)
    }
    errors = int(summary["consoleErrors"]) + int(summary["uncaughtErrors"])
    let requests = summary["failedRequests"] as? [[String: Any]] ?? []
    failedCount = requests.count
    failed = requests.prefix(3).map { request in
      let raw = request["url"] as? String ?? ""
      let path = URLComponents(string: raw)?.path ?? ""
      let result =
        (request["status"] as? NSNumber).map { String($0.intValue) }
        ?? inlineCode(request["error"] as? String ?? "?", limit: 80)
      return inlineCode((request["method"] as? String ?? "?") + " " + (path.isEmpty ? raw : path)) + " → " + result
    }
    let entries = (object["console"] as? [[String: Any]] ?? []).compactMap { entry -> String? in
      if entry["kind"] as? String == "error" { return entry["message"] as? String ?? "" }
      if entry["kind"] as? String == "console", entry["level"] as? String == "error" {
        return (entry["args"] as? [String] ?? []).joined(separator: " ")
      }
      return nil
    }
    messages = entries.suffix(3).map { inlineCode($0) }
    if let cut = object["trimmed"] as? [String: Any] {
      var parts: [String] = []
      if cut["bodies"] as? Bool == true { parts.append(L("browser.withoutBodies")) }
      if int(cut["network"]) > 0 {
        parts.append(
          LF("browser.requests", int(cut["network"])))
      }
      if int(cut["console"]) > 0 {
        parts.append(
          LF("browser.consoleEntries", int(cut["console"])))
      }
      if int(cut["elements"]) > 0 {
        parts.append(
          LF("browser.elements", int(cut["elements"])))
      }
      if int(cut["pages"]) > 0 { parts.append(LF("browser.pages", int(cut["pages"]))) }
      trimmed = L("browser.trimmedFitSizeLimit") + (parts.isEmpty ? "" : ": " + parts.joined(separator: ", "))
    }
  }
  private static func steps(_ value: Any?, pages: Any?) -> [String] {
    let items = (value as? [String: Any])?["items"] as? [[String: Any]] ?? []
    let names = Dictionary(
      (pages as? [[String: Any]] ?? []).compactMap { page in
        (page["id"] as? String).map { id in
          (id, ["title", "url"].compactMap { page[$0] as? String }.first { !$0.isEmpty } ?? "")
        }
      }, uniquingKeysWith: { a, _ in a })
    return items.prefix(10).map { item in
      let seconds = max(0, (item["t"] as? NSNumber)?.intValue ?? 0) / 1000
      let app = (item["app"] as? String).map { inlineCode($0) }
      if item["kind"] as? String == "app" {
        return LF("browser.stepApp", videoDuration(seconds * 1000), app ?? "`?`")
      }
      if item["kind"] as? String == "page" {
        let name = (item["pageref"] as? String).flatMap { names[$0] } ?? ""
        return LF("browser.stepPage", videoDuration(seconds * 1000), inlineCode(name))
      }
      let target = item["target"] as? [String: Any]
      let words = ["role", "name"].compactMap { (target?[$0] as? String).map { inlineCode($0) } }
      let right = item["button"] as? String == "right"
      return
        ([LF(right ? "browser.stepRightClick" : "browser.stepClick", videoDuration(seconds * 1000))] + words
        + (app.map { ["(\($0))"] } ?? [])).joined(separator: " ")
    }
  }
  /// Page address with the error counts, or the captured app.
  var heading: String { mac.map { inlineCode($0) } ?? inlineCode(url) + " (" + counts + ")" }
  var counts: String {
    let parts = [
      errors > 0 ? LF("browser.errors", errors) : nil,
      failedCount > 0
        ? LF("browser.failedRequests", failedCount) : nil,
    ].compactMap { $0 }
    return parts.isEmpty ? L("browser.noErrors") : parts.joined(separator: ", ")
  }
}
/// Links to the exported context files; without a browser (`mac`) there is no console.
private func contextLinks(_ base: String, har: Bool, mac: Bool, annotations: Bool = false) -> String {
  ((annotations ? [videoAnnotationsLink(base)] : []) + (har ? ["[HAR](<assets/\(base).har>)"] : []) + [
    "[" + L(mac ? "common.context" : "common.console") + "](<assets/\(base).context.json>)"
  ])
  .joined(
    separator: " · ")
}
/// Link to the machine-readable annotations of a video (ADR 0009); in the context callout, or in its own without context.
private func videoAnnotationsLink(_ base: String) -> String {
  "[" + L("browser.videoAnnotations") + "](<assets/\(base).\(videoLayerExtensions[1])>)"
}
private func videoAnnotationsCallout(_ base: String) -> String {
  "> [!bug]- " + L("browser.videoAnnotations") + "\n> - " + videoAnnotationsLink(base)
}
func hasVideoAnnotations(_ assets: URL, _ image: String) -> Bool {
  fm.fileExists(atPath: assetVideoLayer(assets, image).annotations.path)
}
/// Callout below an image: its context, for a video with annotations also their link; nil without both.
func imageCallout(_ summary: ContextSummary?, base: String, har: Bool, annotations: Bool) -> String? {
  summary.map { contextCallout($0, base: base, har: har, annotations: annotations) }
    ?? (annotations ? videoAnnotationsCallout(base) : nil)
}
/// Collapsible callout below the image per PROTOCOL.md.
func contextCallout(_ summary: ContextSummary, base: String, har: Bool, annotations: Bool = false) -> String {
  var lines = ["> [!bug]- " + L("common.context") + ": " + summary.heading]
  lines += summary.failed.map { "> - " + $0 }
  if summary.failedCount > summary.failed.count {
    lines.append("> - " + LF("browser.moreFailedRequests", summary.failedCount - summary.failed.count))
  }
  lines += summary.messages.map { "> - " + $0 }
  lines += summary.steps.map { "> - " + $0 }
  if let trimmed = summary.trimmed { lines.append("> - " + trimmed) }
  lines.append("> - " + contextLinks(base, har: har, mac: summary.mac != nil, annotations: annotations))
  return lines.joined(separator: "\n")
}
/// The {context} placeholder: one line per screenshot with context.
func sessionContextMarkdown(_ items: [(number: Int, summary: ContextSummary, base: String, har: Bool)]) -> String {
  items.map {
    "- Screenshot \($0.number): " + $0.summary.heading + " · "
      + contextLinks($0.base, har: $0.har, mac: $0.summary.mac != nil)
  }.joined(separator: "\n")
}
// Callout at the end of the image caption; removed from the caption when a saved session is read.
private let calloutExpression = try! NSRegularExpression(
  pattern:
    "(?:\\A|\\n\\n)> \\[!bug\\]- [^\\n]*(?:\\n> [^\\n]*)*?\\n> - [^\\n]*\\]\\(<assets/[^>\\n]+\\.(?:context|video-annotations)\\.json>\\)\\s*\\z"
)
func stripContextCallout(_ note: String) -> String {
  guard
    let match = calloutExpression.firstMatch(in: note, range: NSRange(location: 0, length: (note as NSString).length))
  else { return note }
  return (note as NSString).substring(to: match.range.location)
}
/// Copies the context of an exported image from assets/ to the working folder. Returns true when context existed.
func importAssetContext(assets: URL, image: String, to destination: URL) throws -> Bool {
  let sources = assetContextFiles(assets, image)
  let targets = contextSidecars(destination)
  guard (try? boundedData(sources[0], max: maxContextBytes)) != nil else { return false }
  do {
    for (source, target) in zip(sources, targets)
    where (try? source.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
      try fm.copyItem(at: source, to: target)
    }
  } catch {
    for url in targets { try? fm.removeItem(at: url) }
    throw error
  }
  return true
}
/// {screenshots} with callouts below the images and {context} from the context files in assets/.
/// Images are rendered with the folder's image template (nil = built-in).
func screenshotsWithContext(
  _ names: [String], _ captions: [String], assets: URL, without excluded: Set<String> = [], imageTemplate: String? = nil
) -> (screenshots: String, context: String) {
  var items: [(number: Int, summary: ContextSummary, base: String, har: Bool)] = []
  let blocks = zip(names, captions).enumerated().map { (offset, pair) -> ImageBlock in
    var block = ImageBlock(name: pair.0, caption: pair.1)
    let video = assetVideoFiles(assets, pair.0)
    if fm.fileExists(atPath: video[0].path), let info = readVideoInfo(video[1]) { block.videoMs = info.durationMs }
    let base = (pair.0 as NSString).deletingPathExtension
    let files = assetContextFiles(assets, pair.0)
    let har = fm.fileExists(atPath: files[1].path)
    let summary =
      excluded.contains(pair.0)
      ? nil : (try? boundedData(files[0], max: maxContextBytes)).flatMap { ContextSummary($0) }
    block.context =
      imageCallout(
        summary, base: base, har: har, annotations: block.videoMs != nil && hasVideoAnnotations(assets, pair.0))
      ?? block.context
    if let summary { items.append((offset + 1, summary, base, har)) }
    return block
  }
  return (renderImageBlocks(blocks, template: imageTemplate), sessionContextMarkdown(items))
}
