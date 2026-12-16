import CryptoKit
import Foundation
import Network
import ScreenshotNoteLink

@testable import ScreenshotNoteKit

private struct LinkTestError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

/// Zámek kolem hodnoty, kterou čtou testy a mění zpětná volání.
private final class Box<T>: @unchecked Sendable {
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

/// Listener pro iPhony přes skutečné TLS na loopbacku, s `PhoneLink` z iPhone balíku jako protistranou.
func linkHostTests() async throws {
  func check(_ condition: Bool, _ message: String) throws { if !condition { throw LinkTestError(message: message) } }
  func until(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
      if condition() { return true }
      try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
  }
  func endpoint(_ port: NWEndpoint.Port) -> NWEndpoint { .hostPort(host: "127.0.0.1", port: port) }

  let host = LinkHost(store: MemoryLinkDeviceStore(macID: UUID()), macName: "Test Mac", advertise: false)
  defer { host.stop() }
  let requests = Box<[String]>([])
  host.onRequest = { frame, peer, done in
    if case .listDisplays = frame.message {
      requests.set { $0.append(peer.deviceName) }
      peer.send(Frame(.displays([DisplayInfo(id: 1, name: "Vestavěný", width: 10, height: 10)])))
    }
    done()
  }

  // Bez spárovaného iPhonu a bez párování nic neposlouchá.
  host.start()
  try? await Task.sleep(nanoseconds: 200_000_000)
  try check(host.listeningPort == nil, "listener runs without paired devices")

  // Párování: kód musí sedět, špatný se odmítne.
  let codes = Box<(mac: String?, phone: String?, wrongAccepted: Bool)>((nil, nil, false))
  host.onPairingRequest = { r in
    codes.set { $0.mac = r.code }
    // Zpětné volání smí volat veřejné metody hosta.
    let wrong = host.confirmPairing(code: "000000" == r.code.filter(\.isNumber) ? "111111" : "000000")
    codes.set { $0.wrongAccepted = wrong }
    _ = host.confirmPairing(code: r.code)
  }
  var invite = host.openPairing()
  try check(await until { host.listeningPort != nil }, "listener did not start for pairing")
  let port = host.listeningPort!
  let phoneID = UUID()
  let phone = PhoneLink(deviceID: phoneID, deviceName: "Test iPhone")
  let mac = try await phone.pair(invite: invite, endpoint: endpoint(port)) { code in
    codes.set { $0.phone = code }
    return true
  }
  try check(codes.get.mac != nil && codes.get.mac == codes.get.phone, "verification codes differ: \(codes.get)")
  try check(!codes.get.wrongAccepted, "wrong verification code was accepted")
  try check(host.pairedDevices.map(\.id) == [phoneID], "device not stored after pairing")
  try check(mac.macName == "Test Mac", "pairing returned \(mac.macName)")
  print("PASS: iPhone pairing needs the shown code, stores the device and keeps the listener on its port")

  // Použitá pozvánka znovu nespáruje.
  do {
    _ = try await phone.pair(invite: invite, endpoint: endpoint(port)) { _ in true }
    throw LinkTestError(message: "used invite paired again")
  } catch PhoneLinkError.rejected(let code) {
    try check(code == .inviteUsed || code == .inviteExpired, "used invite: \(code)")
  } catch let error as LinkTestError { throw error } catch { /* TLS bez klíče pozvánky spojení ani nenaváže. */  }

  // Ověřené spojení na stejném portu, požadavky jdou do obsluhy.
  try check(await until { host.listeningPort == port }, "listener moved from port \(port)")
  let session = try await phone.connect(to: mac, endpoint: endpoint(port))
  let displays = try await session.displays()
  try check(
    displays.first?.name == "Vestavěný" && requests.get == ["Test iPhone"],
    "authed request not routed: \(displays) \(requests.get)")

  // Cizí klíč pod známou identitou se nespojí.
  let forged = PairedMac(macID: mac.macID, macName: mac.macName, deviceKey: LinkCrypto.randomBytes(32))
  do {
    _ = try await phone.connect(to: forged, endpoint: endpoint(port))
    throw LinkTestError(message: "forged device key connected")
  } catch let error as LinkTestError { throw error } catch {}
  // Neznámé zařízení s klíčem spárovaného iPhonu: TLS projde, hello ne.
  let refused = Box<LinkErrorCode?>(nil)
  let probe = LinkConnection(
    endpoint: endpoint(port),
    parameters: LinkTransport.clientParameters(
      identity: LinkCrypto.deviceIdentity(phoneID), key: LinkCrypto.devicePSK(mac.deviceKey)))
  probe.onReady = { probe.send(Frame(.hello(Hello(deviceID: UUID(), deviceName: "Cizí")))) }
  probe.onFrame = { if case .error(let code, _) = $0.message { refused.set { $0 = code } } }
  probe.start()
  defer { probe.cancel() }
  try check(await until { refused.get != nil }, "unknown device got no answer")
  try check(refused.get == .notPaired, "unknown device: \(String(describing:refused.get))")
  print(
    "PASS: paired iPhone authenticates with a proof; forged keys and unknown devices are refused; requests reach the handler"
  )

  // Několik restartů za sebou skončí na stejném portu.
  for _ in 0..<3 { _ = host.openPairing() }
  host.closePairing()
  try check(
    await until { host.listeningPort == port }, "listener after restarts: \(String(describing:host.listeningPort))")
  _ = try await session.displays()

  // Nové spárování téhož iPhonu zavře spojení se starým klíčem.
  let closed = Box(false)
  session.onClosed { _ in closed.set { $0 = true } }
  invite = host.openPairing()
  try check(await until { host.listeningPort == port }, "listener for re-pairing not on \(port)")
  let mac2 = try await phone.pair(invite: invite, endpoint: endpoint(port)) { _ in true }
  try check(await until { closed.get }, "old connection survived re-pairing")
  try check(host.pairedDevices.count == 1, "re-pairing duplicated the device")
  do {
    _ = try await phone.connect(to: mac, endpoint: endpoint(port))
    throw LinkTestError(message: "old key still connects")
  } catch let error as LinkTestError { throw error } catch {}
  let session2 = try await phone.connect(to: mac2, endpoint: endpoint(port))
  print("PASS: restarts run one after another on the same port; re-pairing closes connections with the old key")

  // Odmítnuté párování.
  host.onPairingRequest = { _ in host.declinePairing() }
  invite = host.openPairing()
  try check(await until { host.listeningPort == port }, "listener for declined pairing not on \(port)")
  do {
    _ = try await PhoneLink(deviceID: UUID(), deviceName: "Druhý").pair(invite: invite, endpoint: endpoint(port)) { _ in
      true
    }
    throw LinkTestError(message: "declined pairing succeeded")
  } catch PhoneLinkError.rejected(let code) { try check(code == .pairingDeclined, "declined pairing: \(code)") }
  host.closePairing()
  try check(await until { host.listeningPort == port }, "listener after closing pairing not on \(port)")

  // Příjmový limit: bez potvrzení obsluhou se dál nečte, po potvrzení dojde vše.
  let held = Box<[() -> Void]>([])
  let chunks = Box(0)
  // Drží se jen první kousek; pozdější hotové rámce limit neuvolní, dokud není hotový nejstarší.
  host.onRequest = { frame, _, done in
    guard case .chunk = frame.message else {
      done()
      return
    }
    var first = false
    chunks.set {
      $0 += 1
      first = $0 == 1
    }
    if first { held.set { $0.append(done) } } else { done() }
  }
  let raw = LinkConnection(
    endpoint: endpoint(port),
    parameters: LinkTransport.clientParameters(
      identity: LinkCrypto.deviceIdentity(phoneID), key: LinkCrypto.devicePSK(mac2.deviceKey)))
  let total = 48
  let size = FrameCodec.chunkSize
  raw.onReady = { raw.send(Frame(.hello(Hello(deviceID: phoneID, deviceName: "Test iPhone")))) }
  raw.onFrame = { frame in
    switch frame.message {
    case .challenge(let nonce):
      raw.send(
        Frame(
          .hello(
            Hello(
              deviceID: phoneID, deviceName: "Test iPhone",
              proof: LinkCrypto.proof(deviceKey: mac2.deviceKey, nonce: nonce, deviceID: phoneID)))))
    case .ready:
      for i in 0..<total {
        raw.send(Frame(.chunk(ChunkHeader(batchID: UUID(), itemID: "x", offset: Int64(i))), body: Data(count: size)))
      }
    default: break
    }
  }
  raw.start()
  defer { raw.cancel() }
  try check(await until { chunks.get > 0 }, "no chunk arrived")
  try? await Task.sleep(nanoseconds: 800_000_000)
  let budgetFrames = LinkHost.receiveBudget / size + 1
  try check(chunks.get <= budgetFrames, "read past the receive budget: \(chunks.get) frames held")
  for done in held.get { done() }
  try check(await until { chunks.get == total }, "only \(chunks.get) of \(total) chunks arrived after release")
  print(
    "PASS: a connection stops reading at the receive budget while its oldest frame is unfinished and resumes once it is processed"
  )

  // Odebrání iPhonu zavře jeho spojení a bez zařízení listener končí.
  let closed2 = Box(false)
  session2.onClosed { _ in closed2.set { $0 = true } }
  host.revoke(phoneID)
  try check(await until { closed2.get }, "revoked device stayed connected")
  try check(await until { host.listeningPort == nil }, "listener runs after the last device was revoked")
  print("PASS: revoking an iPhone closes its connections; the listener stops without paired devices")
  print("iPhone link self-test passed")
}
