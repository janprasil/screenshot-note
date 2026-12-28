import BridgeWire
import CoreGraphics
import Foundation

@testable import ScreenshotNoteKit

private final class FrameStream: @unchecked Sendable {
  private let lock = NSLock()
  private let signal = DispatchSemaphore(value: 0)
  private var frames: [Data] = []
  init(fd: Int32) {
    Thread.detachNewThread { [self] in
      while case .message(let data) = BridgeWire.readFrame(fd, limit: BridgeWire.inputLimit) {
        lock.lock()
        frames.append(data)
        lock.unlock()
        signal.signal()
      }
    }
  }
  func next(_ timeout: TimeInterval = 4) -> [String: Any]? {
    guard signal.wait(timeout: .now() + timeout) == .success else { return nil }
    lock.lock()
    let data = frames.removeFirst()
    lock.unlock()
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }
}

func browserBridgeTests() async throws {
  func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw BrowserBridgeError(message: message) }
  }
  func json(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }
  func blocking<T>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { c in Thread.detachNewThread { c.resume(returning: work()) } }
  }

  // Production keeps the original identifiers and paths; staging and local builds have their own.
  try check(
    AppEnvironment.production.bundleID == "cz.janprasil.screenshotnote"
      && AppEnvironment.production.identifier("bridge") == "cz.janprasil.screenshotnote.bridge"
      && AppEnvironment.production.identifier("capture") == "cz.janprasil.screenshotnote.capture"
      && AppEnvironment.production.identifier("link.v1") == "cz.janprasil.screenshotnote.link.v1",
    "production identifiers changed")
  try check(
    AppEnvironment.production.supportDirectory.lastPathComponent == "Screenshot Note"
      && AppEnvironment.test.supportDirectory.lastPathComponent == "Screenshot Note (Staging)"
      && AppEnvironment.local.supportDirectory.lastPathComponent == "Screenshot Note (Local)", "support directories")
  try check(
    AppEnvironment.test.identifier("bridge") == "cz.janprasil.screenshotnote.staging.bridge"
      && AppEnvironment.local.identifier("bridge") == "cz.janprasil.screenshotnote.local.bridge",
    "per-environment native hosts")
  try check(
    NativeHostRegistration.allowedOrigins(for: .production) == ["chrome-extension://ncpmdpnmhemklklkakeonmkhoclfngjk/"]
      && NativeHostRegistration.allowedOrigins(for: .test) == ["chrome-extension://ilnmfmmadipjopokdokijlfmopeghman/"]
      && NativeHostRegistration.allowedOrigins(for: .local) == ["chrome-extension://bihagocnkaofmhdkjhmdjflddhkkholb/"],
    "per-environment extension IDs (scripts/environments.mjs in the extension repo)")
  // The test host has the app's Info.plist: environment, bundle ID, host and data must match it.
  try check(
    Bundle.main.bundleIdentifier == AppEnvironment.current.bundleID
      && NativeHostRegistration.name == AppEnvironment.current.identifier("bridge")
      && draftRoot.deletingLastPathComponent() == AppEnvironment.current.supportDirectory
      && BridgeWire.defaultSocketPath.hasPrefix(AppEnvironment.current.supportDirectory.path),
    "current environment does not match the bundle (\(AppEnvironment.current))")

  // Framing roundtrip and rejection of an oversized header.
  let pipe = Pipe()
  let readFD = pipe.fileHandleForReading.fileDescriptor
  let writeFD = pipe.fileHandleForWriting.fileDescriptor
  let payload = Data(#"{"type":"hello","text":"Příliš žluťoučký"}"#.utf8)
  let framed = BridgeWire.frame(payload)
  try check(framed.prefix(4) == Data([UInt8(payload.count), 0, 0, 0]), "frame header is not little endian")
  try check(BridgeWire.writeAll(writeFD, framed), "pipe write failed")
  try check(BridgeWire.readFrame(readFD, limit: BridgeWire.inputLimit) == .message(payload), "framing roundtrip failed")
  try check(BridgeWire.writeAll(writeFD, Data([1, 0, 0, 4])), "pipe write failed")
  try check(
    BridgeWire.readFrame(readFD, limit: BridgeWire.inputLimit) == .tooLarge(0x0400_0001),
    "oversized frame was not rejected")

  let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(
    "snb-\(UUID().uuidString.prefix(8))")
  defer { try? FileManager.default.removeItem(at: directory) }
  let socketPath = directory.appendingPathComponent("bridge.sock").path

  // The bridge answers hello by itself without the app.
  let helper = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent(
    NativeHostRegistration.helperName)
  try check(FileManager.default.isExecutableFile(atPath: helper.path), "bridge helper missing at \(helper.path)")
  let process = Process()
  process.executableURL = helper
  process.environment = ProcessInfo.processInfo.environment.merging(["SCREENSHOT_NOTE_BRIDGE_SOCKET": socketPath]) {
    $1
  }
  let stdin = Pipe()
  let stdout = Pipe()
  process.standardInput = stdin
  process.standardOutput = stdout
  try process.run()
  defer { if process.isRunning { process.terminate() } }
  let input = stdin.fileHandleForWriting.fileDescriptor
  let output = FrameStream(fd: stdout.fileHandleForReading.fileDescriptor)
  _ = BridgeWire.writeAll(
    input,
    BridgeWire.frame(json(["type": "hello", "protocol": 1, "extensionVersion": "9.9.9", "browser": "SelfTest/1.0"])))
  var reply = output.next()
  try check(
    reply?["type"] as? String == "hello" && (reply?["app"] as? [String: Any])?["running"] as? Bool == false,
    "offline hello missing: \(String(describing:reply))")

  // The app starts, the bridge connects within 2 s and forwards hello.
  let server = BrowserBridge(socketPath: socketPath)
  try server.start()
  defer { server.stop() }
  var info = stat()
  try check(stat(directory.path, &info) == 0 && info.st_mode & 0o777 == 0o700, "socket directory is not 0700")
  try check(stat(socketPath, &info) == 0 && info.st_mode & 0o777 == 0o600, "socket is not 0600")
  reply = output.next(5)
  try check(
    reply?["type"] as? String == "hello" && (reply?["app"] as? [String: Any])?["running"] as? Bool == true,
    "online hello missing: \(String(describing:reply))")
  try check(
    (reply?["features"] as? [String])?.contains("session") == true,
    "hello does not announce sessions: \(String(describing:reply))")
  try check(
    server.clients.first?.extensionVersion == "9.9.9" && server.clients.first?.browser == "SelfTest/1.0",
    "hello was not recorded")

  // Ping and capture.request in both directions.
  let ping = Task { await server.ping(timeout: 4) }
  reply = await blocking { output.next() }
  try check(reply?["type"] as? String == "ping", "ping not relayed")
  _ = BridgeWire.writeAll(
    input,
    BridgeWire.frame(json(["type": "pong", "id": reply?["id"] as? String ?? "", "protocol": 1, "enabled": true])))
  try check(await ping.value, "pong not relayed")
  let request = Task {
    await server.request(policy: ["includeBodies": false], target: ["windowTitle": "Test"], timeout: 4)
  }
  reply = await blocking { output.next() }
  try check(
    reply?["type"] as? String == "capture.request"
      && (reply?["target"] as? [String: Any])?["windowTitle"] as? String == "Test", "capture.request not relayed")
  _ = BridgeWire.writeAll(
    input,
    BridgeWire.frame(
      json([
        "type": "capture.result", "id": reply?["id"] as? String ?? "",
        "bundle": ["format": "screenshot-note-context", "version": 1],
      ])))
  let bundle = await request.value.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
  try check(bundle?["format"] as? String == "screenshot-note-context", "bundle not returned")
  // Sessions: only changes; after a new hello the open ones are sent again.
  server.setSession("draft", open: true)
  reply = await blocking { output.next() }
  try check(
    reply?["type"] as? String == "session.start" && reply?["session"] as? String == "draft",
    "session.start not sent: \(String(describing:reply))")
  server.setSession("draft", open: true)
  reply = await blocking { output.next(0.5) }
  try check(reply == nil, "repeated session.start sent: \(String(describing:reply))")
  _ = BridgeWire.writeAll(
    input,
    BridgeWire.frame(json(["type": "hello", "protocol": 1, "extensionVersion": "9.9.9", "browser": "SelfTest/1.0"])))
  reply = await blocking { output.next() }
  try check(reply?["type"] as? String == "hello", "hello not answered")
  reply = await blocking { output.next() }
  try check(
    reply?["type"] as? String == "session.start", "open session not re-sent after hello: \(String(describing:reply))")
  server.setSession("draft", open: false)
  reply = await blocking { output.next() }
  try check(
    reply?["type"] as? String == "session.end" && reply?["session"] as? String == "draft",
    "session.end not sent: \(String(describing:reply))")
  try check(server.openSessionIDs.isEmpty, "session still open")
  // The global setting goes in capture.request; with every part off nothing is sent.
  var policy = ContextPolicy()
  try check(
    PendingCaptureContext.start(
      policy: nil, bridge: server, target: { ["windowTitle": "Test"] }) == nil,
    "disabled context started a request")
  reply = await blocking { output.next(0.5) }
  try check(reply == nil, "disabled context sent: \(String(describing:reply))")
  policy.includeConsole = false
  policy.redactHeaders = ["X-Customer", "X-Tenant"]
  var crowded = policy
  crowded.redactHeaders = (0...200).map { "X-\($0)" }
  try check(
    PendingCaptureContext.start(
      policy: crowded, bridge: server, target: { ["windowTitle": "Test"] })
      == nil, "a request that cannot hide everything")
  reply = await blocking { output.next(0.3) }
  try check(reply == nil, "a request that cannot hide everything: \(String(describing:reply))")
  let pending = PendingCaptureContext.start(
    policy: policy, bridge: server, target: { ["windowTitle": "Test"] })
  reply = await blocking { output.next() }
  let sent = reply?["policy"] as? [String: Any]
  try check(
    pending != nil && reply?["type"] as? String == "capture.request" && sent?["includeConsole"] as? Bool == false
      && sent?["includeNetwork"] as? Bool == true && sent?["includeBodies"] as? Bool == false
      && sent?["redactHeaders"] as? [String] == ["X-Customer", "X-Tenant"] && sent?["redactCookies"] as? Bool == true,
    "global policy not sent: \(String(describing:reply))")
  _ = BridgeWire.writeAll(
    input,
    BridgeWire.frame(
      json([
        "type": "capture.result", "id": reply?["id"] as? String ?? "",
        "bundle": ["format": "screenshot-note-context", "version": 1],
      ])))
  let delivered = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
    DispatchQueue.main.async { pending!.wait(upTo: 4) { c.resume(returning: $0 != nil) } }
  }
  try check(delivered, "policy request result not delivered")
  let refused = Task { await server.request(timeout: 4) }
  reply = await blocking { output.next() }
  _ = BridgeWire.writeAll(
    input,
    BridgeWire.frame(
      json(["type": "capture.error", "id": reply?["id"] as? String ?? "", "code": "disabled", "message": "off"])))
  try check(await refused.value == nil, "capture.error did not end the request")

  // A message over 1 MiB to Chrome is dropped, the next one passes.
  server.broadcast(json(["type": "noise", "pad": String(repeating: "x", count: 2 << 20)]))
  let second = Task { await server.ping(timeout: 4) }
  reply = await blocking { output.next() }
  try check(reply?["type"] as? String == "ping", "oversized message for browser was not dropped")
  _ = BridgeWire.writeAll(input, BridgeWire.frame(json(["type": "pong", "id": reply?["id"] as? String ?? ""])))
  try check(await second.value, "second pong not relayed")

  // Fake client: an invalid and an oversized message do not bring the server down.
  guard let fake = BridgeWire.connect(socketPath) else {
    throw BrowserBridgeError(message: "fake client cannot connect")
  }
  defer { close(fake) }
  let fakeOutput = FrameStream(fd: fake)
  _ = BridgeWire.writeAll(fake, BridgeWire.frame(Data("not json".utf8)))
  let oversized = BridgeWire.inputLimit + 1
  _ = await blocking { BridgeWire.writeAll(fake, BridgeWire.frame(Data(count: oversized))) }
  _ = BridgeWire.writeAll(fake, BridgeWire.frame(json(["type": "hello", "protocol": 1, "extensionVersion": "1.0.0"])))
  reply = await blocking { fakeOutput.next() }
  try check(
    reply?["type"] as? String == "hello" && server.clients.count == 2,
    "server did not survive invalid and oversized messages")
  // Element recording (ADR 0007): nothing goes to extensions without the `record` feature.
  try check(
    server.startRecord(target: ["windowTitle": "Test"], policy: ["includeElements": true]) == nil,
    "record.start sent to extensions without the record feature")
  _ = BridgeWire.writeAll(
    fake,
    BridgeWire.frame(
      json(["type": "hello", "protocol": 1, "extensionVersion": "2.0.0", "features": ["session", "record"]])))
  reply = await blocking { fakeOutput.next() }
  try check(
    reply?["type"] as? String == "hello" && server.clients.contains { $0.features == ["session", "record"] },
    "record feature not recorded: \(String(describing:reply))")
  let recordID = server.startRecord(target: ["windowTitle": "Test"], policy: ["includeElements": true])
  reply = await blocking { fakeOutput.next() }
  try check(
    recordID != nil && reply?["type"] as? String == "record.start" && reply?["id"] as? String == recordID
      && reply?["intervalMs"] as? Int == 150
      && (reply?["target"] as? [String: Any])?["windowTitle"] as? String == "Test"
      && (reply?["policy"] as? [String: Any])?["includeElements"] as? Bool == true,
    "record.start: \(String(describing:reply))")
  reply = await blocking { output.next(0.5) }
  try check(reply == nil, "record.start reached an extension without the feature: \(String(describing:reply))")
  // Pages of a video (ADR 0013): only to extensions with the feature; the capture request ends the recording.
  try check(
    server.startPages(target: ["windowTitle": "Test"], policy: [:]) == nil,
    "pages.start sent to extensions without the pages feature")
  _ = BridgeWire.writeAll(
    fake,
    BridgeWire.frame(
      json(["type": "hello", "protocol": 1, "extensionVersion": "3.0.0", "features": ["session", "record", "pages"]])))
  reply = await blocking { fakeOutput.next() }
  try check(
    (reply?["features"] as? [String])?.contains("pages") == true, "hello without pages: \(String(describing: reply))")
  var pagePolicy = ContextPolicy()
  pagePolicy.includeElements = false
  let pageTarget: [String: Any] = ["windowTitle": "Test"]
  try check(
    PendingCaptureContext.startPages(policy: nil, target: pageTarget, bridge: server) == nil
      && PendingCaptureContext.startPages(policy: pagePolicy, target: nil, bridge: server) == nil,
    "pages followed without a context or a browser window")
  let droppedPages = PendingCaptureContext.startPages(policy: pagePolicy, target: pageTarget, bridge: server)
  reply = await blocking { fakeOutput.next() }
  try check(
    droppedPages != nil && reply?["type"] as? String == "pages.start" && reply?["id"] as? String == droppedPages
      && (reply?["target"] as? [String: Any])?["windowTitle"] as? String == "Test"
      && (reply?["policy"] as? [String: Any])?["includeConsole"] as? Bool == true,
    "pages.start: \(String(describing: reply))")
  server.stopPages(droppedPages ?? "")
  server.stopPages(droppedPages ?? "")
  reply = await blocking { fakeOutput.next() }
  try check(
    reply?["type"] as? String == "pages.stop" && reply?["id"] as? String == droppedPages,
    "pages.stop: \(String(describing: reply))")
  let askedPages = server.startPages(target: pageTarget, policy: [:]) ?? ""
  reply = await blocking { fakeOutput.next() }
  try check(reply?["type"] as? String == "pages.start", "a second pages.stop was sent: \(String(describing: reply))")
  let pagesRequest = Task {
    await server.request(pages: .init(id: askedPages, startedAtMs: 1_798_452_000_000, durationMs: 30_000), timeout: 4)
  }
  reply = await blocking { fakeOutput.next() }
  let asked = reply?["recording"] as? [String: Any]
  try check(
    reply?["type"] as? String == "capture.request" && asked?["id"] as? String == askedPages
      && asked?["startedAt"] as? Int64 == 1_798_452_000_000 && asked?["durationMs"] as? Int == 30_000,
    "request with pages: \(String(describing: reply))")
  _ = BridgeWire.writeAll(
    fake,
    BridgeWire.frame(json(["type": "capture.result", "id": reply?["id"] as? String ?? "", "bundle": ["pages": []]])))
  try check(await pagesRequest.value != nil, "bundle with pages not returned")
  server.stopPages(askedPages)
  reply = await blocking { fakeOutput.next(0.3) }
  try check(reply == nil, "pages.stop after the request: \(String(describing: reply))")
  // The older browser of this test got the same request, but nothing about pages.
  reply = await blocking { output.next() }
  try check(reply?["type"] as? String == "capture.request", "older extension: \(String(describing: reply))")
  // record.result and record.error are the extension's golden messages (tests/fixtures/bridge) with this test's id.
  func golden(_ name: String, id: String) throws -> [String: Any] {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("tests/fixtures/bridge/" + name)
    guard var object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
      throw BrowserBridgeError(message: "\(name) is not an object")
    }
    object["id"] = id
    return object
  }
  let stopped = Task { await server.stopRecord(recordID ?? "", timeout: 4) }
  reply = await blocking { fakeOutput.next() }
  try check(reply?["type"] as? String == "record.stop" && reply?["id"] as? String == recordID, "record.stop not sent")
  let recorded = try golden("record-result.json", id: recordID ?? "")
  _ = BridgeWire.writeAll(fake, BridgeWire.frame(json(recorded)))
  let track = await stopped.value?.body as NSDictionary?
  try check(track != nil && track == recorded["track"] as? NSDictionary, "record.result track not returned")
  // record.error right after record.start: record.stop is not sent and there is nothing to wait for.
  let refusedID = server.startRecord(target: [:], policy: [:]) ?? ""
  reply = await blocking { fakeOutput.next() }
  _ = BridgeWire.writeAll(fake, BridgeWire.frame(json(try golden("record-error.json", id: refusedID))))
  try await Task.sleep(nanoseconds: 200_000_000)
  let started = Date()
  try check(
    await server.stopRecord(refusedID, timeout: 4) == nil && Date().timeIntervalSince(started) < 1,
    "record.error did not end the track")
  reply = await blocking { fakeOutput.next(0.3) }
  try check(reply == nil, "record.stop sent after record.error: \(String(describing:reply))")
  // Elements off send nothing, on they send record.start.
  let screen = CGDisplayBounds(CGMainDisplayID())
  let browser = BrowserWindow(
    pid: 0,
    target: [
      "windowBounds": ["x": screen.minX, "y": screen.minY, "width": 800, "height": 600] as [String: CGFloat]
    ])
  policy.includeElements = false
  try check(
    VideoElementRecording.start(
      policy: policy, browser: browser, target: .region, bridge: server) == nil,
    "elements off started a track"
  )
  reply = await blocking { fakeOutput.next(0.3) }
  try check(reply == nil, "elements off sent: \(String(describing:reply))")
  policy.includeElements = true
  let elementTrack = VideoElementRecording.start(policy: policy, browser: browser, target: .region, bridge: server)
  reply = await blocking { fakeOutput.next() }
  try check(
    elementTrack != nil && reply?["type"] as? String == "record.start"
      && (reply?["policy"] as? [String: Any])?["includeElementText"] as? Bool == true
      && (reply?["target"] as? [String: Any])?["windowBounds"] != nil, "element track: \(String(describing:reply))")
  elementTrack?.cancel()
  reply = await blocking { fakeOutput.next() }
  try check(reply?["type"] as? String == "record.stop", "cancelled track not stopped: \(String(describing:reply))")
  // A window recording gets no sidecar in v1: no record.start, so nothing to wait for after it.
  try check(
    VideoElementRecording.start(policy: policy, browser: browser, target: .window, bridge: server) == nil,
    "window recording started a track")
  reply = await blocking { fakeOutput.next(0.3) }
  try check(reply == nil, "window recording sent: \(String(describing:reply))")
  let poster = CGContext(
    data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
  // The browser window of record-result.json (screenX 100, screenY 50, outer 1000 × 800 CSS px) at 100% page zoom
  // on any display: devicePixelRatio is set to the scale of this one (CI runners have 1, a Retina Mac 2).
  let displayScale = browserDisplayScale(CGRect(x: screen.minX, y: screen.minY, width: 10, height: 10)) ?? 2
  func recordResult(id: String) throws -> [String: Any] {
    var object = try golden("record-result.json", id: id)
    guard var track = object["track"] as? [String: Any], var frames = track["frames"] as? [[String: Any]],
      var geometry = frames.first?["geometry"] as? [String: Any]
    else { throw BrowserBridgeError(message: "record-result.json without geometry") }
    geometry["devicePixelRatio"] = Double(displayScale)
    frames[0]["geometry"] = geometry
    track["frames"] = frames
    object["track"] = track
    return object
  }
  func browserWindow(x: CGFloat) -> BrowserWindow {
    BrowserWindow(
      pid: 0,
      target: [
        "windowBounds": [
          "x": x, "y": 50, "width": 1000, "height": 800,
        ] as [String: CGFloat]
      ])
  }
  // The track of another browser window (a second browser or profile answering first) is not taken, like capture.result.
  for (page, keeps) in [(browserWindow(x: 100), true), (browserWindow(x: 400), false)] {
    guard let track = VideoElementRecording.start(policy: policy, browser: page, target: .region, bridge: server)
    else { throw BrowserBridgeError(message: "track not started") }
    reply = await blocking { fakeOutput.next() }
    let id = reply?["id"] as? String ?? ""
    let recorded = RecordingResult(
      video: URL(fileURLWithPath: "/nonexistent.mp4"), durationMs: 4000, width: Int(screen.width),
      height: Int(screen.height), poster: poster, frames: [], region: screen, firstFrame: hostSeconds())
    let delivered = Task {
      await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
        DispatchQueue.main.async { track.finish(recorded) { c.resume(returning: $0) } }
      }
    }
    reply = await blocking { fakeOutput.next() }
    try check(reply?["type"] as? String == "record.stop", "record.stop: \(String(describing:reply))")
    _ = BridgeWire.writeAll(fake, BridgeWire.frame(json(try recordResult(id: id))))
    let sidecar = await delivered.value
    try check((sidecar != nil) == keeps, "window taken \(keeps): sidecar \(sidecar?.count ?? -1)")
  }

  // A track just under the limit through the helper: JSONSerialization would write its decimals 1.07-2.5 times longer
  // (123.4 as 123.40000000000001), so only the received size may count. It is long enough to outlast the 2 s wait on a slow Mac.
  _ = BridgeWire.writeAll(
    input,
    BridgeWire.frame(
      json([
        "type": "hello", "protocol": 1, "extensionVersion": "9.9.9", "browser": "SelfTest/1.0", "features": ["record"],
      ])))
  reply = await blocking { output.next() }
  try check(reply?["type"] as? String == "hello", "record hello not answered")
  guard
    let heavy = VideoElementRecording.start(
      policy: policy, browser: browserWindow(x: 100), target: .region, bridge: server)
  else { throw BrowserBridgeError(message: "long track not started") }
  reply = await blocking { output.next() }
  let heavyID = reply?["id"] as? String ?? ""
  let sample = try recordResult(id: heavyID)["track"] as? [String: Any] ?? [:]
  let firstFrame = String(
    decoding: json((sample["frames"] as? [[String: Any]])?.first ?? [:]), as: UTF8.self)
  let elementKeys = (1...100).map { "e\($0)" }
  let elementList = elementKeys.map { #""\#($0)":{"selector":"p","tag":"p","segment":0}"# }.joined(separator: ",")
  var message = Data(
    (#"{"type":"record.result","id":"\#(heavyID)","track":{"format":"screenshot-note-track","version":1,"intervalMs":150,"#
      + #""trimmed":{"frames":0,"elements":0},"elements":{\#(elementList)},"frames":[\#(firstFrame)"#).utf8)
  var at = 0
  while message.count < VideoElementLimits.trackBytes - 8192 {
    at += 1
    let y = Double(at % 500) + 0.4
    let rects = elementKeys.map { #""\#($0)":[123.4,\#(y),90.1,20.3]"# }.joined(separator: ",")
    message.append(Data(#",{"t":\#(at),"segment":0,"rects":{\#(rects)}}"#.utf8))
  }
  message.append(Data("]}}".utf8))
  let long = RecordingResult(
    video: URL(fileURLWithPath: "/nonexistent.mp4"), durationMs: 600_000, width: Int(screen.width),
    height: Int(screen.height), poster: poster, frames: [], region: screen, firstFrame: hostSeconds())
  let kept = Task {
    await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
      DispatchQueue.main.async { heavy.finish(long) { c.resume(returning: $0) } }
    }
  }
  reply = await blocking { output.next() }
  try check(reply?["type"] as? String == "record.stop", "long record.stop: \(String(describing:reply))")
  let heavyMessage = message
  let stopSent = Date()
  _ = await blocking { BridgeWire.writeAll(input, BridgeWire.frame(heavyMessage)) }
  let longSidecar = await kept.value
  let took = Date().timeIntervalSince(stopSent)
  try check(
    longSidecar != nil,
    "a \(heavyMessage.count) B track under the limit was dropped after \(String(format: "%.1f", took)) s")
  // Nothing comes: the wait stays at 2 s.
  guard
    let silent = VideoElementRecording.start(
      policy: policy, browser: browserWindow(x: 100), target: .region, bridge: server)
  else { throw BrowserBridgeError(message: "silent track not started") }
  let silentSince = Date()
  let nothing = await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
    DispatchQueue.main.async { silent.finish(long) { c.resume(returning: $0) } }
  }
  let silence = Date().timeIntervalSince(silentSince)
  try check(nothing == nil && silence < 2.5, "waited \(silence) s for a track that did not come")
  _ = await blocking { (output.next(), output.next()) }
  print(
    "PASS: an element track up to 32 MiB of received data becomes a sidecar without the 2 s wait growing for a browser that does not answer"
  )

  // Chrome closes stdin, the bridge exits.
  try stdin.fileHandleForWriting.close()
  let exited = await blocking {
    for _ in 0..<40 {
      if !process.isRunning { return true }
      Thread.sleep(forTimeInterval: 0.05)
    }
    return false
  }
  try check(exited && process.terminationStatus == 0, "bridge did not exit after stdin closed")
  server.stop()
  try check(!FileManager.default.fileExists(atPath: socketPath), "socket not removed on stop")

  // The host is registered only in browsers that exist.
  let home = directory.appendingPathComponent("home")
  for browser in ["Google/Chrome", "Arc/User Data"] {
    try FileManager.default.createDirectory(
      at: home.appendingPathComponent("Library/Application Support/" + browser), withIntermediateDirectories: true)
  }
  let installed = try NativeHostRegistration.install(
    home: home, helper: URL(fileURLWithPath: "/Applications/Old.app/Contents/MacOS/screenshot-note-bridge"))
  try check(installed.count == 2, "manifest written to \(installed.count) browsers")
  let moved = URL(fileURLWithPath: "/Applications/Screenshot Note.app/Contents/MacOS/screenshot-note-bridge")
  try NativeHostRegistration.install(home: home, helper: moved)
  let written = (try JSONSerialization.jsonObject(with: Data(contentsOf: installed[0]))) as? [String: Any]
  try check(
    written?["path"] as? String == moved.path && written?["type"] as? String == "stdio", "manifest path not refreshed")
  try check(
    written?["allowed_origins"] as? [String] == NativeHostRegistration.allowedOrigins, "allowed_origins mismatch")
  let foreign = installed[1]
  let devHost = Data(#"{"path":"/dev/run-host.sh"}"#.utf8)
  try devHost.write(to: foreign)
  try NativeHostRegistration.install(home: home, helper: moved, replaceForeign: false)
  try check((try? Data(contentsOf: foreign)) == devHost, "startup refresh replaced the development host")
  try check(NativeHostRegistration.uninstall(home: home).count == 1, "uninstall removed wrong files")
  try check(
    !FileManager.default.fileExists(atPath: installed[0].path) && FileManager.default.fileExists(atPath: foreign.path),
    "uninstall touched the development host")
  print("Browser bridge self-test passed")
}
