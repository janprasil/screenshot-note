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
/// The bundle split into the context without HAR and the HAR itself.
struct CaptureContextFiles {
  let context: Data
  let har: Data?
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
  /// Remembers which names were asked to be hidden for all folders, so that `restrictContextFile` takes those of the other
  /// folders out of the policy in the file that goes out.
  func hiding(_ policy: ContextPolicy) -> CaptureContextFiles {
    policy.redactHeaders.isEmpty && policy.redactQueryParams.isEmpty
      ? self
      : inserting([
        Self.hiddenKey: ["redactHeaders": policy.redactHeaders, "redactQueryParams": policy.redactQueryParams]
      ])
  }
  static let hiddenKey = "hiddenForAllFolders"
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

/// Context policy of a local folder. The extension may only add redaction to it; it always hides cookies and authorization headers.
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
      Self.names(((try? c.decodeIfPresent([String].self, forKey: key)) ?? nil) ?? [])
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
  /// What a capture collects into the draft: every part that at least one folder takes, with the headers and parameters of all
  /// of them hidden. The folder the note is saved to decides what goes out. nil when no folder has the context on.
  static func collected(for folders: [Topic] = Topics.all) -> ContextPolicy? {
    let policies = folders.compactMap(\.effectiveContextPolicy)
    guard !policies.isEmpty else {
      contextLog.notice("skipped: context off in all folders")
      return nil
    }
    func taken(_ part: (ContextPolicy) -> Bool) -> Bool { policies.contains(where: part) }
    var all = ContextPolicy()
    all.includeConsole = taken(\.includeConsole)
    all.includeNetwork = taken(\.includeNetwork)
    all.includeBodies = taken { $0.includeNetwork && $0.includeBodies }
    all.includeElements = taken(\.includeElements)
    all.includeElementText = taken(\.includeTargetNames)
    all.includeApp = taken(\.includeApp)
    all.includeImageText = taken(\.includeImageText)
    all.includeSteps = taken(\.includeSteps)
    all.redactHeaders = names(policies.flatMap(\.redactHeaders), limit: .max)
    all.redactQueryParams = names(policies.flatMap(\.redactQueryParams), limit: .max)
    return all
  }
  /// The extension takes `maxNames` per list and leaves out the rest without a word, so with more it is not asked at all.
  var fitsExtension: Bool {
    let fits = redactHeaders.count <= Self.maxNames && redactQueryParams.count <= Self.maxNames
    if !fits { contextLog.error("skipped: the folders hide more than \(Self.maxNames) headers or parameters together") }
    return fits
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
/// Context policy of cloud folders stored in this Mac's UserDefaults; without an entry, context is off.
enum CloudContextPolicies {
  static let key = "CloudContextPolicies"
  static var defaults = UserDefaults.standard
  private static func all() -> [String: ContextPolicy] {
    let decoder = JSONDecoder()
    decoder.userInfo[ContextPolicy.cloudKey] = true
    return defaults.data(forKey: key).flatMap { try? decoder.decode([String: ContextPolicy].self, from: $0) } ?? [:]
  }
  static func policy(_ folder: UUID) -> ContextPolicy {
    all()[folder.uuidString.lowercased()]
      ?? {
        var off = ContextPolicy()
        off.enabled = false
        return off
      }()
  }
  static func has(_ folder: UUID) -> Bool { all()[folder.uuidString.lowercased()] != nil }
  static func set(_ policy: ContextPolicy, for folder: UUID) {
    var value = all()
    value[folder.uuidString.lowercased()] = policy
    defaults.set(try? JSONEncoder().encode(value), forKey: key)
  }
}
extension Topic {
  /// A cloud folder has a policy only on this Mac (off by default); a draft snapshot carries it in `contextPolicy`.
  var effectiveContextPolicy: ContextPolicy? {
    let policy = contextPolicy ?? cloudFolderID.map { CloudContextPolicies.policy($0) } ?? ContextPolicy()
    return policy.enabled ? policy : nil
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
  /// `policy` is `ContextPolicy.collected`; without one the request is not sent at all.
  /// For video, `windowMs` covers the whole recording; the element map does not belong to a video.
  static func start(
    policy: ContextPolicy?, bridge: BrowserBridge = .shared, windowMs: Int? = nil,
    target: () -> [String: Any]? = browserCaptureTarget
  ) -> PendingCaptureContext? {
    guard let policy, policy.fitsExtension else { return nil }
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
      bridge: bridge, target: target, policy: json, hiding: policy, timeout: windowMs == nil ? 30 : 5)
  }
  /// The deadline also covers interactive region selection; after the capture only `wait(upTo:)` waits.
  init(
    bridge: BrowserBridge, target: [String: Any]?, policy: [String: Any]? = nil, hiding: ContextPolicy = .init(),
    timeout: TimeInterval = 30
  ) {
    // Several browsers answer at once; only the bundle from the target window counts.
    let bounds = target?["windowBounds"] as? [String: CGFloat]
    Task.detached {
      let data = await bridge.request(
        policy: policy, target: target, timeout: timeout, accept: { bundleMatches($0, bounds: bounds) })
      if data == nil { contextLog.notice("no matching bundle from the extension") }
      self.finish(data.flatMap(CaptureContextFiles.init(bundle:))?.hiding(hiding))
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
  var plain = text.components(separatedBy: CharacterSet.controlCharacters.union(.newlines)).joined(separator: " ")
    .replacingOccurrences(of: "`", with: "'").trimmingCharacters(in: .whitespaces)
  // The limit also applies to scalar values, so combining characters cannot inflate the line.
  if plain.count > limit || plain.unicodeScalars.count > limit * 4 {
    var scalars = String.UnicodeScalarView()
    scalars.append(contentsOf: plain.unicodeScalars.prefix(limit * 4))
    plain = String(String(scalars).prefix(limit)) + "…"
  }
  return "`" + (plain.isEmpty ? "?" : plain) + "`"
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
  init?(_ data: Data) {
    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      object["format"] as? String == "screenshot-note-context"
    else { return nil }
    steps = Self.steps((object["mac"] as? [String: Any])?["steps"])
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
      trimmed = L("browser.trimmedFitSizeLimit") + (parts.isEmpty ? "" : ": " + parts.joined(separator: ", "))
    }
  }
  private static func steps(_ value: Any?) -> [String] {
    let items = (value as? [String: Any])?["items"] as? [[String: Any]] ?? []
    return items.prefix(10).map { item in
      let seconds = max(0, (item["t"] as? NSNumber)?.intValue ?? 0) / 1000
      let app = (item["app"] as? String).map { inlineCode($0) }
      if item["kind"] as? String == "app" {
        return LF("browser.stepApp", videoDuration(seconds * 1000), app ?? "`?`")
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
