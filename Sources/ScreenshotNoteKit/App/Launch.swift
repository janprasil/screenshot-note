import AppKit
import BridgeWire

/// Capture request from a second running copy of the same environment; other environments do not get it.
let captureNotification = NSNotification.Name(AppEnvironment.current.identifier("capture"))

/// App start; called by the thin executable.
public enum ScreenshotNoteApp {
  public static func main() throws {
    if CommandLine.arguments.contains("--language-check") {
      print(AppLanguage.current)
      exit(0)
    }
    // Tests are in the test host; the old switch must not start the app or a capture.
    if CommandLine.arguments.contains(where: { $0.hasSuffix("-self-test") || $0 == "--interactive-ui-tests" }) {
      fputs("Tests run from \(AppEnvironment.current.appName) Tests.app built by build.sh.\n", stderr)
      exit(64)
    }

    // Tests and previews work with their own temporary index.
    if CommandLine.arguments.contains(where: {
      ($0.hasSuffix("-test") && $0 != "--preview-test") || $0 == "--design-export"
    }) {
      SessionIndex.shared = SessionIndex(
        file: fm.temporaryDirectory.appendingPathComponent("sn-index-" + UUID().uuidString + ".json"))
      TemplateDefaults.shared = TemplateDefaults(
        store: UserDefaults(suiteName: "sn-test-" + UUID().uuidString)!, connection: { nil })
    }
    if let index = CommandLine.arguments.firstIndex(of: "--design-export") {
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.accessory)
      installEditingMenu()
      let path =
        CommandLine.arguments.count > index + 1 ? CommandLine.arguments[index + 1] : "/tmp/Screenshot-Note-Design"
      try exportDesignPreviews(to: URL(fileURLWithPath: path, isDirectory: true))
      exit(0)
    }
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: AppEnvironment.current.bundleID).filter
    { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    // Older staging and local copies (before #94) have the production bundle ID and data; they cannot run alongside.
    let environment = { (bundle: URL?) in
      bundle.flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "ScreenshotNoteEnvironment") as? String }
    }
    if let other = running.first(where: { environment($0.bundleURL) != environment(Bundle.main.bundleURL) }),
      !CommandLine.arguments.contains("--preview-test")
    {
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.accessory)
      NSApp.activate(ignoringOtherApps: true)
      let alert = NSAlert()
      alert.messageText = LF(
        "app.anotherBuildScreenshotNote", environment(other.bundleURL) ?? "?")
      alert.runModal()
      exit(0)
    }
    if !running.isEmpty && !CommandLine.arguments.contains("--preview-test") {
      DistributedNotificationCenter.default().postNotificationName(
        captureNotification, object: CommandLine.arguments.contains("--fullscreen") ? "full" : "area", userInfo: nil,
        deliverImmediately: true)
      exit(0)
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    // NSApplication.delegate is a weak reference; the delegate must live for the whole run.
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }
}
