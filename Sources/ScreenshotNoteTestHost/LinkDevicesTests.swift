import Foundation
import Network
import ScreenshotNoteLink
import Security

@testable import ScreenshotNoteKit

private struct DevicesTestError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

private final class Locked<T>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: T
  init(_ value: T) { self.value = value }
  var get: T {
    lock.lock()
    defer { lock.unlock() }
    return value
  }
  func set(_ v: T) {
    lock.lock()
    value = v
    lock.unlock()
  }
}

/// Paired iPhones: Keychain, write failure, list with last connection, removal and version mismatch.
func linkDevicesTests() async throws {
  func check(_ condition: Bool, _ message: String) throws { if !condition { throw DevicesTestError(message: message) } }
  func until(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
      if condition() { return true }
      try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
  }
  func onMain<T>(_ work: () -> T) -> T { DispatchQueue.main.sync(execute: work) }
  @Sendable func endpoint(_ port: NWEndpoint.Port) -> NWEndpoint { .hostPort(host: "127.0.0.1", port: port) }

  // Keychain: nothing is written without loading, a saved device survives a new instance, an empty list deletes the item.
  let service = "cz.janprasil.screenshotnote.link.selftest." + UUID().uuidString
  let suite = "ScreenshotNoteLinkSelfTest." + UUID().uuidString
  let defaults = UserDefaults(suiteName: suite)!
  let keychain = KeychainLinkDeviceStore(macID: UUID(), service: service, defaults: defaults)
  defer {
    keychain.removeAll()
    defaults.removePersistentDomain(forName: suite)
  }
  let stored = LinkDevice(
    id: UUID(), name: "Klíčenkový iPhone", key: Data(repeating: 7, count: 32),
    pairedAt: Date(timeIntervalSince1970: 1_800_000_000))
  do {
    try keychain.save([stored])
    throw DevicesTestError(message: "saved before a successful load")
  } catch is LinkStoreError {}
  try check(try keychain.load().isEmpty, "fresh keychain service not empty")
  try keychain.save([stored])
  let reopened = KeychainLinkDeviceStore(macID: keychain.macID, service: service, defaults: defaults)
  try check(try reopened.load() == [stored], "device did not survive a new store instance")
  let seen = Date(timeIntervalSince1970: 1_800_000_100)
  reopened.lastSeen[stored.id] = seen
  try check(keychain.lastSeen[stored.id] == seen, "last seen not persisted")
  try reopened.save([])
  try check(try keychain.load().isEmpty, "empty list left the keychain item")
  print(
    "PASS: paired iPhones persist in the Keychain; nothing is written before a successful load and an empty list removes the item"
  )

  // An item inserted beforehand by another process with access for all apps is not used, and the next write replaces it.
  var open: SecAccess?
  try check(
    SecAccessCreate("foreign" as CFString, [] as CFArray, &open) == errSecSuccess && open != nil, "setup: access")
  var acls: CFArray?
  _ = SecAccessCopyACLList(open!, &acls)
  for acl in (acls as? [SecACL]) ?? [] {
    var apps: CFArray?
    var label: CFString?
    var prompt = SecKeychainPromptSelector()
    _ = SecACLCopyContents(acl, &apps, &label, &prompt)
    _ = SecACLSetContents(acl, nil, label ?? "foreign" as CFString, prompt)
  }
  let foreignRecord = try JSONEncoder().encode([
    [
      "id": UUID().uuidString, "name": "Cizí", "key": Data(repeating: 9, count: 32).base64EncodedString(),
      "pairedAt": "2027-01-01T00:00:00Z",
    ]
  ])
  let foreignQuery: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
    kSecAttrAccount as String: "devices", kSecAttrSynchronizable as String: false,
  ]
  var add = foreignQuery
  add[kSecValueData as String] = foreignRecord
  add[kSecAttrAccess as String] = open!
  try check(SecItemAdd(add as CFDictionary, nil) == errSecSuccess, "setup: foreign item")
  let planted = KeychainLinkDeviceStore(macID: UUID(), service: service, defaults: defaults)
  try check(try planted.load().isEmpty, "keychain item readable by any app was trusted")
  try planted.save([stored])
  try check(
    try KeychainLinkDeviceStore(macID: UUID(), service: service, defaults: defaults).load() == [stored],
    "own item after replacing a foreign one not readable")
  try planted.save([])
  print("PASS: a Keychain item readable by any app is ignored and replaced by an app-only one")

  // Write failure: pairing is not confirmed, the window shows why, the iPhone is not paired; after a fix it passes.
  let memory = MemoryLinkDeviceStore(macID: UUID())
  let host = LinkHost(store: memory, macName: "Test Mac", advertise: false)
  host.start()
  defer { host.stop() }
  let session = onMain { LinkPairingSession(host: host) }
  func state() -> LinkPairingState { onMain { session.state } }
  func invite() throws -> PairingInvite {
    if case .invite(let i) = state() { return i }
    throw DevicesTestError(message: "no invite: \(state())")
  }
  func confirmShown() async throws {
    try check(
      await until {
        if case .confirm = state() { return true }
        return false
      }, "request not shown: \(state())")
    onMain { session.confirm() }
  }
  memory.failSaves = true
  onMain { session.start() }
  var shownInvite = try invite()
  try check(await until { host.listeningPort != nil }, "listener did not start")
  let port = host.listeningPort!
  let phoneID = UUID()
  let phone = PhoneLink(deviceID: phoneID, deviceName: "Testovací iPhone")
  async let refused = phone.pair(invite: shownInvite, endpoint: endpoint(port)) { _ in true }
  try await confirmShown()
  do {
    _ = try await refused
    throw DevicesTestError(message: "pairing succeeded without a saved key")
  } catch PhoneLinkError.rejected(let code) { try check(code == .inviteExpired, "save failure sent \(code)") }
  try check(await until { state() == .ended(.saveFailed) }, "window after save failure: \(state())")
  try check(host.pairedDevices.isEmpty, "device kept in memory after a failed save")
  memory.failSaves = false
  onMain { session.newInvite() }
  shownInvite = try invite()
  try check(await until { host.listeningPort == port }, "listener left \(port)")
  async let pairing = phone.pair(invite: shownInvite, endpoint: endpoint(port)) { _ in true }
  try await confirmShown()
  let mac = try await pairing
  try check(
    await until { state() == .paired(name: "Testovací iPhone") }, "not paired after the store recovered: \(state())")
  try check(memory.load().map(\.id) == [phoneID], "device not saved")
  onMain { session.close() }
  // Unloaded Keychain: nothing is overwritten, removal fails, and the next time pairing opens it loads the Keychain.
  let unread = MemoryLinkDeviceStore(macID: UUID(), devices: [stored])
  unread.failLoads = true
  let blocked = LinkHost(store: unread, macName: "Test Mac", advertise: false)
  blocked.start()
  defer { blocked.stop() }
  try check(blocked.pairedDevices.isEmpty, "devices listed without a load")
  try check(!blocked.revoke(stored.id), "revoke saved over an unread store")
  unread.failLoads = false
  try check(try unread.load() == [stored], "unread store was overwritten")
  _ = blocked.openPairing()
  try check(blocked.pairedDevices == [stored], "store not reloaded when pairing opened")
  blocked.closePairing()
  print(
    "PASS: a failed Keychain write blocks pairing with its own state; an unread Keychain is never overwritten and reloads; the next code pairs"
  )

  // List: shows connected while connected, the last connection time after disconnecting; removal closes the connection right away, even if the write fails.
  try check(
    host.deviceStatuses.first.map { !$0.connected && $0.lastSeen == nil } == true,
    "status before connecting: \(host.deviceStatuses)")
  try check(await until { host.listeningPort == port }, "listener left \(port) for the paired iPhone")
  let connected = try await phone.connect(to: mac, endpoint: endpoint(port))
  try check(await until { host.deviceStatuses.first?.connected == true }, "connected iPhone not shown as connected")
  try check(host.deviceStatuses.first?.lastSeen != nil, "last seen not recorded")
  connected.close()
  try check(await until { host.deviceStatuses.first?.connected == false }, "closed connection still shown as connected")
  try check(host.deviceStatuses.first?.lastSeen != nil, "last seen lost after disconnect")
  let again = try await phone.connect(to: mac, endpoint: endpoint(port))
  let closed = Locked(false)
  again.onClosed { _ in closed.set(true) }
  memory.failSaves = true
  try check(!host.revoke(phoneID), "revoke reported success although the write failed")
  try check(await until { closed.get }, "revoked iPhone stayed connected")
  try check(host.deviceStatuses.isEmpty, "revoked iPhone still listed")
  memory.failSaves = false
  print(
    "PASS: paired iPhones list shows connection and last seen; removing one closes its connection at once and reports a failed write"
  )

  // Version mismatch: the Mac sends its version and the list says which app to update.
  let versioned = LinkHost(
    store: MemoryLinkDeviceStore(
      macID: mac.macID, devices: [LinkDevice(id: phoneID, name: "Starý iPhone", key: mac.deviceKey, pairedAt: Date())]),
    macName: "Test Mac", advertise: false)
  versioned.start()
  defer { versioned.stop() }
  try check(await until { versioned.listeningPort != nil }, "listener did not start for a paired iPhone")
  let reply = Locked<LinkMessage?>(nil)
  let probe = LinkConnection(
    endpoint: endpoint(versioned.listeningPort!),
    parameters: LinkTransport.clientParameters(
      identity: LinkCrypto.deviceIdentity(phoneID), key: LinkCrypto.devicePSK(mac.deviceKey)))
  probe.onReady = {
    probe.send(Frame(.hello(Hello(version: linkProtocolVersion + 1, deviceID: phoneID, deviceName: "Starý iPhone"))))
  }
  probe.onFrame = { frame in reply.set(frame.message) }
  probe.start()
  defer { probe.cancel() }
  try check(await until { reply.get != nil }, "no answer to a newer protocol")
  try check(
    reply.get == .error(.versionMismatch, macVersion: linkProtocolVersion),
    "mismatch reply: \(String(describing:reply.get))")
  try check(
    versioned.deviceStatuses.first?.outdated == .macApp,
    "list does not say to update the Mac: \(versioned.deviceStatuses)")
  // After a successful connection the message disappears.
  _ = try await PhoneLink(deviceID: phoneID, deviceName: "Starý iPhone").connect(
    to: mac, endpoint: endpoint(versioned.listeningPort!))
  try check(
    await until { versioned.deviceStatuses.first?.outdated == nil },
    "outdated notice stayed after a matching connection")
  print(
    "PASS: a version mismatch sends the Mac's protocol version and the list says which app to update until a matching connection"
  )
}
