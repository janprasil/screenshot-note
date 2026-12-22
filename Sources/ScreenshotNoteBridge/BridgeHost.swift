import BridgeWire
import Foundation

// Native Messaging host: Chrome (stdio) ↔ app (Unix socket). Runs without the app too.
@main enum BridgeHost {
  static func main() {
    signal(SIGPIPE, SIG_IGN)
    let path = ProcessInfo.processInfo.environment["SCREENSHOT_NOTE_BRIDGE_SOCKET"] ?? BridgeWire.defaultSocketPath
    exit(BridgeRelay(socketPath: path).run())
  }
}

final class BridgeRelay: @unchecked Sendable {
  let socketPath: String
  private let lock = NSLock()
  private let outputLock = NSLock()
  private var socket: Int32 = -1
  private var hello: Data?
  private let offline = try! JSONSerialization.data(
    withJSONObject: ["type": "hello", "protocol": BridgeWire.protocolVersion, "app": ["running": false]]
      as [String: Any])
  init(socketPath: String) { self.socketPath = socketPath }

  func run() -> Int32 {
    Thread.detachNewThread { [self] in
      while true {
        connectIfNeeded()
        Thread.sleep(forTimeInterval: 2)
      }
    }
    while true {
      switch BridgeWire.readFrame(STDIN_FILENO, limit: BridgeWire.inputLimit) {
      case .end: return 0
      case .tooLarge(let length):
        log("message from browser too large (\(length) B)")
        return 1
      case .message(let data): forward(data)
      }
    }
  }

  private func log(_ text: String) {
    FileHandle.standardError.write(Data(("screenshot-note-bridge: " + text + "\n").utf8))
  }

  private func toBrowser(_ data: Data) {
    guard data.count <= BridgeWire.browserOutputLimit else {
      log("message for browser too large (\(data.count) B), dropped")
      return
    }
    outputLock.lock()
    defer { outputLock.unlock() }
    if !BridgeWire.writeAll(STDOUT_FILENO, BridgeWire.frame(data)) { exit(0) }
  }

  private func forward(_ data: Data) {
    // Only the short hello matters here. A message too long for one (element track, page context) goes on unread; the
    // app parses it and drops an invalid one.
    let long = data.count > BridgeWire.browserOutputLimit
    let type = long ? nil : BridgeWire.messageType(data)
    guard long || type != nil else {
      log("invalid message from browser, dropped")
      return
    }
    lock.lock()
    defer { lock.unlock() }
    if type == "hello" { hello = data }
    // Closing and reporting offline is left to the reader thread, so the fd number is not reused under our feet.
    if socket >= 0 {
      if !BridgeWire.writeAll(socket, BridgeWire.frame(data)) { shutdown(socket, SHUT_RDWR) }
      return
    }
    // Offline reply under the lock, so it cannot overtake the online hello from a new connection.
    if type == "hello" { toBrowser(offline) }
  }

  private func connectIfNeeded() {
    lock.lock()
    defer { lock.unlock() }
    guard socket < 0, let fd = BridgeWire.connect(socketPath) else { return }
    if let hello, !BridgeWire.writeAll(fd, BridgeWire.frame(hello)) {
      close(fd)
      return
    }
    socket = fd
    Thread.detachNewThread { [self] in readApp(fd) }
  }

  private func readApp(_ fd: Int32) {
    loop: while true {
      switch BridgeWire.readFrame(fd, limit: BridgeWire.inputLimit) {
      case .message(let data):
        if BridgeWire.messageType(data) == nil { log("invalid message from app, dropped") } else { toBrowser(data) }
      case .tooLarge(let length):
        log("message from app too large (\(length) B), dropped")
        if !BridgeWire.skip(fd, length) { break loop }
      case .end: break loop
      }
    }
    lock.lock()
    defer { lock.unlock() }
    if socket == fd { socket = -1 }
    close(fd)
    if hello != nil { toBrowser(offline) }
  }
}
