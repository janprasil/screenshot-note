import AppKit
import CoreGraphics

// The `mac` part of context.json (ADR 0010): the captured app and this Mac. The text of the image is in ImageText.swift.

/// Windows on screen, front to back.
func onScreenWindows() -> [[String: Any]] {
  (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]])
    ?? []
}
/// The window the captured area shows (global points, origin top left), never one of this app.
/// A region takes the topmost window under its center, so a window that only touches a corner is not described instead of
/// the one the user selected. A whole display takes the frontmost app (`front`), then its topmost window.
func capturedWindow(
  _ windows: [[String: Any]], area: CGRect, region: Bool, front: pid_t? = nil,
  own: pid_t = ProcessInfo.processInfo.processIdentifier
) -> [String: Any]? {
  func number(_ window: [String: Any], _ key: CFString) -> Double? { (window[key as String] as? NSNumber)?.doubleValue }
  let candidates = windows.compactMap { window -> (window: [String: Any], rect: CGRect)? in
    guard number(window, kCGWindowLayer) == 0, number(window, kCGWindowAlpha) != 0,
      let pid = number(window, kCGWindowOwnerPID), pid != Double(own),
      let bounds = window[kCGWindowBounds as String] as? NSDictionary,
      let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary), rect.intersects(area)
    else { return nil }
    return (window, rect)
  }
  let center = CGPoint(x: area.midX, y: area.midY)
  let preferred = candidates.first {
    region ? $0.rect.contains(center) : number($0.window, kCGWindowOwnerPID) == front.map(Double.init)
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
  static func current(area: CGRect, region: Bool, windows: [[String: Any]] = onScreenWindows()) -> [String: Any] {
    var result = ["system": system(area: area)]
    let own = ProcessInfo.processInfo.processIdentifier
    // With the note window open this app is frontmost itself.
    let front = NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == own ? nil : $0 }
    if let window = capturedWindow(windows, area: area, region: region, front: front?.processIdentifier) {
      let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
      result["app"] = app(
        pid.flatMap { NSRunningApplication(processIdentifier: $0) }, name: window[kCGWindowOwnerName as String],
        window: window[kCGWindowName as String])
    } else if !region, let front,
      !windows.contains(where: {
        ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == front.processIdentifier
      })
    {
      // The frontmost app without any window, e.g. Finder over an empty desktop.
      result["app"] = app(front, name: nil, window: nil)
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
/// The context as it leaves the draft (export and upload alike): the Mac part by the folder policy, with the text read from
/// `image`, the exact bytes that go out; nil image = a video. Text already in the file is never passed on, it may describe
/// an earlier version of the image. Returns nil when a context without a browser has nothing left.
func outgoingContext(_ data: Data, image: Data?, policy: ContextPolicy, deadline: DispatchTime) -> Data? {
  guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return data }
  let macOnly = isMacOnlyContext(object)
  let before = object["mac"] as? NSObject
  var mac = object["mac"] as? [String: Any] ?? [:]
  if !policy.includeApp {
    mac["app"] = nil
    mac["system"] = nil
  }
  mac["text"] =
    policy.includeImageText && object["format"] as? String == "screenshot-note-context"
    ? image.flatMap { ImageText.shared.text(of: $0, by: deadline) } : nil
  let after: NSObject? = mac.isEmpty ? nil : mac as NSDictionary
  object["mac"] = after
  if macOnly, after == nil { return nil }
  // Unchanged bytes keep their hash.
  if before == after { return data }
  // Never the original on failure: it may hold text that must not go out.
  return try? JSONSerialization.data(
    withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
}
/// The folder may have switched off a Mac part after the attachment was queued.
func macContextAllowed(_ context: URL, policy: ContextPolicy) -> Bool {
  if policy.includeApp && policy.includeImageText { return true }
  guard let data = try? boundedData(context, max: CloudAttachment.limit),
    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  else { return false }
  let mac = object["mac"] as? [String: Any] ?? [:]
  return (policy.includeApp || (mac["app"] == nil && mac["system"] == nil))
    && (policy.includeImageText || mac["text"] == nil)
}
