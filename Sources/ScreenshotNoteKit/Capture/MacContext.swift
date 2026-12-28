import AppKit
import CoreGraphics

// The `mac` part of context.json (ADR 0010): the captured app and this Mac. The text of the image is in ImageText.swift,
// the steps of a recording in ClickRecorder.swift.

/// Windows on screen, front to back.
func onScreenWindows() -> [[String: Any]] {
  (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]])
    ?? []
}
/// Windows of other apps that can be the captured one, front to back.
private func foreignWindows(_ windows: [[String: Any]], own: pid_t) -> [(window: [String: Any], rect: CGRect)] {
  largeWindows(windows).filter {
    ($0.window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0
      && windowNumber($0.window, kCGWindowOwnerPID).map { $0 != Int(own) } ?? false
  }
}
/// The window the captured area shows (global points, origin top left), never one of this app.
/// A region takes the topmost window under its center, so a window that only touches a corner is not described instead of
/// the one the user selected. A whole display takes the frontmost app (`front`), then its topmost window.
func capturedWindow(
  _ windows: [[String: Any]], area: CGRect, region: Bool, front: pid_t? = nil,
  own: pid_t = ProcessInfo.processInfo.processIdentifier
) -> [String: Any]? {
  // Overlays of utilities are on other layers and often invisible; a panel counts only when the region was drawn inside it.
  let panels = [NSWindow.Level.floating, .modalPanel].map(\.rawValue)
  let candidates = foreignWindows(windows, own: own).filter { window, rect in
    guard let layer = windowNumber(window, kCGWindowLayer) else { return false }
    return layer == 0 ? rect.intersects(area) : region && panels.contains(layer) && rect.contains(area)
  }
  let center = CGPoint(x: area.midX, y: area.midY)
  let preferred = candidates.first {
    region ? $0.rect.contains(center) : windowNumber($0.window, kCGWindowOwnerPID) == front.map(Int.init)
  }
  return (preferred ?? candidates.first)?.window
}
/// Plain text of another app cut to `limit` UTF-16 units, which is how the web counts characters.
func clippedText(_ text: String, _ limit: Int) -> String {
  var text = String(text.prefix(limit))
  while text.utf16.count > limit { text.removeLast() }
  return text
}
enum MacContext {
  static let maxChars = 300
  /// `app` and `system` for a captured area, a region or a whole display.
  /// `front`: the frontmost app; nil while it is this one, with the note window open.
  static func current(
    area: CGRect, region: Bool, windows: [[String: Any]] = onScreenWindows(),
    front: NSRunningApplication? = NSWorkspace.shared.frontmostApplication.flatMap {
      $0.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : $0
    }
  ) -> [String: Any] {
    var result = ["system": system(area: area)]
    let own = ProcessInfo.processInfo.processIdentifier
    if !region, let front,
      !foreignWindows(windows, own: own).contains(where: {
        windowNumber($0.window, kCGWindowLayer) == 0
          && windowNumber($0.window, kCGWindowOwnerPID) == Int(front.processIdentifier)
      })
    {
      // The frontmost app without any window, e.g. Finder; the windows on the display belong to apps behind it.
      result["app"] = app(front, name: nil, window: nil)
    } else if let window = capturedWindow(windows, area: area, region: region, front: front?.processIdentifier) {
      result["app"] = app(
        windowNumber(window, kCGWindowOwnerPID).flatMap { NSRunningApplication(processIdentifier: pid_t($0)) },
        name: window[kCGWindowOwnerName as String], window: window[kCGWindowName as String])
    }
    return result.filter { !$0.value.isEmpty }
  }
  private static func app(_ app: NSRunningApplication?, name: Any?, window: Any?) -> [String: Any] {
    // Read from disk: Bundle would keep the version from before an app update.
    let info =
      app?.bundleURL.flatMap { CFBundleCopyInfoDictionaryInDirectory($0 as CFURL) as? [String: Any] } ?? [:]
    let values: [String: Any?] = [
      "name": app?.localizedName ?? name, "bundleId": app?.bundleIdentifier,
      "version": info["CFBundleShortVersionString"], "build": info["CFBundleVersion"], "window": window,
    ]
    return values.compactMapValues { value in
      (value as? String).flatMap { $0.isEmpty ? nil : clippedText($0, maxChars) }
    }
  }
  static func system(area: CGRect) -> [String: Any] {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    var macos = "\(version.majorVersion).\(version.minorVersion)"
    if version.patchVersion > 0 { macos += ".\(version.patchVersion)" }
    var size = 0
    if sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 {
      var build = [CChar](repeating: 0, count: size)
      if sysctlbyname("kern.osversion", &build, &size, nil, 0) == 0 { macos += " (\(String(cString: build)))" }
    }
    var result: [String: Any] = [
      "macos": macos, "arch": RecordingLimits.isAppleSilicon ? "arm64" : "x86_64",
      "appearance": UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" ? "dark" : "light",
    ]
    if let language = Locale.preferredLanguages.first { result["language"] = language }
    let screens = NSScreen.screens
    let center = CGPoint(x: area.midX, y: area.midY)
    if let screen = screens.first(where: { quartzRect($0.frame).contains(center) })
      ?? screens.first(where: { quartzRect($0.frame).intersects(area) })
    {
      result["display"] = [
        "width": Int(screen.frame.width), "height": Int(screen.frame.height),
        "scale": Double(screen.backingScaleFactor),
      ]
    }
    return result
  }
}

/// A context without a browser bundle: only what this Mac wrote. Its `mac` key may still be missing in a draft, where the
/// text of the image is added on the way out.
func isMacOnlyContext(_ object: [String: Any]) -> Bool {
  object["format"] as? String == "screenshot-note-context"
    && Set(object.keys).isSubset(of: ["format", "version", "capturedAt", "mac"])
}
/// The context without its browser part, for a target whose rules that part was not collected under; nil without a Mac part.
func macOnlyContext(_ data: Data) -> Data? {
  guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
    var mac = object["mac"] as? [String: Any]
  else { return nil }
  if mac["steps"] != nil { mac["steps"] = stepsWithoutPages(mac["steps"]) }
  if mac.isEmpty { return nil }
  object["mac"] = mac
  return try? JSONSerialization.data(
    withJSONObject: object.filter { ["format", "version", "capturedAt", "mac"].contains($0.key) },
    options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
}
/// The context as it goes out (export, upload and sending alike): the Mac part by the folder policy. `text` gets the text in
/// the file and returns the one that goes out; it is called only while the switch is on. Text in a draft may describe an
/// earlier version of the image, only a queued job has its own. Returns nil when nothing may go out: a context without a
/// browser that has no part left, or a file that cannot be cleaned.
func outgoingContext(_ data: Data, policy: ContextPolicy, text: (Any?) throws -> Any?) rethrows -> Data? {
  guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
    if policy.includeApp && policy.includeImageText && policy.includeSteps && policy.includeTargetNames { return data }
    contextLog.error("unreadable context left out, a Mac part is switched off")
    return nil
  }
  let macOnly = isMacOnlyContext(object)
  let before = object["mac"] as? NSObject
  var mac = (object["mac"] as? [String: Any] ?? [:]).filter { policy.allowsMac($0.key) }
  if !policy.includeTargetNames, mac["steps"] != nil { mac["steps"] = stepsWithoutNames(mac["steps"]) }
  mac["text"] =
    policy.allowsMac("text") && object["format"] as? String == "screenshot-note-context" ? try text(mac["text"]) : nil
  let after: NSObject? = mac.isEmpty ? nil : mac as NSDictionary
  object["mac"] = after
  if macOnly, after == nil { return nil }
  // Unchanged bytes keep their hash.
  if before == after { return data }
  // Never the original on failure: it may hold text that must not go out.
  var options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
  // Raw line breaks are only in an indented file; a compact one must not grow over the upload limit.
  if data.contains(UInt8(ascii: "\n")) { options.insert(.prettyPrinted) }
  var result: Data?
  bestEffort("outgoing context") { result = try JSONSerialization.data(withJSONObject: object, options: options) }
  return result
}
