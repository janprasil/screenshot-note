import AppKit
import BridgeWire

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

    let arguments = Array(CommandLine.arguments.dropFirst())
    let parsed = CLICommand.parse(arguments)
    if case .invalid(let message) = parsed { exit(CLIClient.fail(.invalid, message)) }
    // Before the instance check: prints JSON and exits, never starts the app.
    if parsed == .command(.listFolders) { exit(CLIClient.listFolders()) }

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
      if parsed != .none {
        exit(CLIClient.fail(.unavailable, "another build is running: \(environment(other.bundleURL) ?? "?")"))
      }
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.accessory)
      NSApp.activate(ignoringOtherApps: true)
      let alert = NSAlert()
      alert.messageText = LF(
        "app.anotherBuildScreenshotNote", environment(other.bundleURL) ?? "?")
      alert.runModal()
      exit(0)
    }
    // A CLI action started outside LaunchServices (Raycast, a shell) only forwards it: capturing in this process would
    // make macOS ask for screen recording permission for the parent app. LaunchServices starts apps from launchd with
    // their own XPC service name; a child of Raycast or a shell inherits its parent's, also when orphaned.
    let launchServices =
      getppid() == 1
      && ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"]?.hasPrefix(
        "application.\(AppEnvironment.current.bundleID).") == true
    if case .command = parsed, !running.isEmpty || !launchServices {
      exit(CLIClient.run(arguments, launch: running.isEmpty))
    }
    // Any other second launch captures an area, as before.
    if !running.isEmpty && !CommandLine.arguments.contains("--preview-test") {
      exit(CLIClient.run(["--capture"], launch: false))
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    // NSApplication.delegate is a weak reference; the delegate must live for the whole run.
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }
}
