import AppKit
import BridgeWire

/// Private channel between the CLI client and the running app: a Unix socket in the environment's support directory
/// (directory 0700, socket 0600, same-user peers only). One request per connection: `{"type":"cli","v":1,"args":[…]}`,
/// answered with `{"result":"…"}`. Title and note never leave this user's processes, unlike a distributed notification.
enum CLIChannel {
  static var socketPath: String { AppEnvironment.current.supportDirectory.appendingPathComponent("cli.sock").path }
  /// Last folder list of the app, for `--list-folders` while the app is not running.
  static var foldersFile: URL { AppEnvironment.current.supportDirectory.appendingPathComponent("cli-folders.json") }
  static let requestLimit = 64 << 10
  static let replyLimit = 4 << 20

  /// Nil when the request would not fit one frame; the server would drop it without an answer.
  static func request(_ arguments: [String]) -> Data? {
    (try? JSONSerialization.data(withJSONObject: ["type": "cli", "v": 1, "args": arguments])).flatMap {
      $0.count <= requestLimit ? $0 : nil
    }
  }
  /// Arguments of a valid request; anything else (other keys, other version, non-strings) is nil.
  static func arguments(_ data: Data) -> [String]? {
    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      Set(object.keys) == ["type", "v", "args"], object["type"] as? String == "cli", object["v"] as? Int == 1,
      let arguments = object["args"] as? [String], arguments.count <= 32
    else { return nil }
    return arguments
  }
  static func folderList(_ folders: [AppFolder]) -> [[String: String]] {
    folders.map { ["id": $0.id, "name": $0.name] }
  }
  static func foldersJSON(_ folders: [AppFolder]) throws -> Data {
    try JSONSerialization.data(withJSONObject: folderList(folders), options: [.sortedKeys])
  }
}

/// Listener in the app. `handle` gets the client's arguments and returns the reply; it is cancelled when the client disconnects.
final class CLIServer: @unchecked Sendable {
  static let maxClients = 4
  let path: String
  private let handle: @Sendable ([String]) async -> [String: Any]
  private let lock = NSLock()
  private var listener: DispatchSourceRead?
  private var clients = 0
  private var inode: ino_t?

  let requestTimeout: TimeInterval
  init(
    path: String = CLIChannel.socketPath, requestTimeout: TimeInterval = 5,
    handle: @escaping @Sendable ([String]) async -> [String: Any]
  ) {
    self.path = path
    self.requestTimeout = requestTimeout
    self.handle = handle
  }

  func start() throws {
    let directory = (path as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(
      atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    chmod(directory, 0o700)
    // A socket left after a crash is removed; another live instance or another file type is left alone.
    var existing = stat()
    if lstat(path, &existing) == 0 {
      guard existing.st_mode & S_IFMT == S_IFSOCK else { throw CLIServerError("\(path) is not a socket") }
      if let live = BridgeWire.connect(path) {
        close(live)
        throw CLIServerError("\(path) is used by another running instance")
      }
      unlink(path)
    }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw CLIServerError("socket: \(String(cString: strerror(errno)))") }
    // The directory is 0700, so nobody else reaches the socket before chmod.
    let bound = BridgeWire.withAddress(path, { bind(fd, $0, $1) })
    guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
      let reason = bound == nil ? "path too long" : String(cString: strerror(errno))
      close(fd)
      unlink(path)
      throw CLIServerError("bind \(path): \(reason)")
    }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
    source.setEventHandler { [weak self] in self?.accept(fd) }
    source.setCancelHandler { close(fd) }
    source.resume()
    var created = stat()
    lock.withLock {
      listener = source
      if lstat(path, &created) == 0 { inode = created.st_ino }
    }
  }

  func stop() {
    let (source, own) = lock.withLock {
      defer { listener = nil }
      return (listener, inode)
    }
    source?.cancel()
    // Do not delete a socket that belongs to another instance.
    var current = stat()
    if let own, lstat(path, &current) == 0, current.st_ino == own { unlink(path) }
  }

  private func accept(_ listenFD: Int32) {
    while true {
      let fd = Darwin.accept(listenFD, nil, nil)
      if fd < 0 {
        if errno == EINTR { continue }
        // Out of descriptors: the connection stays queued and the source would fire again at once; wait a second.
        if errno != EAGAIN && errno != EWOULDBLOCK, let source = lock.withLock({ listener }) {
          source.suspend()
          DispatchQueue.global().asyncAfter(deadline: .now() + 1) { source.resume() }
        }
        return
      }
      _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
      BridgeWire.noSigPipe(fd)
      BridgeWire.sendTimeout(fd)
      var uid = uid_t(0)
      var gid = gid_t(0)
      let admitted = lock.withLock {
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(), clients < Self.maxClients else { return false }
        clients += 1
        return true
      }
      guard admitted else {
        close(fd)
        continue
      }
      Thread.detachNewThread { [self] in
        serve(fd)
        close(fd)
        lock.withLock { clients -= 1 }
      }
    }
  }

  private func serve(_ fd: Int32) {
    // A client that does not send the whole request in time (nothing, or a byte at a time) does not hold a slot.
    // The flag keeps a deadline that fires right after the read from cutting off the answer.
    let state = NSLock()
    var received = false
    let deadline = DispatchWorkItem { state.withLock { if !received { shutdown(fd, SHUT_RDWR) } } }
    DispatchQueue.global().asyncAfter(deadline: .now() + requestTimeout, execute: deadline)
    let frame = BridgeWire.readFrame(fd, limit: CLIChannel.requestLimit)
    state.withLock { received = true }
    deadline.cancel()
    guard case .message(let data) = frame else { return }
    guard let arguments = CLIChannel.arguments(data) else {
      Self.reply(fd, ["result": CLICommand.Outcome.invalid.rawValue])
      return
    }
    let done = DispatchSemaphore(value: 0)
    let handle = handle
    let task = Task {
      let answer = await handle(arguments)
      Self.reply(fd, answer)
      // Wakes up the read below when the client keeps the connection open.
      shutdown(fd, SHUT_RDWR)
      done.signal()
    }
    // The client sends nothing more; end of stream means it gave up (Raycast closed, process killed).
    var byte: UInt8 = 0
    while true {
      let count = read(fd, &byte, 1)
      if count > 0 || (count < 0 && errno == EINTR) { continue }
      break
    }
    task.cancel()
    done.wait()
  }

  private static func reply(_ fd: Int32, _ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
    _ = BridgeWire.writeAll(fd, BridgeWire.frame(data))
  }
}

struct CLIServerError: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

/// Client side: the binary started from Raycast or a shell. It never captures itself (the screen recording permission
/// would be asked for the parent process); it only talks to the app started through LaunchServices.
enum CLIClient {
  /// Sends the arguments to the running app, starting it first when `launch` is set, and returns the exit code.
  static func run(_ arguments: [String], launch: Bool) -> Int32 {
    var fd = BridgeWire.connect(CLIChannel.socketPath)
    if fd == nil && launch {
      guard open() else { return fail(.unavailable, "could not start \(AppEnvironment.current.appName)") }
      let deadline = Date().addingTimeInterval(20)
      while fd == nil && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.2)
        fd = BridgeWire.connect(CLIChannel.socketPath)
      }
    }
    guard let fd else {
      return fail(
        .unavailable,
        launch
          ? "\(AppEnvironment.current.appName) did not start in time"
          : "the running \(AppEnvironment.current.appName) does not accept commands; quit and reopen it")
    }
    defer { close(fd) }
    guard let request = CLIChannel.request(arguments) else { return fail(.invalid, "the arguments are too long") }
    guard BridgeWire.writeAll(fd, BridgeWire.frame(request)),
      case .message(let data) = BridgeWire.readFrame(fd, limit: CLIChannel.replyLimit),
      let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let outcome = (reply["result"] as? String).flatMap(CLICommand.Outcome.init(rawValue:))
    else { return fail(.unavailable, "no answer from \(AppEnvironment.current.appName)") }
    if outcome == .ok, let folders = reply["folders"] {
      if let json = try? JSONSerialization.data(withJSONObject: folders, options: [.sortedKeys]) {
        FileHandle.standardOutput.write(json + Data("\n".utf8))
      }
      return 0
    }
    return outcome == .ok ? 0 : fail(outcome, reply["message"] as? String)
  }

  /// `--list-folders`: from the running app, otherwise its last saved list; never starts the app or touches Keychain.
  static func listFolders() -> Int32 {
    if BridgeWire.connect(CLIChannel.socketPath).map({ close($0) }) != nil {
      return run(["--list-folders"], launch: false)
    }
    // Missing file: the app never ran (or has no folders yet).
    let saved = (try? Data(contentsOf: CLIChannel.foldersFile)) ?? Data("[]".utf8)
    let folders = (try? JSONSerialization.jsonObject(with: saved)) as? [[String: String]] ?? []
    let valid = folders.compactMap { item in
      item["id"].flatMap { id in item["name"].map { AppFolder(id: id, name: $0) } }
    }
    FileHandle.standardOutput.write(((try? CLIChannel.foldersJSON(valid)) ?? Data("[]".utf8)) + Data("\n".utf8))
    return 0
  }

  static func fail(_ outcome: CLICommand.Outcome, _ message: String?) -> Int32 {
    if let text = message ?? outcome.message { fputs("screenshot-note: \(text)\n", stderr) }
    return outcome.exitCode
  }

  /// Starts this bundle through LaunchServices, without arguments and in the background.
  private static func open() -> Bool {
    let done = DispatchSemaphore(value: 0)
    var started = false
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false
    configuration.addsToRecentItems = false
    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { app, _ in
      started = app != nil
      done.signal()
    }
    return done.wait(timeout: .now() + 20) == .success && started
  }
}
