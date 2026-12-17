import BridgeWire
import CryptoKit
import Foundation
import Network
import ScreenshotNoteLink
import SystemConfiguration

/// A paired iPhone. The key is secret.
struct LinkDevice: Equatable {
  let id: UUID
  var name: String
  var key: Data
  var pairedAt: Date
}

/// Paired iPhones and the Mac's stable ID. Called only from the host queue.
protocol LinkDeviceStore: AnyObject {
  var macID: UUID { get }
  func load() throws -> [LinkDevice]
  /// A failed write must stop pairing.
  func save(_ devices: [LinkDevice]) throws
  /// Last verified connection of each iPhone.
  var lastSeen: [UUID: Date] { get set }
}

/// Devices in memory only, for tests and the design export.
final class MemoryLinkDeviceStore: LinkDeviceStore {
  let macID: UUID
  private var devices: [LinkDevice] = []
  var lastSeen: [UUID: Date] = [:]
  /// Further writes or loads fail (test).
  var failSaves = false, failLoads = false
  init(macID: UUID, devices: [LinkDevice] = []) {
    self.macID = macID
    self.devices = devices
  }
  func load() throws -> [LinkDevice] {
    if failLoads { throw LinkStoreError(status: errSecInteractionNotAllowed) }
    return devices
  }
  func save(_ devices: [LinkDevice]) throws {
    if failSaves { throw LinkStoreError(status: errSecIO) }
    self.devices = devices
  }
}

/// State of a paired iPhone for the list in the window.
struct LinkDeviceStatus: Equatable {
  let id: UUID
  let name: String
  let pairedAt: Date
  let lastSeen: Date?
  /// Has a verified connection now.
  let connected: Bool
  /// The last connection attempt ended with a version mismatch.
  let outdated: LinkOutdated?
}

/// Verified connection with an iPhone.
final class LinkPeer: @unchecked Sendable {
  let deviceID: UUID
  let deviceName: String
  fileprivate let link: LinkConnection
  /// The key the connection was verified with; the connection ends when it is replaced or rolled back.
  fileprivate let key: Data
  fileprivate init(deviceID: UUID, deviceName: String, link: LinkConnection, key: Data) {
    self.deviceID = deviceID
    self.deviceName = deviceName
    self.link = link
    self.key = key
  }
  func send(_ frame: Frame) { link.send(frame) }
  /// `sent` only after the network has processed the send, on the main queue; `false` = the send failed.
  func send(_ frame: Frame, sent: @escaping (Bool) -> Void) {
    link.send(frame) { error in DispatchQueue.main.async { sent(error == nil) } }
  }
  func close() { link.cancel() }
}

/// Which pairing request ended.
struct LinkPairingEnded: Equatable {
  let phoneID: UUID
  let inviteID: UUID
}

/// The iPhone waits for the code to be confirmed on the Mac.
/// `inviteID` ties the request to the QR code it came from.
struct LinkPairingRequest: Equatable {
  let phoneID: UUID
  let phoneName: String
  let code: String
  var inviteID: UUID? = nil
}

/// Listener for iPhones: Bonjour `_snlink._tcp` and peer-to-peer, device verification and pairing.
/// State lives on the serial queue `queue`; callbacks run on it.
final class LinkHost: @unchecked Sendable {
  static let shared = LinkHost(store: KeychainLinkDeviceStore.standard(), macName: LinkHost.computerName())
  /// Bytes of in-progress frames per connection; above it, reading stops.
  static let receiveBudget = 8 << 20
  static let maxConnections = 8
  /// An unverified connection is closed; a pending pairing is not, it has its own invite lifetime.
  static let authTimeout: TimeInterval = 15
  static let confirmTimeout: TimeInterval = 30
  /// For the code confirmation on the iPhone (the user may read it only after the Mac); the iPhone waits longer (`LinkTiming.pairConfirmGuard`).
  static let phoneConfirmTimeout: TimeInterval = LinkTiming.pairConfirmTimeout

  let queue = DispatchQueue(label: AppEnvironment.current.identifier("link-host"))
  let store: LinkDeviceStore
  let macName: String
  let advertise: Bool

  /// Request from a verified iPhone, in arrival order. `done` is called once, when the frame is no longer needed.
  var onRequest: ((Frame, LinkPeer, _ done: @escaping () -> Void) -> Void)?
  var onPairingRequest: ((LinkPairingRequest) -> Void)?
  /// Pairing ended without the devices being paired (disconnect, new invite, decline).
  /// Carries the iPhone and the invite of the ended request.
  var onPairingEnded: ((LinkPairingEnded) -> Void)?
  var onPaired: ((LinkDevice) -> Void)?
  /// The listener accepts (port), or is not running (nil).
  var onListening: ((NWEndpoint.Port?) -> Void)?
  /// The system denied local network access (true), or the listener runs again (false).
  var onLocalNetworkDenied: ((Bool) -> Void)?
  /// The listener could not be started, not even on retry.
  var onListenerFailed: (() -> Void)?

  /// `received`/`released`: frame order; the budget is released only for a contiguous run of finished frames.
  /// `pairing`: a pairing connection is exempt from the verification timeout until pairing ends.
  private struct Connection {
    let link: LinkConnection
    var peer: LinkPeer?
    var nonce: Data?
    var pairing = false
    var rejected = false
    var received = 0
    var released = 0
    var completed: Set<Int> = []
  }
  private struct PendingPair {
    let token: Int
    let link: LinkConnection
    let request: PairRequest
    let inviteID: UUID
    let deviceKey: Data
    let code: String
    var ended: LinkPairingEnded { LinkPairingEnded(phoneID: request.phoneID, inviteID: inviteID) }
  }

  private var devices: [LinkDevice]
  /// The Keychain did not load; no pairing until the next successful load.
  private var loadFailed = false
  private var retryingLoad = false
  private var loadRetryDelay: TimeInterval = 60
  /// The last confirmation failed on saving the device.
  private var saveFailed = false
  /// iPhones whose last connection attempt had another protocol version.
  private var outdated: [UUID: LinkOutdated] = [:]
  private var invite: PairingInvite?
  private var inviteUsed = false
  private var pendingPair: PendingPair?
  /// A confirmed pairing waits for the listener restart and for pairAccepted to be sent; another pairing waits.
  /// Until it succeeds, the previous key stays valid for connections already open.
  private struct Confirming {
    let token: Int
    let device: LinkDevice
    let previous: LinkDevice?
    let inviteID: UUID
    var sent = false
    var accepted = false
  }
  private var confirming: Confirming?
  /// The key is the connection's sequence number; an object address may repeat after release.
  private var connections: [Int: Connection] = [:]
  private var nextToken = 0
  private var listener: LinkListener?
  /// Listener whose cancellation is awaited before the port is free.
  private var retiring: LinkListener?
  private var port: NWEndpoint.Port = .any
  /// The old listener is being cancelled; the new one starts only after the port is free.
  private var stopping = false
  private var listening = false
  private var waiters: [(Bool) -> Void] = []
  private var enabled = false
  private var networkDenied = false
  /// The last listener attempt failed and no other is running.
  private var failed = false

  init(store: LinkDeviceStore, macName: String, advertise: Bool = true) {
    self.store = store
    self.macName = macName
    self.advertise = advertise
    do { devices = try store.load() } catch {
      devices = []
      loadFailed = true
      NSLog("Screenshot Note: paired iPhones could not be loaded: %@", String(describing: error))
    }
    queue.setSpecific(key: onQueue, value: ())
  }

  private let onQueue = DispatchSpecificKey<Void>()
  /// Public methods can be called from callbacks that already run on the queue too.
  private func sync<T>(_ work: () -> T) -> T {
    DispatchQueue.getSpecific(key: onQueue) != nil ? work() : queue.sync(execute: work)
  }

  static func computerName() -> String { (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac" }

  /// Stable ID of this Mac; the iPhone recognizes the Mac by it.
  static func standardMacID(defaults: UserDefaults = .standard) -> UUID {
    let key = "linkMacID"
    if let raw = defaults.string(forKey: key), let id = UUID(uuidString: raw) { return id }
    let id = UUID()
    defaults.set(id.uuidString, forKey: key)
    return id
  }

  // MARK: Control

  /// Starts the listener if there is someone to listen for; otherwise waits for pairing.
  func start() {
    queue.async { [self] in
      enabled = true
      reloadIfNeeded()
      refresh()
    }
  }

  /// The Keychain may have been unavailable at launch; tries to load it again.
  private func reloadIfNeeded() {
    guard loadFailed else { return }
    do {
      devices = try store.load()
      loadFailed = false
      notifyDevicesChanged()
    } catch {
      NSLog("Screenshot Note: paired iPhones could not be loaded: %@", String(describing: error))
      // Denied access is not retried, otherwise the Keychain prompt would repeat; the rest with a growing delay.
      if let e = error as? LinkStoreError, e.status == errSecAuthFailed || e.status == errSecUserCanceled { return }
      guard !retryingLoad else { return }
      retryingLoad = true
      let delay = loadRetryDelay
      loadRetryDelay = min(loadRetryDelay * 2, 3600)
      queue.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self else { return }
        self.retryingLoad = false
        guard self.loadFailed else { return }
        self.reloadIfNeeded()
        // The listener changes only after a successful load.
        if !self.loadFailed { self.refresh() }
      }
    }
  }

  /// Saves the devices; logs an error so it can be traced.
  /// `including`: a device waiting for the iPhone's confirmation is saved only here; otherwise its previous state goes to disk.
  private func persist(_ list: [LinkDevice], including confirmed: LinkDevice? = nil) -> Bool {
    // A list that was not loaded would overwrite the stored keys.
    guard !loadFailed else { return false }
    var saved = list
    if let c = confirming, c.device != confirmed, let i = saved.firstIndex(where: { $0 == c.device }) {
      if let previous = c.previous { saved[i] = previous } else { saved.remove(at: i) }
    }
    do {
      try store.save(saved)
      return true
    } catch {
      NSLog("Screenshot Note: paired iPhones could not be saved: %@", String(describing: error))
      return false
    }
  }

  func stop() {
    sync {
      enabled = false
      // When the app quits, connection closes are no longer processed; the last connection is recorded here.
      let now = Date()
      for c in connections.values {
        if let peer = c.peer, isValid(peer) { store.lastSeen[peer.deviceID] = now }
        c.link.cancel()
      }
      connections.removeAll()
      pendingPair = nil
      refresh()
    }
  }

  var pairedDevices: [LinkDevice] { sync { devices } }
  /// The connection still belongs to a paired iPhone with the same key.
  func isAuthorized(_ peer: LinkPeer) -> Bool {
    sync { isValid(peer) && connections.values.contains { $0.peer === peer && !$0.rejected } }
  }
  /// Paired iPhones with their last connection, in pairing order.
  var deviceStatuses: [LinkDeviceStatus] {
    sync {
      let seen = store.lastSeen
      let live = Set(connections.values.compactMap { $0.peer.flatMap { isValid($0) ? $0.deviceID : nil } })
      return devices.map {
        LinkDeviceStatus(
          id: $0.id, name: $0.name, pairedAt: $0.pairedAt, lastSeen: seen[$0.id], connected: live.contains($0.id),
          outdated: outdated[$0.id])
      }
    }
  }
  /// The last confirmation could not be saved to the Keychain.
  var pairingSaveFailed: Bool { sync { saveFailed } }
  var listeningPort: NWEndpoint.Port? { sync { listening ? port : nil } }
  var localNetworkDenied: Bool { sync { networkDenied } }
  /// The listener failed and has not been started again since.
  var listenerFailed: Bool { sync { failed } }

  /// Handler for requests from verified iPhones; set on the host queue.
  func handleRequests(_ handler: ((Frame, LinkPeer, _ done: @escaping () -> Void) -> Void)?) {
    sync { onRequest = handler }
  }

  /// Pairing handlers for the window; set on the host queue, nil removes them.
  func observePairing(
    request: ((LinkPairingRequest) -> Void)?, ended: ((LinkPairingEnded) -> Void)?, paired: ((LinkDevice) -> Void)?,
    localNetwork: ((Bool) -> Void)?, failed: (() -> Void)? = nil
  ) {
    sync {
      onPairingRequest = request
      onPairingEnded = ended
      onPaired = paired
      onLocalNetworkDenied = localNetwork
      onListenerFailed = failed
    }
  }

  /// Bonjour reports denied local network access as PolicyDenied.
  static func isPolicyDenied(_ error: NWError) -> Bool {
    if case .dns(let code) = error { return code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) }
    return false
  }

  /// Restarts a listener that ended or waits for Local Network; keys and the invite stay.
  func restartListener() {
    queue.async { [self] in
      guard enabled, !stopping else { return }
      if listener == nil { startListener() } else if networkDenied { refresh() }
    }
  }

  /// A new invite for the QR code; the previous one and any pending pairing end.
  func openPairing() -> PairingInvite {
    sync {
      endPendingPair(.inviteExpired)
      saveFailed = false
      reloadIfNeeded()
      let fresh = PairingInvite(macID: store.macID, macName: macName)
      invite = fresh
      inviteUsed = false
      refresh()
      // When the invite expires, its key disappears from the listener.
      queue.asyncAfter(deadline: .now() + PairingInvite.lifetime + 1) { [weak self] in
        guard let self, self.invite?.inviteID == fresh.inviteID else { return }
        // A used invite no longer has a key in the listener; a restart would needlessly reject connections.
        let used = self.inviteUsed
        self.invite = nil
        self.endPendingPair(.inviteExpired)
        if !used { self.refresh() }
      }
      return fresh
    }
  }

  func closePairing() {
    sync {
      // A used invite no longer has a key in the listener; a restart would reject the new iPhone's first connection.
      let live = invite != nil && !inviteUsed
      invite = nil
      endPendingPair(.inviteExpired)
      if live { refresh() }
    }
  }

  /// Approves only the shown request: the same iPhone and code.
  @discardableResult func confirmPairing(_ request: LinkPairingRequest) -> Bool {
    sync {
      guard let p = pendingPair, p.request.phoneID == request.phoneID,
        request.inviteID.map({ $0 == p.inviteID }) ?? true
      else { return false }
      return confirmPairing(code: request.code)
    }
  }

  /// The confirmation must name the shown code. Returns false when the code does not match or pairing is no longer valid.
  @discardableResult func confirmPairing(code: String) -> Bool {
    sync {
      guard let p = pendingPair, digits(code) == digits(p.code) else { return false }
      pendingPair = nil
      guard let invite, p.inviteID == invite.inviteID, !invite.isExpired(), !inviteUsed else {
        reject(p.token, .inviteExpired)
        endPairing(p.token, p.ended)
        return false
      }
      let r = p.request
      let previous = devices.first { $0.id == r.phoneID }
      let device = LinkDevice(id: r.phoneID, name: r.phoneName, key: p.deviceKey, pairedAt: Date())
      // Connections with the old key end only after success; on failure the old key stays valid.
      var next = devices
      next.removeAll { $0.id == r.phoneID }
      next.append(device)
      // The new key is only in memory for now; it is saved once the iPhone confirms the code too (so quitting the app does not lose it halfway).
      guard !loadFailed else {
        saveFailed = true
        reject(p.token, .inviteExpired)
        endPairing(p.token, p.ended)
        return false
      }
      devices = next
      notifyDevicesChanged()
      inviteUsed = true
      confirming = Confirming(token: p.token, device: device, previous: previous, inviteID: p.inviteID)
      // The listener restart must not block the confirmation forever.
      queue.asyncAfter(deadline: .now() + Self.confirmTimeout) { [weak self] in
        if let c = self?.confirming, c.token == p.token, !c.accepted { self?.abortConfirmation(.inviteExpired) }
      }
      let macID = store.macID
      let macName = macName
      // The key is valid before the iPhone learns it is paired.
      refresh { [weak self] ok in
        // The confirmation may have ended meanwhile by the connection closing.
        guard let self, self.confirming?.token == p.token else { return }
        guard ok, self.listening, self.isCurrent(device) else {
          self.abortConfirmation(.inviteExpired)
          return
        }
        // The iPhone may confirm before the send completion runs.
        self.confirming?.sent = true
        p.link.send(Frame(.pairAccepted(PairAccepted(macID: macID, macName: macName)))) { [weak self] error in
          self?.queue.async {
            guard let self, self.confirming?.token == p.token else { return }
            if error != nil {
              self.abortConfirmation(nil)
              return
            }
            // The key is valid once the iPhone confirms the code too; a decline or a closed connection restores the previous key.
            self.confirming?.accepted = true
            self.queue.asyncAfter(deadline: .now() + Self.phoneConfirmTimeout) { [weak self] in
              if self?.confirming?.token == p.token { self?.abortConfirmation(.inviteExpired) }
            }
          }
        }
      }
      return true
    }
  }

  /// The iPhone confirmed the code: the pairing is valid.
  private func phoneConfirmed(_ id: Int) {
    guard let c = confirming, c.token == id, c.sent else {
      reject(id, .malformed)
      return
    }
    // Without a stored key the iPhone would not connect after a restart; the pairing is not confirmed.
    guard isCurrent(c.device), persist(devices, including: c.device) else {
      saveFailed = true
      abortConfirmation(.inviteExpired)
      return
    }
    confirming = nil
    // The iPhone saves the key only after this confirmation.
    connections[id]?.link.send(Frame(.pairFinished))
    finishPairing(id)
    // Connections of the same iPhone with the old key end.
    closeStale()
    // The device may have been removed or paired again meanwhile.
    if isCurrent(c.device) { onPaired?(c.device) }
  }

  /// Pairing failed: the previous key comes back, the pairing connection ends.
  private func abortConfirmation(_ code: LinkErrorCode?) {
    guard let c = confirming else { return }
    confirming = nil
    rollback(c.device, to: c.previous)
    if let code { reject(c.token, code) }
    endPairing(c.token, LinkPairingEnded(phoneID: c.device.id, inviteID: c.inviteID))
  }

  /// Only after the operation finishes; the callback may open a new pairing right away.
  private func notifyPairingEnded(_ ended: LinkPairingEnded) {
    queue.async { [weak self] in self?.onPairingEnded?(ended) }
  }

  private func isCurrent(_ device: LinkDevice) -> Bool { devices.first { $0.id == device.id } == device }

  /// Pairing ended without the devices being paired; the connection is no longer exempt from the verification timeout.
  private func endPairing(_ token: Int, _ ended: LinkPairingEnded) {
    finishPairing(token)
    notifyPairingEnded(ended)
  }

  private func finishPairing(_ token: Int) {
    guard connections[token]?.pairing == true else { return }
    connections[token]?.pairing = false
    armAuthTimeout(token)
  }

  /// Restores the iPhone's previous key, unless another pairing or removal came meanwhile.
  private func rollback(_ device: LinkDevice, to previous: LinkDevice?) {
    guard let i = devices.firstIndex(where: { $0.id == device.id }), devices[i] == device else { return }
    if let previous { devices[i] = previous } else { devices.remove(at: i) }
    // In memory the restored state applies even when the write fails; the iPhone did not get the new key.
    _ = persist(devices)
    notifyDevicesChanged()
    closeStale()
    refresh()
  }

  /// Declines only the shown request; another waiting iPhone stays.
  @discardableResult func declinePairing(_ request: LinkPairingRequest) -> Bool {
    sync {
      guard let p = pendingPair, p.request.phoneID == request.phoneID, digits(p.code) == digits(request.code),
        request.inviteID.map({ $0 == p.inviteID }) ?? true
      else { return false }
      declinePairing()
      return true
    }
  }

  func declinePairing() {
    sync {
      guard let p = pendingPair else { return }
      pendingPair = nil
      reject(p.token, .pairingDeclined)
      endPairing(p.token, p.ended)
    }
  }

  /// Removes an iPhone; its open connections end right away. False: the Keychain refused the write, it would come back after a restart.
  @discardableResult func revoke(_ deviceID: UUID) -> Bool {
    sync {
      devices.removeAll { $0.id == deviceID }
      let saved = persist(devices)
      outdated[deviceID] = nil
      store.lastSeen[deviceID] = nil
      defer { notifyDevicesChanged() }
      // A running pairing of the same iPhone ends without restoring the key.
      if let c = confirming, c.device.id == deviceID {
        confirming = nil
        reject(c.token, .pairingDeclined)
        endPairing(c.token, LinkPairingEnded(phoneID: c.device.id, inviteID: c.inviteID))
      }
      closeStale()
      refresh()
      return saved
    }
  }

  /// On the main queue: the observer reads the host, and the host queue must not wait for the main thread.
  private func notifyDevicesChanged() {
    DispatchQueue.main.async { NotificationCenter.default.post(name: .linkDevicesChanged, object: nil) }
  }

  // MARK: Listener

  private var shouldRun: Bool {
    guard enabled else { return false }
    if !devices.isEmpty { return true }
    return invite.map { !inviteUsed && !$0.isExpired() } ?? false
  }

  private func keys() -> [String: SymmetricKey] {
    var keys: [String: SymmetricKey] = [:]
    for d in devices { keys[LinkCrypto.deviceIdentity(d.id)] = LinkCrypto.devicePSK(d.key) }
    if let invite, !inviteUsed, !invite.isExpired() { keys[invite.pskIdentity] = invite.psk }
    return keys
  }

  /// Listener with the current keys on the same port. Restarts run one after another; `ready` gets the result.
  private func refresh(_ ready: ((Bool) -> Void)? = nil) {
    if let ready { waiters.append(ready) }
    // The new listener is created after the old one is cancelled, with the keys valid at that moment.
    if stopping { return }
    if let old = listener {
      // The listener's state handler reports the cancellation; it does not change after start.
      listener = nil
      listening = false
      stopping = true
      retiring = old
      old.cancel()
      return
    }
    startListener()
  }

  private func startListener(retry: Bool = true) {
    failed = false
    // The last known denial stays; only a ready listener clears it.
    guard shouldRun else {
      onListening?(nil)
      flush(false)
      return
    }
    do {
      let l = try LinkListener(macID: store.macID, macName: macName, keys: keys(), port: port, advertise: advertise)
      l.onState = { [weak self, weak l] state in
        self?.queue.async {
          guard let self, let l else { return }
          if self.retiring === l {
            guard case .cancelled = state else { return }
            self.retiring = nil
            self.stopping = false
            self.startListener()
            return
          }
          guard self.listener === l else { return }
          switch state {
          case .ready:
            if let p = l.port { self.port = p }
            self.listening = true
            self.setNetworkDenied(false)
            // Waiters before the callback, which may restart the listener right away.
            self.flush(true)
            self.onListening?(self.port)
          case .waiting(let error):
            NSLog("iPhone link listener waiting: %@", "\(error)")
            self.listenerWaiting(error)
          case .failed(let error):
            NSLog("iPhone link listener failed: %@", "\(error)")
            if Self.isPolicyDenied(error) { self.setNetworkDenied(true) }
            self.listener = nil
            self.listening = false
            l.cancel()
            // Someone else may have taken the port meanwhile; the iPhone finds the Mac via Bonjour on the new one too.
            if retry && self.port != .any {
              self.port = .any
              self.startListener(retry: false)
            } else {
              self.failed = true
              self.onListening?(nil)
              self.flush(false)
              self.onListenerFailed?()
            }
          default: break
          }
        }
      }
      // A connection from a listener that ended meanwhile is closed.
      l.onConnection = { [weak self, weak l] c in
        guard let self else {
          c.cancel()
          return
        }
        self.queue.sync {
          guard self.enabled, let l, self.listener === l else {
            c.cancel()
            return
          }
          self.attach(c)
        }
      }
      listener = l
      l.start()
    } catch {
      NSLog("iPhone link listener: %@", error.localizedDescription)
      failed = true
      onListening?(nil)
      flush(false)
      onListenerFailed?()
    }
  }

  /// The listener waits; without Local Network it does not accept, and a restart after permission must replace it.
  private func listenerWaiting(_ error: NWError) {
    if Self.isPolicyDenied(error) {
      listening = false
      setNetworkDenied(true)
    }
  }

  /// Waiting state of the current listener, as Network.framework reports it.
  func handleListenerWaiting(_ error: NWError) { sync { if listener != nil { listenerWaiting(error) } } }

  private func setNetworkDenied(_ denied: Bool) {
    guard networkDenied != denied else { return }
    networkDenied = denied
    onLocalNetworkDenied?(denied)
  }

  private func flush(_ ok: Bool) {
    let w = waiters
    waiters.removeAll()
    for f in w { f(ok) }
  }

  // MARK: Connections

  private func attach(_ c: LinkConnection) {
    guard connections.count < Self.maxConnections else {
      c.cancel()
      return
    }
    nextToken += 1
    let id = nextToken
    c.receiveBudget = Self.receiveBudget
    connections[id] = Connection(link: c)
    c.onFrame = { [weak self] frame in self?.queue.async { self?.handle(frame, id: id) } }
    // Callbacks hold only the ID; the connection must not hold itself.
    c.onClose = { [weak self] _ in
      self?.queue.async {
        guard let self else { return }
        let peer = self.connections[id]?.peer
        self.connections[id] = nil
        // lastSeen is updated when a verified connection ends too, not only when it starts.
        if let peer {
          if self.isValid(peer) { self.store.lastSeen[peer.deviceID] = Date() }
          self.notifyDevicesChanged()
        }
        if let p = self.pendingPair, p.token == id {
          self.pendingPair = nil
          self.notifyPairingEnded(p.ended)
        }
        if self.confirming?.token == id { self.abortConfirmation(nil) }
      }
    }
    armAuthTimeout(id)
  }

  /// An unverified connection is closed after the timeout; pairing is exempt, the timeout runs again after it ends.
  private func armAuthTimeout(_ id: Int) {
    queue.asyncAfter(deadline: .now() + Self.authTimeout) { [weak self] in
      guard let self, let conn = self.connections[id], conn.peer == nil, !conn.pairing else { return }
      conn.link.cancel()
    }
  }

  private func handle(_ frame: Frame, id: Int) {
    guard let conn = connections[id], !conn.rejected else { return }
    let seq = conn.received
    connections[id]?.received += 1
    switch frame.message {
    case .pairRequest(let r):
      complete(seq, id: id)
      pairRequest(r, id: id)
    case .pairConfirmed:
      complete(seq, id: id)
      phoneConfirmed(id)
    case .hello(let h):
      complete(seq, id: id)
      hello(h, id: id)
    default:
      // The device may have been removed meanwhile.
      guard let peer = conn.peer, isValid(peer) else {
        complete(seq, id: id)
        reject(id, .notPaired)
        return
      }
      guard let onRequest else {
        complete(seq, id: id)
        return
      }
      onRequest(frame, peer) { [weak self] in self?.queue.async { self?.complete(seq, id: id) } }
    }
  }

  /// The frame is done; the connection gets the budget back for a contiguous run from the oldest.
  private func complete(_ seq: Int, id: Int) {
    // Edit in place in the record; a copy would copy the set on every frame.
    guard let released = connections[id]?.released, seq >= released else { return }
    connections[id]!.completed.insert(seq)
    while connections[id]!.completed.remove(connections[id]!.released) != nil {
      connections[id]!.released += 1
      connections[id]!.link.processed()
    }
  }

  private func pairRequest(_ r: PairRequest, id: Int) {
    guard let c = connections[id]?.link else { return }
    guard let invite, r.inviteID == invite.inviteID else {
      reject(id, .inviteUsed)
      return
    }
    guard !invite.isExpired() else {
      reject(id, .inviteExpired)
      return
    }
    guard !inviteUsed, confirming == nil, pendingPair == nil else {
      reject(id, .inviteUsed)
      return
    }
    let macNonce = LinkCrypto.randomBytes(16)
    let ephemeral = Curve25519.KeyAgreement.PrivateKey()
    let macKey = ephemeral.publicKey.rawRepresentation
    guard
      let deviceKey = try? LinkCrypto.deviceKey(
        privateKey: ephemeral, peerKey: r.phoneKey, secret: invite.secret, phoneKey: r.phoneKey, macKey: macKey)
    else {
      reject(id, .malformed)
      return
    }
    let code = LinkCrypto.verificationCode(
      secret: invite.secret, phoneNonce: r.phoneNonce, macNonce: macNonce, phoneKey: r.phoneKey, macKey: macKey)
    connections[id]?.pairing = true
    pendingPair = PendingPair(
      token: id, link: c, request: r, inviteID: invite.inviteID, deviceKey: deviceKey, code: code)
    c.send(Frame(.pairChallenge(macNonce: macNonce, macKey: macKey)))
    onPairingRequest?(
      LinkPairingRequest(phoneID: r.phoneID, phoneName: r.phoneName, code: code, inviteID: invite.inviteID))
  }

  private func hello(_ h: Hello, id: Int) {
    guard var conn = connections[id] else { return }
    let c = conn.link
    guard h.version == linkProtocolVersion else {
      // Only for the list in the window; the ID is not verified yet, so no other effect.
      if devices.contains(where: { $0.id == h.deviceID }),
        let side = LinkOutdated.between(phone: h.version, mac: linkProtocolVersion)
      {
        outdated[h.deviceID] = side
        notifyDevicesChanged()
      }
      reject(id, .versionMismatch)
      return
    }
    guard let device = devices.first(where: { $0.id == h.deviceID }) else {
      reject(id, .notPaired)
      return
    }
    if let proof = h.proof, let nonce = conn.nonce {
      conn.nonce = nil
      guard LinkCrypto.verify(proof: proof, deviceKey: device.key, nonce: nonce, deviceID: device.id) else {
        reject(id, .badProof)
        return
      }
      // The iPhone uses the new key only after the confirmation is sent; logging in with it replaces the confirmation if that was lost.
      if let pending = confirming, pending.device == device {
        guard pending.sent else {
          reject(id, .badProof)
          return
        }
        connections[id] = conn
        phoneConfirmed(pending.token)
        // The confirmation may have closed or changed the connection; continue with the current record.
        guard confirming == nil, isCurrent(device), let current = connections[id], current.peer == nil, !current.pairing
        else {
          reject(id, .badProof)
          return
        }
        conn = current
      }
      conn.peer = LinkPeer(deviceID: device.id, deviceName: device.name, link: c, key: device.key)
      connections[id] = conn
      outdated[device.id] = nil
      store.lastSeen[device.id] = Date()
      notifyDevicesChanged()
      c.send(Frame(.ready(macID: store.macID, macName: macName)))
    } else {
      let nonce = LinkCrypto.randomBytes(16)
      conn.nonce = nonce
      connections[id] = conn
      c.send(Frame(.challenge(nonce: nonce)))
    }
  }

  /// A verified connection is valid only while the iPhone has the same key.
  private func isValid(_ peer: LinkPeer) -> Bool {
    if devices.contains(where: { $0.id == peer.deviceID && $0.key == peer.key }) { return true }
    return confirming.map { $0.device.id == peer.deviceID && $0.previous?.key == peer.key } ?? false
  }

  /// Closes verified connections of removed iPhones and connections with a replaced key.
  private func closeStale() {
    for (id, conn) in connections {
      if let peer = conn.peer, !isValid(peer) {
        connections[id] = nil
        conn.link.cancel()
      }
    }
  }

  private func endPendingPair(_ code: LinkErrorCode) {
    guard let p = pendingPair else { return }
    pendingPair = nil
    reject(p.token, code)
    endPairing(p.token, p.ended)
  }

  /// A rejected connection processes nothing more; it closes after the error is sent.
  private func reject(_ id: Int, _ code: LinkErrorCode) {
    guard let c = connections[id]?.link else { return }
    connections[id]?.rejected = true
    // On a version mismatch the Mac tells its own version, so the iPhone knows which app to update.
    c.send(Frame(.error(code, macVersion: code == .versionMismatch ? linkProtocolVersion : nil))) { _ in c.cancel() }
  }

  private func digits(_ s: String) -> String { s.filter(\.isNumber) }
}
