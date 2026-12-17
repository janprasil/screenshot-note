import AppKit
import Foundation
import Network
import ScreenshotNoteLink

@testable import ScreenshotNoteKit

private struct HandshakeTestError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

private final class HandshakeBox<T>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: T
  init(_ value: T) { self.value = value }
  var get: T {
    lock.lock()
    defer { lock.unlock() }
    return value
  }
  func set(_ f: (inout T) -> Void) {
    lock.lock()
    f(&value)
    lock.unlock()
  }
}

/// Pairing is valid only after confirmation on both sides; idle connections do not block a paired iPhone.
func linkHandshakeTests() async throws {
  func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw HandshakeTestError(message: message) }
  }
  func until(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
      if condition() { return true }
      try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
  }
  let host = LinkHost(store: MemoryLinkDeviceStore(macID: UUID()), macName: "Test Mac", advertise: false)
  defer { host.stop() }
  host.onRequest = { _, _, done in done() }
  host.onPairingRequest = { r in _ = host.confirmPairing(code: r.code) }
  host.start()

  // The iPhone rejects the code: the Mac does not save the key.
  let declinedInvite = host.openPairing()
  try check(await until { host.listeningPort != nil }, "listener did not start")
  let port = host.listeningPort!
  let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
  do {
    _ = try await PhoneLink(deviceID: UUID(), deviceName: "Odmítnutý").pair(invite: declinedInvite, endpoint: endpoint)
    { _ in false }
    throw HandshakeTestError(message: "pairing declined on the phone succeeded")
  } catch PhoneLinkError.rejected(let code) { try check(code == .pairingDeclined, "declined pairing: \(code)") }
  try check(
    await until { host.pairedDevices.isEmpty }, "Mac kept the key the phone declined: \(host.pairedDevices.map(\.name))"
  )
  print("PASS: Mac keeps no key when the phone declines the verification code")

  // A paired iPhone connects even with eight idle connections without TLS.
  try? await Task.sleep(nanoseconds: 300_000_000)
  let invite = host.openPairing()
  try check(await until { host.listeningPort != nil }, "listener did not restart")
  let current = NWEndpoint.hostPort(host: "127.0.0.1", port: host.listeningPort!)
  let phone = PhoneLink(deviceID: UUID(), deviceName: "Test iPhone")
  let mac = try await phone.pair(invite: invite, endpoint: current) { _ in true }
  try check(host.pairedDevices.count == 1, "paired device not stored")
  try check(await until { host.listeningPort != nil }, "listener stopped after pairing")
  let target = NWEndpoint.hostPort(host: "127.0.0.1", port: host.listeningPort!)
  let control = try await phone.connect(to: mac, endpoint: target)
  control.close()
  try? await Task.sleep(nanoseconds: 300_000_000)
  let ready = HandshakeBox(0)
  let idle = (0..<8).map { _ in NWConnection(to: target, using: .tcp) }
  defer { idle.forEach { $0.cancel() } }
  for c in idle {
    c.stateUpdateHandler = { if case .ready = $0 { ready.set { $0 += 1 } } }
    c.start(queue: .global())
  }
  try check(await until { ready.get == 8 }, "idle connections ready \(ready.get)")
  try? await Task.sleep(nanoseconds: 300_000_000)
  let connected = HandshakeBox<Bool?>(nil)
  let attempt = Task {
    do {
      _ = try await phone.connect(to: mac, endpoint: target)
      connected.set { $0 = true }
    } catch { connected.set { $0 = false } }
  }
  defer { attempt.cancel() }
  _ = await until(8) { connected.get != nil }
  try check(connected.get == true, "paired iPhone locked out by idle connections (\(String(describing:connected.get)))")
  print("PASS: idle connections without TLS do not lock out a paired iPhone")

  // Removing another iPhone while waiting for confirmation does not save the key the iPhone has not confirmed yet.
  let other = LinkDevice(id: UUID(), name: "Jiný iPhone", key: Data(repeating: 3, count: 32), pairedAt: Date())
  let pendingStore = MemoryLinkDeviceStore(macID: UUID(), devices: [other])
  let pendingHost = LinkHost(store: pendingStore, macName: "Test Mac", advertise: false)
  defer { pendingHost.stop() }
  pendingHost.onRequest = { _, _, done in done() }
  pendingHost.onPairingRequest = { r in _ = pendingHost.confirmPairing(code: r.code) }
  pendingHost.start()
  let pendingInvite = pendingHost.openPairing()
  try check(await until { pendingHost.listeningPort != nil }, "pending listener did not start")
  let pendingEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: pendingHost.listeningPort!)
  let newPhone = UUID()
  let savedEarly = HandshakeBox<Bool?>(nil)
  _ = try await PhoneLink(deviceID: newPhone, deviceName: "Nový iPhone").pair(
    invite: pendingInvite, endpoint: pendingEndpoint
  ) { _ in
    let end = Date().addingTimeInterval(5)
    while Date() < end, !pendingHost.pairedDevices.contains(where: { $0.id == newPhone }) {
      try? await Task.sleep(nanoseconds: 20_000_000)
    }
    guard pendingHost.pairedDevices.contains(where: { $0.id == newPhone }) else {
      savedEarly.set { $0 = nil }
      return true
    }
    pendingHost.revoke(other.id)
    let stored = (try? pendingStore.load()) ?? []
    savedEarly.set { $0 = stored.contains { $0.id == newPhone } }
    return true
  }
  try check(
    savedEarly.get == false, "unconfirmed key saved by an unrelated change (\(String(describing:savedEarly.get)))")
  let stored = try pendingStore.load()
  try check(stored.map(\.id) == [newPhone], "stored after confirmation: \(stored.map(\.name))")
  print("PASS: a key waiting for the phone's confirmation is never saved by other changes")

}

/// The window with the QR code and pairing code is not shared into screen recordings.
@MainActor func linkPairingWindowTests() throws {
  let pairing = LinkPairingWindow(
    host: LinkHost(store: MemoryLinkDeviceStore(macID: UUID()), macName: "Test Mac", advertise: false))
  pairing.show(preview: (.idle, false, []))
  let sharing = pairing.window?.sharingType
  pairing.window?.orderOut(nil)
  pairing.window?.close()
  if sharing != NSWindow.SharingType.none {
    throw HandshakeTestError(message: "pairing window can be captured (\(String(describing:sharing?.rawValue)))")
  }
  print("PASS: pairing window is excluded from screen capture")
}
