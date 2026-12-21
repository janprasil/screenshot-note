import BridgeWire
import Foundation

/// Command-line actions (`--capture`, `--record`, `--list-folders`) for Raycast and scripts; docs/CLI.md describes them.
/// The same parser runs in the client process and again in the app on the arguments it receives over the CLI socket.
public enum CLICommand: Equatable {
  case capture(full: Bool, request: CaptureRequest)
  case record(request: CaptureRequest, seconds: Int?, immediate: Bool)
  case listFolders

  public enum Parsed: Equatable {
    /// No CLI action: plain launch or one of the developer switches (--onboarding, --design-export…).
    case none
    case command(CLICommand)
    case invalid(String)
  }

  /// Developer and build switches that keep their old meaning; they cannot be combined with a CLI action.
  static let legacySwitches: Set<String> = ["--onboarding", "--preview-test", "--language-check"]
  /// Each action with the options it accepts; the only list of CLI options.
  static let actions: [String: Set<String>] = [
    "--capture": ["--fullscreen", "--folder", "--title", "--note", "--save-now"],
    "--record": ["--seconds", "--immediate", "--folder", "--title", "--note", "--save-now"],
    "--list-folders": [],
  ]
  static let takingValue: Set<String> = ["--folder", "--title", "--note", "--seconds"]
  static let known = actions.values.reduce(Set(actions.keys)) { $0.union($1) }

  /// `arguments` without argv[0]. Unknown, repeated or misplaced options are invalid, never ignored.
  public static func parse(_ arguments: [String]) -> Parsed {
    var options: [String: String?] = [:]
    var legacy = false
    var index = 0
    func value() -> String? {
      index += 1
      return index < arguments.count ? arguments[index] : nil
    }
    while index < arguments.count {
      let argument = arguments[index]
      defer { index += 1 }
      // Added by LaunchServices (-psn_…) or user defaults on the command line (-AppleLanguages '(en)').
      if argument.hasPrefix("-psn_") { continue }
      if argument.hasPrefix("-NS") || argument.hasPrefix("-Apple") {
        index += 1
        continue
      }
      if legacySwitches.contains(argument) || (argument.hasSuffix("-test") && argument.hasPrefix("--")) {
        legacy = true
        continue
      }
      if argument == "--design-export" {
        legacy = true
        // Optional output directory.
        if index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-") { index += 1 }
        continue
      }
      guard known.contains(argument) else { return .invalid("unknown argument: \(argument)") }
      let takesValue = takingValue.contains(argument)
      guard options[argument] == nil else { return .invalid("\(argument) given more than once") }
      if takesValue {
        guard let text = value() else { return .invalid("\(argument) needs a value") }
        options[argument] = text
      } else {
        options[argument] = .some(nil)
      }
    }
    let chosen = actions.keys.sorted().filter { options[$0] != nil }
    guard let action = chosen.first else {
      return options.isEmpty ? .none : .invalid("\(options.keys.sorted()[0]) needs --capture or --record")
    }
    if chosen.count > 1 { return .invalid("use only one of --capture, --record and --list-folders") }
    if legacy { return .invalid("\(action) cannot be combined with developer switches") }
    let allowed = actions[action, default: []].union([action])
    if let extra = options.keys.sorted().first(where: { !allowed.contains($0) }) {
      return .invalid("\(extra) cannot be used with \(action)")
    }
    if action == "--list-folders" { return .command(.listFolders) }
    let text = { (key: String) in options[key].flatMap { $0 } }
    if let folder = text("--folder"), folder.isEmpty || folder.count > 200 { return .invalid("invalid --folder") }
    let request = CaptureRequest(
      folderID: text("--folder"), title: text("--title"), note: text("--note"), saveNow: options["--save-now"] != nil)
    guard request.withinLimits else {
      return .invalid(
        "--title can have at most \(CaptureRequest.titleLimit) characters, --note at most \(CaptureRequest.noteLimit)")
    }
    if action == "--capture" { return .command(.capture(full: options["--fullscreen"] != nil, request: request)) }
    var seconds: Int?
    if let raw = text("--seconds") {
      guard let number = Int(raw), RecordingLimits.lengths.contains(number) else {
        return .invalid(
          "--seconds must be one of \(RecordingLimits.lengths.map(String.init).joined(separator: ", "))")
      }
      seconds = number
    }
    return .command(.record(request: request, seconds: seconds, immediate: options["--immediate"] != nil))
  }

  /// Result sent back over the socket and the matching exit code of the client.
  public enum Outcome: String, CaseIterable {
    case ok, failed, cancelled, busy, unknownFolder, notReady, invalid, unavailable
    public var exitCode: Int32 {
      switch self {
      case .ok: 0
      case .failed: 1
      case .cancelled: 2
      case .busy: 3
      case .unknownFolder: 4
      case .notReady: 5
      case .invalid: 64
      case .unavailable: 69
      }
    }
    var message: String? {
      switch self {
      case .ok: nil
      case .failed: "the screenshot or recording failed"
      case .cancelled: "cancelled"
      case .busy: "\(AppEnvironment.current.appName) is already capturing, recording or choosing a session"
      case .unknownFolder: "the folder no longer exists"
      case .notReady: "\(AppEnvironment.current.appName) is still starting, try again"
      case .invalid: "invalid request"
      case .unavailable: "\(AppEnvironment.current.appName) is not available"
      }
    }
    @MainActor init(_ failure: AppActions.Failure) {
      switch failure {
      case .notReady: self = .notReady
      case .unknownFolder: self = .unknownFolder
      case .busy: self = .busy
      case .cancelled, .recordingCancelled: self = .cancelled
      case .captureFailed, .recordingFailed: self = .failed
      case .textTooLong, .lengthNotAllowed: self = .invalid
      }
    }
  }
}
