import CryptoKit
import Foundation
import Network
import ScreenshotNoteLink

@testable import ScreenshotNoteKit

private struct PairingTestError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

private final class Slot<T>: @unchecked Sendable {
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

/// Okno párování nad skutečným hostem a `PhoneLink`: QR, kód, odmítnutí, vypršení, přerušení, zavření, Místní síť a flag.
func linkPairingSessionTests() async throws {
  func check(_ condition: Bool, _ message: String) throws { if !condition { throw PairingTestError(message: message) } }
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

  // Flag rozhoduje build (SCREENSHOT_NOTE_LINK), prostředí ne.
  try check(
    LinkFeature.isEnabled(info: ["ScreenshotNoteLinkEnabled": true, "ScreenshotNoteEnvironment": "local"]),
    "flag off in local build")
  try check(
    LinkFeature.isEnabled(info: ["ScreenshotNoteLinkEnabled": true, "ScreenshotNoteEnvironment": "production"]),
    "flag off in production build")
  try check(
    !LinkFeature.isEnabled(info: ["ScreenshotNoteLinkEnabled": false, "ScreenshotNoteEnvironment": "production"]),
    "flag on when the build turned it off")
  try check(
    !LinkFeature.isEnabled(info: ["ScreenshotNoteEnvironment": "local"]) && !LinkFeature.isEnabled(info: nil),
    "flag on without the key")

  let host = LinkHost(store: MemoryLinkDeviceStore(macID: UUID()), macName: "Test Mac", advertise: false)
  host.start()
  defer { host.stop() }
  let session = onMain { LinkPairingSession(host: host) }
  func state() -> LinkPairingState { onMain { session.state } }
  func invite() throws -> PairingInvite {
    if case .invite(let i) = state() { return i }
    throw PairingTestError(message: "no invite: \(state())")
  }
  func shown() -> LinkPairingRequest? {
    if case .confirm(let r) = state() { return r }
    return nil
  }

  // QR → kód → spárováno; schválení patří k zobrazenému iPhonu.
  onMain { session.start() }
  let first = try invite()
  try check(await until { host.listeningPort != nil }, "listener did not start for the invite")
  let port = host.listeningPort!
  let phoneID = UUID()
  let phoneCode = Slot<String?>(nil)
  async let pairing = PhoneLink(deviceID: phoneID, deviceName: "Session iPhone").pair(
    invite: first, endpoint: endpoint(port)
  ) { code in
    phoneCode.set(code)
    return true
  }
  try check(await until { shown() != nil }, "request not shown: \(state())")
  let request = shown()!
  try check(
    request.phoneID == phoneID && request.phoneName == "Session iPhone" && request.inviteID == first.inviteID,
    "shown request \(request)")
  try check(
    !host.confirmPairing(LinkPairingRequest(phoneID: UUID(), phoneName: request.phoneName, code: request.code)),
    "approval for another iPhone with the same code accepted")
  // Konec jiného požadavku zobrazené párování neukončí.
  onMain { session.pairingEnded(LinkPairingEnded(phoneID: UUID(), inviteID: first.inviteID)) }
  try check(shown() == request, "foreign end event closed the shown request: \(state())")
  try check(await until { phoneCode.get != nil }, "iPhone got no code")
  try check(phoneCode.get == request.code, "codes differ: \(String(describing:phoneCode.get)) vs \(request.code)")
  onMain { session.confirm() }
  _ = try await pairing
  try check(await until { state() == .paired(name: "Session iPhone") }, "not paired: \(state())")
  try check(host.pairedDevices.map(\.id) == [phoneID], "device not stored")
  print(
    "PASS: pairing window shows the QR invite, then the iPhone's code; approval is bound to the shown iPhone and ends paired"
  )

  // Odmítnutí: iPhone dostane pairingDeclined, okno ukáže odmítnutí i po konci spojení.
  onMain { session.newInvite() }
  let second = try invite()
  try check(await until { host.listeningPort == port }, "listener left \(port)")
  async let declined = PhoneLink(deviceID: UUID(), deviceName: "Cizí").pair(invite: second, endpoint: endpoint(port)) {
    _ in true
  }
  try check(await until { shown() != nil }, "declined request not shown: \(state())")
  try check(
    !host.declinePairing(LinkPairingRequest(phoneID: UUID(), phoneName: "Jiný", code: shown()!.code)),
    "decline hit another iPhone")
  onMain { session.decline() }
  do {
    _ = try await declined
    throw PairingTestError(message: "declined pairing succeeded")
  } catch PhoneLinkError.rejected(let code) { try check(code == .pairingDeclined, "declined: \(code)") }
  try? await Task.sleep(nanoseconds: 200_000_000)
  try check(state() == .ended(.declined), "after decline: \(state())")
  // Po odmítnutí stará pozvánka neplatí; nový pokus hned selže.
  try check(await until { host.listeningPort == port }, "listener left \(port) after decline")
  do {
    _ = try await PhoneLink(deviceID: UUID(), deviceName: "Znovu").pair(invite: second, endpoint: endpoint(port)) { _ in
      true
    }
    throw PairingTestError(message: "declined invite paired again")
  } catch PhoneLinkError.rejected(let code) {
    try check(code == .inviteUsed || code == .inviteExpired, "retry after decline: \(code)")
  } catch let error as PairingTestError { throw error } catch { /* Bez klíče pozvánky TLS nenaváže. */  }
  try check(state() == .ended(.declined), "retry changed the window: \(state())")

  // Vypršení: okno ukáže vypršelý kód a pozvánka už nespáruje.
  onMain { session.newInvite() }
  let third = try invite()
  // Požadavek k nahrazenému QR kódu nové QR nepřepíše.
  onMain {
    session.received(
      LinkPairingRequest(phoneID: UUID(), phoneName: "Starý QR", code: "123 456", inviteID: second.inviteID))
  }
  try check(state() == .invite(third), "request for a replaced invite shown: \(state())")
  onMain { session.tick(now: third.expiresAt.addingTimeInterval(-1)) }
  try check(state() == .invite(third), "invite ended early: \(state())")
  onMain { session.tick(now: third.expiresAt) }
  try check(state() == .ended(.expired), "after expiry: \(state())")
  try check(await until { host.listeningPort == port }, "listener left \(port) after expiry")
  do {
    _ = try await PhoneLink(deviceID: UUID(), deviceName: "Pozdě").pair(invite: third, endpoint: endpoint(port)) { _ in
      true
    }
    throw PairingTestError(message: "expired invite paired")
  } catch PhoneLinkError.rejected(let code) {
    try check(code == .inviteUsed || code == .inviteExpired, "expired invite: \(code)")
  } catch let error as PairingTestError { throw error } catch { /* Bez klíče pozvánky TLS nenaváže. */  }
  print("PASS: declined and expired pairings end with their own state; the expired invite no longer pairs")

  // iPhone se odpojí během potvrzování: okno ukáže přerušení.
  onMain { session.newInvite() }
  let fourth = try invite()
  try check(await until { host.listeningPort == port }, "listener left \(port) for the fourth invite")
  let raw = LinkConnection(
    endpoint: endpoint(port), parameters: LinkTransport.clientParameters(identity: fourth.pskIdentity, key: fourth.psk))
  raw.onReady = {
    raw.send(
      Frame(
        .pairRequest(
          PairRequest(
            inviteID: fourth.inviteID, phoneID: UUID(), phoneName: "Odchází", phoneNonce: LinkCrypto.randomBytes(16),
            phoneKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation))))
  }
  raw.start()
  try check(await until { shown()?.phoneName == "Odchází" }, "raw request not shown: \(state())")
  raw.cancel()
  try check(await until { state() == .ended(.interrupted) }, "after disconnect: \(state())")

  // Zavření okna: pozvánka končí, pozdní události okno nemění.
  onMain { session.newInvite() }
  let fifth = try invite()
  onMain { session.close() }
  try check(state() == .idle, "after close: \(state())")
  onMain {
    session.received(LinkPairingRequest(phoneID: UUID(), phoneName: "Pozdě", code: "123 456"))
    session.localNetwork(denied: true)
  }
  try check(state() == .idle && !onMain({ session.localNetworkDenied }), "closed session changed: \(state())")
  try check(await until { host.listeningPort == port }, "listener left \(port) after close")
  do {
    _ = try await PhoneLink(deviceID: UUID(), deviceName: "Po zavření").pair(invite: fifth, endpoint: endpoint(port)) {
      _ in true
    }
    throw PairingTestError(message: "closed invite paired")
  } catch PhoneLinkError.rejected(let code) {
    try check(code == .inviteUsed || code == .inviteExpired, "closed invite: \(code)")
  } catch let error as PairingTestError { throw error } catch {}
  // Událost zařazená předchozím otevřením okna nové QR nepřepíše.
  onMain { session.start() }
  let stale = host.onPairingRequest
  onMain {
    session.close()
    session.start()
  }
  let reopened = try invite()
  stale?(LinkPairingRequest(phoneID: UUID(), phoneName: "Staré okno", code: "111 111"))
  try? await Task.sleep(nanoseconds: 100_000_000)
  try check(state() == .invite(reopened), "stale callback changed the reopened window: \(state())")
  onMain { session.close() }
  print(
    "PASS: a disconnect during confirmation shows interrupted; closing the window ends the invite and ignores late events"
  )

  // Místní síť: PolicyDenied znamená zamítnuté oprávnění, okno to ukáže.
  try check(
    LinkHost.isPolicyDenied(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))), "PolicyDenied not recognised")
  try check(
    !LinkHost.isPolicyDenied(.posix(.ECONNREFUSED))
      && !LinkHost.isPolicyDenied(.dns(DNSServiceErrorType(kDNSServiceErr_NoSuchRecord))), "other errors read as denied"
  )
  let changes = Slot(0)
  onMain {
    session.onChange = { changes.set(changes.get + 1) }
    session.start()
  }
  let current = try invite()
  try check(
    await until { host.listeningPort == port } && !host.listenerFailed, "listener not running for the denial check")
  // Host přejde do PolicyDenied stejnou cestou jako stav waiting listeneru.
  host.handleListenerWaiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)))
  try check(host.localNetworkDenied && host.listeningPort == nil, "host did not enter the denied state")
  try check(await until { onMain({ session.localNetworkDenied }) } && changes.get >= 2, "denied state not shown")
  // Hlášení o selhání staršího listeneru nový QR nezruší, když host listener nevzdal.
  onMain { session.listenerFailed() }
  try check(state() == .invite(current), "stale listener failure ended the invite: \(state())")
  // Po návratu z Nastavení se čekající listener vymění; pozvánka zůstane.
  host.restartListener()
  try check(await until { host.listeningPort == port }, "listener not back on \(port) after restart")
  try check(
    await until { !onMain({ session.localNetworkDenied }) } && !host.localNetworkDenied,
    "denied state stuck after restart")
  try check(state() == .invite(current), "restart ended the invite: \(state())")
  // Pozvánka po restartu pořád páruje.
  let late = Slot<String?>(nil)
  async let recovered = PhoneLink(deviceID: UUID(), deviceName: "Po povolení").pair(
    invite: current, endpoint: endpoint(port)
  ) { code in
    late.set(code)
    return true
  }
  try check(await until { shown()?.phoneName == "Po povolení" }, "request after restart not shown: \(state())")
  onMain { session.confirm() }
  _ = try await recovered
  try check(await until { state() == .paired(name: "Po povolení") }, "not paired after restart: \(state())")
  onMain { session.close() }
  // Bez listeneru zůstane poslední známé zamítnutí; nový kód ho po startu listeneru smaže.
  let lone = LinkHost(store: MemoryLinkDeviceStore(macID: UUID()), macName: "Lone Mac", advertise: false)
  lone.start()
  defer { lone.stop() }
  _ = lone.openPairing()
  try check(await until { lone.listeningPort != nil }, "lone listener did not start")
  lone.handleListenerWaiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)))
  try check(lone.localNetworkDenied, "lone host not denied")
  lone.closePairing()
  try check(await until { lone.listeningPort == nil }, "lone listener kept running")
  try check(lone.localNetworkDenied, "denial cleared without a listener")
  _ = lone.openPairing()
  try check(
    await until { lone.listeningPort != nil && !lone.localNetworkDenied }, "denial stuck after the listener came back")
  print("PASS: Local Network PolicyDenied is recognised and shown in the pairing window until access returns")
}
