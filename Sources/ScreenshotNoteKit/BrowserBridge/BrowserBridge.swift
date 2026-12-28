import BridgeWire
import Foundation

// Socket server for screenshot-note-bridge. Each connected browser is one client.
struct BrowserClientInfo {
  let id: Int
  let connectedAt: Date
  var extensionVersion: String?
  var browser: String?
  var protocolVersion: Int?
  var helloAt: Date?
  var lastSeen: Date
  /// Optional capabilities from the extension's hello (`session`, `record`, `pages`); older extensions send none.
  var features: [String] = []
}

struct BrowserBridgeError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

/// Parsed answer of the extension; `bytes` is the size of the received message. The object is handed over as it is:
/// JSONSerialization writes decimals up to 2.5 times longer (123.4 as 123.40000000000001) and takes long on a big track.
struct BridgeReply: @unchecked Sendable {
  let body: [String: Any]
  let bytes: Int
}

/// Page recording started with `BrowserBridge.startPages` and the video it belongs to.
struct PageRecordingRequest {
  let id: String
  /// First video frame, epoch ms; the same as `started_at_ms` of the video.
  let startedAtMs: Int64
  let durationMs: Int
}

final class BrowserBridge: @unchecked Sendable {
  static let shared = BrowserBridge(socketPath: BridgeWire.defaultSocketPath)
  static let maxClients = 16
  let socketPath: String
  private let lock = NSLock()
  private let queue = DispatchQueue(label: AppEnvironment.current.identifier("browser-bridge"))
  private var listener: DispatchSourceRead?
  private var connections: [Int: Connection] = [:]
  private var nextID = 1
  private var pending: [String: Pending] = [:]
  private var socketInode: ino_t?
  // Open sessions for the extension's "only during a session" mode; a new connection gets them after hello.
  private var openSessions: Set<String> = []
  // Element and page recordings (record.start and pages.start id) and the clients still recording them; record.error removes a client.
  private var recordings: [String: Set<Int>] = [:]
  init(socketPath: String) { self.socketPath = socketPath }

  private final class Connection: @unchecked Sendable {
    let fd: Int32
    var info: BrowserClientInfo
    /// A message is being read or handled; guarded by the bridge's lock.
    var receiving = false
    private let writeLock = NSLock()
    private var closed = false
    init(fd: Int32, id: Int) {
      self.fd = fd
      let now = Date()
      info = BrowserClientInfo(id: id, connectedAt: now, lastSeen: now)
    }
    // After closing, the fd is not used again, even if the system gives it to a new client.
    func send(_ payload: Data) {
      writeLock.lock()
      defer { writeLock.unlock() }
      if !closed && !BridgeWire.writeAll(fd, BridgeWire.frame(payload)) { shutdown(fd, SHUT_RDWR) }
    }
    func disconnect() {
      writeLock.lock()
      if !closed { shutdown(fd, SHUT_RDWR) }
      writeLock.unlock()
    }
    func close() {
      writeLock.lock()
      if !closed {
        closed = true
        Darwin.close(fd)
      }
      writeLock.unlock()
    }
  }
  private final class Pending {
    var waiting: Set<Int>
    let accept: (([String: Any]) -> Bool)?
    let finish: (BridgeReply?) -> Void
    init(_ waiting: Set<Int>, _ accept: (([String: Any]) -> Bool)?, _ finish: @escaping (BridgeReply?) -> Void) {
      self.waiting = waiting
      self.accept = accept
      self.finish = finish
    }
  }

  var isRunning: Bool {
    lock.lock()
    defer { lock.unlock() }
    return listener != nil
  }
  var clients: [BrowserClientInfo] {
    lock.lock()
    defer { lock.unlock() }
    return connections.values.map(\.info).sorted { $0.id < $1.id }
  }

  func start() throws {
    lock.lock()
    defer { lock.unlock() }
    guard listener == nil else { return }
    let directory = (socketPath as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(
      atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    chmod(directory, 0o700)
    // Delete a stale socket left after a crash; leave other file types alone.
    var existing = stat()
    if lstat(socketPath, &existing) == 0 {
      guard existing.st_mode & S_IFMT == S_IFSOCK else {
        throw BrowserBridgeError(message: "\(socketPath) exists and is not a socket")
      }
      if let live = BridgeWire.connect(socketPath) {
        close(live)
        throw BrowserBridgeError(message: "\(socketPath) is used by another running instance")
      }
      unlink(socketPath)
    }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw BrowserBridgeError(message: "socket: \(String(cString:strerror(errno)))") }
    guard BridgeWire.withAddress(socketPath, { bind(fd, $0, $1) }) == 0 else {
      let reason = String(cString: strerror(errno))
      close(fd)
      throw BrowserBridgeError(message: "bind \(socketPath): \(reason)")
    }
    chmod(socketPath, 0o600)
    guard listen(fd, 8) == 0 else {
      close(fd)
      unlink(socketPath)
      throw BrowserBridgeError(message: "listen: \(String(cString:strerror(errno)))")
    }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler { [weak self] in self?.acceptClients(fd) }
    source.setCancelHandler { close(fd) }
    source.resume()
    listener = source
    var created = stat()
    if lstat(socketPath, &created) == 0 { socketInode = created.st_ino }
    NSLog("Browser bridge listening on %@", socketPath)
  }

  func stop() {
    lock.lock()
    guard let source = listener else {
      lock.unlock()
      return
    }
    source.cancel()
    listener = nil
    let all = Array(connections.values)
    connections = [:]
    let waiting = Array(pending.values)
    pending = [:]
    lock.unlock()
    for connection in all { connection.disconnect() }
    for item in waiting { item.finish(nil) }
    // Do not delete someone else's socket (another instance).
    var current = stat()
    if let inode = socketInode, lstat(socketPath, &current) == 0, current.st_ino == inode { unlink(socketPath) }
    socketInode = nil
  }

  private func acceptClients(_ listenFD: Int32) {
    while true {
      let fd = accept(listenFD, nil, nil)
      if fd < 0 {
        if errno == EINTR { continue }
        // When fds run out, the connection stays queued and the source sleeps for a while.
        lock.lock()
        let source = listener
        lock.unlock()
        if errno != EAGAIN && errno != EWOULDBLOCK, let source {
          NSLog("Browser bridge accept: %s", strerror(errno))
          source.suspend()
          queue.asyncAfter(deadline: .now() + 1) { source.resume() }
        }
        return
      }
      _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
      BridgeWire.noSigPipe(fd)
      BridgeWire.sendTimeout(fd)
      // Same-user processes only.
      var uid = uid_t(0)
      var gid = gid_t(0)
      guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
        close(fd)
        continue
      }
      lock.lock()
      guard connections.count < Self.maxClients else {
        lock.unlock()
        close(fd)
        NSLog("Browser bridge: too many clients")
        continue
      }
      let connection = Connection(fd: fd, id: nextID)
      nextID += 1
      connections[connection.info.id] = connection
      lock.unlock()
      Thread.detachNewThread { [weak self] in self?.read(connection) }
    }
  }

  private func read(_ connection: Connection) {
    func receiving(_ value: Bool) {
      lock.lock()
      connection.receiving = value
      lock.unlock()
    }
    loop: while true {
      defer { receiving(false) }
      switch BridgeWire.readFrame(connection.fd, limit: BridgeWire.inputLimit, started: { receiving(true) }) {
      case .message(let data): handle(data, from: connection)
      case .tooLarge(let length):
        NSLog("Browser bridge: message too large (%ld B), dropped", length)
        if !BridgeWire.skip(connection.fd, length) { break loop }
      case .end: break loop
      }
    }
    // A disconnected client will not answer; its pending requests close right away.
    lock.lock()
    connections[connection.info.id] = nil
    let waiting = pending.filter { $0.value.waiting.contains(connection.info.id) }.map(\.key)
    for id in recordings.keys { recordings[id]?.remove(connection.info.id) }
    lock.unlock()
    for id in waiting { fail(id, client: connection.info.id) }
    connection.close()
  }

  private func handle(_ data: Data, from connection: Connection) {
    guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let type = message["type"] as? String
    else {
      NSLog("Browser bridge: invalid message dropped")
      return
    }
    lock.lock()
    connection.info.lastSeen = Date()
    lock.unlock()
    let id = message["id"] as? String
    switch type {
    case "hello":
      lock.lock()
      connection.info.extensionVersion = message["extensionVersion"] as? String
      connection.info.browser = message["browser"] as? String
      connection.info.protocolVersion = message["protocol"] as? Int
      connection.info.helloAt = Date()
      connection.info.features = (message["features"] as? [String]) ?? []
      let info = connection.info
      lock.unlock()
      NSLog(
        "Browser bridge hello: extension %@, protocol %ld, %@", info.extensionVersion ?? "?", info.protocolVersion ?? 0,
        info.browser ?? "?")
      let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
      if let reply = try? JSONSerialization.data(
        withJSONObject: [
          "type": "hello", "protocol": BridgeWire.protocolVersion, "app": ["version": version, "running": true],
          "features": ["session", "record", "pages"],
        ] as [String: Any])
      {
        connection.send(reply)
      }
      // Hello in the extension ends all sessions, so the open ones are sent again right after it.
      // Under the lock, so a concurrent setSession is not overtaken by a stale session.start.
      lock.lock()
      for id in openSessions.sorted() {
        if let message = BridgeWire.sessionMessage(id, open: true) { connection.send(message) }
      }
      lock.unlock()
    case "pong": if let id { resolve(id, BridgeReply(body: [:], bytes: data.count)) }
    case "capture.result", "record.result":
      guard let id else { return }
      // A reply the caller does not accept (another window) counts as this client's refusal.
      lock.lock()
      let accept = pending[id]?.accept
      lock.unlock()
      if let body = message[type == "capture.result" ? "bundle" : "track"] as? [String: Any], accept?(body) ?? true {
        resolve(id, BridgeReply(body: body, bytes: data.count))
      } else {
        fail(id, client: connection.info.id)
      }
    case "capture.error", "record.error":
      NSLog("Browser bridge: %@ %@", type, message["code"] as? String ?? "?")
      guard let id else { return }
      // record.error may come right after record.start; that client is then not asked at record.stop.
      lock.lock()
      recordings[id]?.remove(connection.info.id)
      lock.unlock()
      fail(id, client: connection.info.id)
    default: NSLog("Browser bridge: unknown message %@", type)
    }
  }

  private func resolve(_ id: String, _ reply: BridgeReply?) {
    lock.lock()
    let item = pending.removeValue(forKey: id)
    lock.unlock()
    item?.finish(reply)
  }
  // A request ends without a result once all addressed clients refuse.
  private func fail(_ id: String, client: Int) {
    lock.lock()
    guard let item = pending[id] else {
      lock.unlock()
      return
    }
    item.waiting.remove(client)
    if !item.waiting.isEmpty {
      lock.unlock()
      return
    }
    pending[id] = nil
    lock.unlock()
    item.finish(nil)
  }

  /// Ends the wait at the deadline; a reply already on its way gets up to `grace` seconds more.
  private func expire(_ id: String, after timeout: TimeInterval, grace: TimeInterval) {
    queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
      guard let self else { return }
      self.lock.lock()
      let arriving = self.pending[id]?.waiting.contains { self.connections[$0]?.receiving == true } ?? false
      self.lock.unlock()
      if arriving && grace > 0 { self.expire(id, after: 0.1, grace: grace - 0.1) } else { self.resolve(id, nil) }
    }
  }
  private func ask(
    _ message: [String: Any], timeout: TimeInterval, id: String = UUID().uuidString, only clients: Set<Int>? = nil,
    grace: TimeInterval = 0, accept: (([String: Any]) -> Bool)? = nil
  ) async -> BridgeReply? {
    var message = message
    message["id"] = id
    guard let payload = try? JSONSerialization.data(withJSONObject: message) else { return nil }
    return await withCheckedContinuation { (continuation: CheckedContinuation<BridgeReply?, Never>) in
      lock.lock()
      let targets = connections.values.filter {
        $0.info.helloAt != nil && $0.info.protocolVersion == BridgeWire.protocolVersion
          && clients?.contains($0.info.id) != false
      }
      guard !targets.isEmpty else {
        lock.unlock()
        continuation.resume(returning: nil)
        return
      }
      pending[id] = Pending(Set(targets.map(\.info.id)), accept) { continuation.resume(returning: $0) }
      lock.unlock()
      // The deadline runs from the start and writes happen off the caller's thread.
      expire(id, after: timeout, grace: grace)
      for target in targets { DispatchQueue.global(qos: .userInitiated).async { target.send(payload) } }
    }
  }

  /// Session start or end for the extension. Sent only on change, synchronously, so it precedes the following capture.request.
  /// The write runs under the lock (messages are small), so the start/end order holds even against the resend after hello.
  func setSession(_ id: String, open: Bool) {
    lock.lock()
    defer { lock.unlock() }
    guard open ? openSessions.insert(id).inserted : openSessions.remove(id) != nil,
      let message = BridgeWire.sessionMessage(id, open: open)
    else { return }
    for target in connections.values where target.info.helloAt != nil { target.send(message) }
  }
  /// Self-test only.
  var openSessionIDs: Set<String> {
    lock.lock()
    defer { lock.unlock() }
    return openSessions
  }

  /// True when at least one browser answers the ping.
  func ping(timeout: TimeInterval = 1) async -> Bool { await ask(["type": "ping"], timeout: timeout) != nil }

  /// Asks the connected browsers for context. Returns the bundle JSON from the first reply received, or nil.
  /// `pages`: the page recording the bundle should cover; the browsers end it with this request.
  func request(
    policy: [String: Any]? = nil, target: [String: Any]? = nil, pages: PageRecordingRequest? = nil,
    timeout: TimeInterval = 1, grace: TimeInterval = 0, accept: (([String: Any]) -> Bool)? = nil
  ) async -> Data? {
    var message: [String: Any] = ["type": "capture.request"]
    if let policy { message["policy"] = policy }
    if let target { message["target"] = target }
    if let pages {
      _ = takeRecording(pages.id)
      message["recording"] =
        [
          "id": pages.id, "startedAt": pages.startedAtMs, "durationMs": pages.durationMs,
        ] as [String: Any]
    }
    return await ask(message, timeout: timeout, grace: grace, accept: accept).flatMap {
      try? JSONSerialization.data(withJSONObject: $0.body)
    }
  }

  /// Starts the element track (ADR 0007) in every browser whose extension announced `record`; nil when none did,
  /// so older extensions get nothing. The id is used again for `stopRecord`.
  func startRecord(target: [String: Any], policy: [String: Any], intervalMs: Int = 150) -> String? {
    startRecording(
      "record", ["target": target, "policy": policy, "intervalMs": intervalMs])
  }
  /// Starts following the pages seen in the window (ADR 0013) in every browser whose extension announced `pages`; nil when
  /// none did. The recording ends with `request(pages:)` or `stopPages`.
  func startPages(target: [String: Any], policy: [String: Any]) -> String? {
    startRecording("pages", ["target": target, "policy": policy])
  }
  /// Drops a page recording nobody will ask for; there is no reply.
  func stopPages(_ id: String) {
    guard let message = try? JSONSerialization.data(withJSONObject: ["type": "pages.stop", "id": id]) else { return }
    lock.lock()
    defer { lock.unlock() }
    for client in recordings.removeValue(forKey: id) ?? [] { connections[client]?.send(message) }
  }
  /// Sends `<feature>.start` to the browsers that announced the feature.
  private func startRecording(_ feature: String, _ values: [String: Any]) -> String? {
    let id = UUID().uuidString
    guard
      let message = try? JSONSerialization.data(
        withJSONObject: values.merging(["type": feature + ".start", "id": id]) { a, _ in a })
    else { return nil }
    lock.lock()
    defer { lock.unlock() }
    let targets = connections.values.filter {
      $0.info.helloAt != nil && $0.info.protocolVersion == BridgeWire.protocolVersion
        && $0.info.features.contains(feature)
    }
    guard !targets.isEmpty else { return nil }
    recordings[id] = Set(targets.map(\.info.id))
    // Small message, written under the lock like session.start, so record.stop cannot overtake it.
    for target in targets { target.send(message) }
    return id
  }
  private func takeRecording(_ id: String) -> Set<Int> {
    lock.lock()
    defer { lock.unlock() }
    return recordings.removeValue(forKey: id) ?? []
  }
  /// Stops the element track and returns the track of the first accepted `record.result`, or nil (error, timeout,
  /// disconnect). `accept` refuses a track from another window, as for `request`. A long track that is already arriving
  /// at the deadline gets up to 3 s more; a browser that sends nothing does not prolong the wait.
  func stopRecord(_ id: String, timeout: TimeInterval = 2, accept: (([String: Any]) -> Bool)? = nil) async
    -> BridgeReply?
  {
    let clients = takeRecording(id)
    guard !clients.isEmpty else { return nil }
    return await ask(["type": "record.stop"], timeout: timeout, id: id, only: clients, grace: 3, accept: accept)
  }

  // Self-test only.
  func broadcast(_ payload: Data) {
    lock.lock()
    let all = Array(connections.values)
    lock.unlock()
    for connection in all { connection.send(payload) }
  }
}

// Native Messaging host registration in Chromium-based browsers.
enum NativeHostRegistration {
  /// Each environment has its own host; the Store extension talks only to the production one.
  static let name = AppEnvironment.current.identifier("bridge")
  static let enabledKey = "browserBridgeEnabled"
  static let allowedOrigins = allowedOrigins(for: AppEnvironment.current)
  /// Each environment allows only its own extension build (dist/, dist-staging/, dist-local/), so all three can be in Chrome.
  /// The IDs must match `scripts/environments.mjs` in the extension repo.
  static func allowedOrigins(for environment: AppEnvironment) -> [String] {
    switch environment {
    case .production: return ["chrome-extension://ncpmdpnmhemklklkakeonmkhoclfngjk/"]
    case .test: return ["chrome-extension://ilnmfmmadipjopokdokijlfmopeghman/"]
    case .local: return ["chrome-extension://bihagocnkaofmhdkjhmdjflddhkkholb/"]
    }
  }
  static let browserDirectories = [
    "Google/Chrome", "Google/Chrome Beta", "Google/Chrome Canary", "Microsoft Edge", "BraveSoftware/Brave-Browser",
    "Arc/User Data", "Chromium",
  ]
  static let helperName = "screenshot-note-bridge"
  static var bundledHelper: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/" + helperName) }
  static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

  static func manifest(helper: URL) -> Data {
    let object: [String: Any] = [
      "name": name, "description": "Screenshot Note browser bridge", "path": helper.path, "type": "stdio",
      "allowed_origins": allowedOrigins,
    ]
    return
      (try? JSONSerialization.data(
        withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
  }
  static func manifestFiles(home: URL) -> [URL] {
    let support = home.appendingPathComponent("Library/Application Support")
    return browserDirectories.compactMap { directory in
      var isDirectory: ObjCBool = false
      let base = support.appendingPathComponent(directory)
      guard FileManager.default.fileExists(atPath: base.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        return nil
      }
      return base.appendingPathComponent("NativeMessagingHosts/\(name).json")
    }
  }
  /// Writes the manifest only where it differs. This fixes `path` after the app is moved.
  /// Without `replaceForeign` it leaves a foreign manifest (development host) alone.
  @discardableResult static func install(
    home: URL = FileManager.default.homeDirectoryForCurrentUser, helper: URL = bundledHelper,
    replaceForeign: Bool = true
  ) throws -> [URL] {
    let data = manifest(helper: helper)
    let files = manifestFiles(home: home).filter {
      replaceForeign || isOurs($0) || !FileManager.default.fileExists(atPath: $0.path)
    }
    for file in files where (try? Data(contentsOf: file)) != data {
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: file, options: .atomic)
    }
    return files
  }
  /// Deletes only our manifests. Leaves the development host from the extension repo alone.
  @discardableResult static func uninstall(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
    manifestFiles(home: home).filter { isOurs($0) && (try? FileManager.default.removeItem(at: $0)) != nil }
  }
  static func isOurs(_ file: URL) -> Bool {
    guard let data = try? Data(contentsOf: file),
      let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let path = object["path"] as? String
    else { return false }
    return (path as NSString).lastPathComponent == helperName
  }

  /// On app start: rewrites the manifests and starts the server if the feature is on.
  static func applyStoredSetting() {
    guard isEnabled else { return }
    do {
      try install(replaceForeign: false)
      try BrowserBridge.shared.start()
    } catch { NSLog("Browser bridge start failed: %@", error.localizedDescription) }
  }
  /// Returns the number of browsers the manifest was written to.
  static func setEnabled(_ enabled: Bool) throws -> Int {
    if !enabled {
      UserDefaults.standard.set(false, forKey: enabledKey)
      uninstall()
      BrowserBridge.shared.stop()
      return 0
    }
    // "On" is saved only once the manifests and the server really run.
    do {
      let files = try install()
      try BrowserBridge.shared.start()
      UserDefaults.standard.set(true, forKey: enabledKey)
      return files.count
    } catch {
      uninstall()
      throw error
    }
  }
}
