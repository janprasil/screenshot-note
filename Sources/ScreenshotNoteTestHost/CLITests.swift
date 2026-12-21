import BridgeWire
import Foundation

@testable import ScreenshotNoteKit

/// CLI parser (valid combinations, invalid values, unknown and old switches) and the private socket round trip.
func cliTests() {
  let parse = CLICommand.parse
  // Plain launch and old developer switches are not CLI actions.
  for old in [
    [], ["--onboarding"], ["--preview-test"], ["--design-export"], ["--design-export", "/tmp/x"], ["--language-check"],
    ["-AppleLanguages", "(en)", "--language-check"], ["-psn_0_12345"], ["-NSDocumentRevisionsDebugMode", "YES"],
  ] {
    assert(parse(old) == .none, "\(old)")
  }
  assert(parse(["--capture"]) == .command(.capture(full: false, request: CaptureRequest())))
  assert(parse(["--capture", "--fullscreen"]) == .command(.capture(full: true, request: CaptureRequest())))
  assert(
    parse(["--capture", "--folder", "f1", "--title", "  Bug ", "--note", "a; rm -rf ~", "--save-now"])
      == .command(
        .capture(
          full: false, request: CaptureRequest(folderID: "f1", title: "Bug", note: "a; rm -rf ~", saveNow: true))))
  assert(
    parse(["--record", "--seconds", "30", "--immediate", "--title", "T"])
      == .command(.record(request: CaptureRequest(title: "T"), seconds: 30, immediate: true)))
  assert(parse(["--record"]) == .command(.record(request: CaptureRequest(), seconds: nil, immediate: false)))
  assert(parse(["--list-folders"]) == .command(.listFolders))
  // A title that starts with a dash is still a value.
  assert(
    parse(["--capture", "--title", "--save-now"])
      == .command(.capture(full: false, request: CaptureRequest(title: "--save-now"))))
  for length in RecordingLimits.lengths {
    assert(parse(["--record", "--seconds", String(length)]) != .none)
  }
  let invalid: [[String]] = [
    ["--list-folder"], ["--capture", "--unknown"], ["capture"], ["--fullscreen"], ["--save-now"],
    ["--capture", "--record"], ["--capture", "--list-folders"], ["--list-folders", "--title", "x"],
    ["--capture", "--seconds", "10"], ["--capture", "--immediate"], ["--record", "--fullscreen"],
    ["--record", "--seconds", "7"], ["--record", "--seconds", "0"], ["--record", "--seconds", "abc"],
    ["--record", "--seconds", "601"], ["--record", "--seconds"], ["--capture", "--folder"],
    ["--capture", "--folder", ""], ["--capture", "--title", "a", "--title", "b"], ["--capture", "--onboarding"],
    ["--design-export", "--capture"], ["--capture", "--title", String(repeating: "x", count: 201)],
    ["--capture", "--note", String(repeating: "x", count: 4001)],
  ]
  for arguments in invalid {
    guard case .invalid = parse(arguments) else {
      assertionFailure("accepted \(arguments)")
      continue
    }
  }
  // Limits count characters after trimming.
  assert(parse(["--capture", "--title", String(repeating: "é", count: 200) + "   "]) != .none)
  assert(CaptureRequest(note: String(repeating: "x", count: 4000)).withinLimits)
  assert(!CaptureRequest(title: String(repeating: "x", count: 201)).withinLimits)
  assert(CLICommand.Outcome.allCases.map(\.exitCode) == [0, 1, 2, 3, 4, 5, 64, 69])
  // What the app answers for each AppActions failure.
  MainActor.assumeIsolated {
    let mapped: [(AppActions.Failure, CLICommand.Outcome)] = [
      (.notReady, .notReady), (.unknownFolder, .unknownFolder), (.busy, .busy), (.cancelled, .cancelled),
      (.recordingCancelled, .cancelled), (.captureFailed, .failed), (.recordingFailed, .failed),
      (.textTooLong, .invalid), (.lengthNotAllowed, .invalid),
    ]
    for (failure, outcome) in mapped { assert(CLICommand.Outcome(failure) == outcome, "\(failure)") }
  }
  print("PASS: CLI parser accepts valid actions and old switches, refuses unknown, repeated and invalid arguments")

  // Request shape: only the exact keys and version, string arguments.
  assert(CLIChannel.arguments(CLIChannel.request(["--capture"])!) == ["--capture"])
  for bad in [
    #"{"type":"cli","v":2,"args":[]}"#, #"{"type":"cli","v":1,"args":[1]}"#,
    #"{"type":"cli","v":1,"args":[],"title":"x"}"#, #"{"type":"capture","v":1,"args":[]}"#, "[]",
  ] {
    assert(CLIChannel.arguments(Data(bad.utf8)) == nil, bad)
  }

  // Trimmed text within limits but a raw request over the frame limit is refused before sending, not left unanswered.
  assert(CLIChannel.request(["--capture", "--note", String(repeating: " ", count: 70_000) + "x"]) == nil)

  let directory = fm.temporaryDirectory.appendingPathComponent("sn-cli-" + UUID().uuidString.prefix(8))
  defer { try? fm.removeItem(at: directory) }
  let path = directory.appendingPathComponent("cli.sock").path
  let cancelled = DispatchSemaphore(value: 0)
  let server = CLIServer(path: path) { arguments in
    if arguments == ["--wait"] {
      // Waits until the client disconnects.
      while !Task.isCancelled { try? await Task.sleep(nanoseconds: 20_000_000) }
      cancelled.signal()
      return ["result": "cancelled"]
    }
    return ["result": "ok", "args": arguments]
  }
  do { try server.start() } catch { fatalError("CLI server: \(error)") }
  defer { server.stop() }
  var mode = stat()
  assert(lstat(path, &mode) == 0 && mode.st_mode & 0o777 == 0o600)
  assert(lstat(directory.path, &mode) == 0 && mode.st_mode & 0o777 == 0o700)
  // A second instance does not take over a live socket.
  assert((try? CLIServer(path: path) { _ in [:] }.start()) == nil)

  func exchange(_ payload: Data) -> [String: Any]? {
    guard let fd = BridgeWire.connect(path) else { return nil }
    defer { close(fd) }
    let frame = BridgeWire.frame(payload)
    _ = frame.withUnsafeBytes { write(fd, $0.baseAddress, frame.count) }
    guard case .message(let data) = BridgeWire.readFrame(fd, limit: 1 << 20) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }
  let note = "tajné; $(whoami) \"x\""
  let echoed = exchange(CLIChannel.request(["--capture", "--note", note])!)
  assert(echoed?["result"] as? String == "ok" && echoed?["args"] as? [String] == ["--capture", "--note", note])
  assert(exchange(Data(#"{"type":"cli","v":1,"args":[],"x":1}"#.utf8))?["result"] as? String == "invalid")
  // An oversized request gets no answer and the connection closes.
  assert(exchange(Data(repeating: 0x20, count: CLIChannel.requestLimit + 1)) == nil)

  // A client that gives up cancels the pending action.
  if let fd = BridgeWire.connect(path) {
    let frame = BridgeWire.frame(CLIChannel.request(["--wait"])!)
    _ = frame.withUnsafeBytes { write(fd, $0.baseAddress, frame.count) }
    Thread.sleep(forTimeInterval: 0.2)
    close(fd)
    assert(cancelled.wait(timeout: .now() + 5) == .success, "disconnect did not cancel")
  } else {
    assertionFailure("connect failed")
  }
  // A client that sends its request a byte at a time does not hold a slot past the request deadline.
  let slow = CLIServer(path: directory.appendingPathComponent("slow.sock").path, requestTimeout: 0.5) { _ in [:] }
  do { try slow.start() } catch { fatalError("CLI server: \(error)") }
  if let fd = BridgeWire.connect(slow.path) {
    let started = Date()
    // Announces 100 bytes, then sends them one by one.
    var closed = write(fd, [UInt8(100), 0, 0, 0], 4) != 4
    var space = UInt8(0x20)
    while !closed && Date().timeIntervalSince(started) < 3 {
      closed = write(fd, &space, 1) < 0
      Thread.sleep(forTimeInterval: 0.2)
    }
    assert(closed && Date().timeIntervalSince(started) < 1.5, "slow client kept the connection")
    close(fd)
  }
  slow.stop()
  // Still serving after all of the above.
  assert(exchange(CLIChannel.request(["--list-folders"])!)?["result"] as? String == "ok")
  server.stop()
  assert(lstat(path, &mode) != 0, "socket left behind")
  print("PASS: CLI socket is private, answers one request, refuses bad requests and cancels on disconnect")
}
