import BridgeWire
import CryptoKit
import Foundation
import Network
import ScreenshotNoteLink
import SystemConfiguration

/// Spárovaný iPhone. Klíč je tajný.
struct LinkDevice: Equatable {
  let id: UUID
  var name: String
  var key: Data
  var pairedAt: Date
}

/// Spárované iPhony a stálé ID Macu. Volá se jen z fronty hosta.
protocol LinkDeviceStore: AnyObject {
  var macID: UUID { get }
  func load() throws -> [LinkDevice]
  /// Selhání zápisu musí párování zastavit.
  func save(_ devices: [LinkDevice]) throws
  /// Poslední ověřené spojení každého iPhonu.
  var lastSeen: [UUID: Date] { get set }
}

/// Zařízení jen v paměti, pro testy a export designu.
final class MemoryLinkDeviceStore: LinkDeviceStore {
  let macID: UUID
  private var devices: [LinkDevice] = []
  var lastSeen: [UUID: Date] = [:]
  /// Další zápisy nebo načtení selžou (test).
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

/// Stav spárovaného iPhonu pro seznam v okně.
struct LinkDeviceStatus: Equatable {
  let id: UUID
  let name: String
  let pairedAt: Date
  let lastSeen: Date?
  /// Má teď ověřené spojení.
  let connected: Bool
  /// Poslední pokus o spojení skončil nesouhlasem verzí.
  let outdated: LinkOutdated?
}

/// Ověřené spojení s iPhonem.
final class LinkPeer: @unchecked Sendable {
  let deviceID: UUID
  let deviceName: String
  fileprivate let link: LinkConnection
  /// Klíč, kterým se spojení ověřilo; po jeho výměně nebo vrácení spojení končí.
  fileprivate let key: Data
  fileprivate init(deviceID: UUID, deviceName: String, link: LinkConnection, key: Data) {
    self.deviceID = deviceID
    self.deviceName = deviceName
    self.link = link
    self.key = key
  }
  func send(_ frame: Frame) { link.send(frame) }
  /// `sent` až po zpracování odeslání sítí, na hlavní frontě; `false` = odeslání selhalo.
  func send(_ frame: Frame, sent: @escaping (Bool) -> Void) {
    link.send(frame) { error in DispatchQueue.main.async { sent(error == nil) } }
  }
  func close() { link.cancel() }
}

/// iPhone čeká na potvrzení kódu na Macu.
/// Který požadavek párování skončil.
struct LinkPairingEnded: Equatable {
  let phoneID: UUID
  let inviteID: UUID
}

/// `inviteID` váže požadavek na QR kód, ze kterého přišel.
struct LinkPairingRequest: Equatable {
  let phoneID: UUID
  let phoneName: String
  let code: String
  var inviteID: UUID? = nil
}

/// Listener pro iPhony: Bonjour `_snlink._tcp` i peer-to-peer, ověření zařízení a párování.
/// Stav žije na sériové frontě `queue`; zpětná volání běží na ní.
final class LinkHost: @unchecked Sendable {
  static let shared = LinkHost(store: KeychainLinkDeviceStore.standard(), macName: LinkHost.computerName())
  /// Rozpracované rámce jednoho spojení; nad limitem se nečte.
  static let receiveBudget = 8 << 20
  static let maxConnections = 8
  /// Neověřené spojení se zavře; čekající párování ne, to má vlastní platnost pozvánky.
  static let authTimeout: TimeInterval = 15
  static let confirmTimeout: TimeInterval = 30
  /// Na potvrzení kódu na iPhonu (uživatel ho může číst až po Macu); iPhone čeká déle (`LinkTiming.pairConfirmGuard`).
  static let phoneConfirmTimeout: TimeInterval = LinkTiming.pairConfirmTimeout

  let queue = DispatchQueue(label: AppEnvironment.current.identifier("link-host"))
  let store: LinkDeviceStore
  let macName: String
  let advertise: Bool

  /// Požadavek ověřeného iPhonu, v pořadí příchodu. `done` se volá jednou, až rámec není potřeba.
  var onRequest: ((Frame, LinkPeer, _ done: @escaping () -> Void) -> Void)?
  var onPairingRequest: ((LinkPairingRequest) -> Void)?
  /// Párování skončilo bez spárování (odpojení, nová pozvánka, odmítnutí).
  /// Nese iPhone a pozvánku ukončeného požadavku.
  var onPairingEnded: ((LinkPairingEnded) -> Void)?
  var onPaired: ((LinkDevice) -> Void)?
  /// Listener přijímá (port), nebo neběží (nil).
  var onListening: ((NWEndpoint.Port?) -> Void)?
  /// Systém zamítl přístup k místní síti (true), nebo listener zase běží (false).
  var onLocalNetworkDenied: ((Bool) -> Void)?
  /// Listener se nepodařilo spustit ani znovu.
  var onListenerFailed: (() -> Void)?

  /// `received`/`released`: pořadí rámců; limit se uvolňuje jen za souvislou řadu hotových.
  /// `pairing`: spojení párování nepodléhá limitu na ověření, dokud párování neskončí.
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
  /// Klíčenka se nenačetla; do dalšího úspěšného načtení se nepáruje.
  private var loadFailed = false
  private var retryingLoad = false
  private var loadRetryDelay: TimeInterval = 60
  /// Poslední potvrzení selhalo na zápisu zařízení.
  private var saveFailed = false
  /// iPhony, jejichž poslední pokus o spojení měl jinou verzi protokolu.
  private var outdated: [UUID: LinkOutdated] = [:]
  private var invite: PairingInvite?
  private var inviteUsed = false
  private var pendingPair: PendingPair?
  /// Potvrzené párování čeká na restart listeneru a odeslání pairAccepted; další párování počká.
  /// Do úspěchu platí pro už otevřená spojení i předchozí klíč.
  private struct Confirming {
    let token: Int
    let device: LinkDevice
    let previous: LinkDevice?
    let inviteID: UUID
    var sent = false
    var accepted = false
  }
  private var confirming: Confirming?
  /// Klíčem je pořadové číslo spojení; adresa objektu se může po uvolnění opakovat.
  private var connections: [Int: Connection] = [:]
  private var nextToken = 0
  private var listener: LinkListener?
  /// Listener, jehož zrušení se čeká, než se port uvolní.
  private var retiring: LinkListener?
  private var port: NWEndpoint.Port = .any
  /// Starý listener se ruší; nový se spustí až po uvolnění portu.
  private var stopping = false
  /// Aktuální listener je ve stavu ready.
  private var listening = false
  private var waiters: [(Bool) -> Void] = []
  private var enabled = false
  private var networkDenied = false
  /// Poslední pokus o listener selhal a další neběží.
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
  /// Veřejné metody jdou volat i ze zpětných volání, která už běží na frontě.
  private func sync<T>(_ work: () -> T) -> T {
    DispatchQueue.getSpecific(key: onQueue) != nil ? work() : queue.sync(execute: work)
  }

  static func computerName() -> String { (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac" }

  /// Stálé ID tohoto Macu; iPhone podle něj Mac pozná.
  static func standardMacID(defaults: UserDefaults = .standard) -> UUID {
    let key = "linkMacID"
    if let raw = defaults.string(forKey: key), let id = UUID(uuidString: raw) { return id }
    let id = UUID()
    defaults.set(id.uuidString, forKey: key)
    return id
  }

  // MARK: Řízení

  /// Spustí listener, pokud je komu naslouchat; jinak čeká na párování.
  func start() {
    queue.async { [self] in
      enabled = true
      reloadIfNeeded()
      refresh()
    }
  }

  /// Klíčenka mohla být při spuštění nedostupná; zkusí ji načíst znovu.
  private func reloadIfNeeded() {
    guard loadFailed else { return }
    do {
      devices = try store.load()
      loadFailed = false
      notifyDevicesChanged()
    } catch {
      NSLog("Screenshot Note: paired iPhones could not be loaded: %@", String(describing: error))
      // Odmítnutý přístup se znovu nezkouší, jinak by se dotaz Klíčenky opakoval; zbytek s rostoucím odstupem.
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
        // Listener se mění jen po úspěšném načtení.
        if !self.loadFailed { self.refresh() }
      }
    }
  }

  /// Uloží zařízení; chybu zapíše do logu, ať jde dohledat.
  /// `including`: zařízení čekající na potvrzení iPhonu se uloží jen tady; jinak jde na disk jeho předchozí stav.
  private func persist(_ list: [LinkDevice], including confirmed: LinkDevice? = nil) -> Bool {
    // Nenačtený seznam by přepsal uložené klíče.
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
      // Při ukončení appky se zavření spojení už nezpracuje; poslední spojení se zapíše tady.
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
  /// Spojení pořád patří spárovanému iPhonu s tímtéž klíčem.
  func isAuthorized(_ peer: LinkPeer) -> Bool {
    sync { isValid(peer) && connections.values.contains { $0.peer === peer && !$0.rejected } }
  }
  /// Spárované iPhony s posledním spojením, v pořadí spárování.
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
  /// Poslední potvrzení se nepovedlo uložit do Klíčenky.
  var pairingSaveFailed: Bool { sync { saveFailed } }
  var listeningPort: NWEndpoint.Port? { sync { listening ? port : nil } }
  var localNetworkDenied: Bool { sync { networkDenied } }
  /// Listener selhal a od té doby se znovu nespouštěl.
  var listenerFailed: Bool { sync { failed } }

  /// Obsluha požadavků ověřených iPhonů; nastavuje se na frontě hosta.
  func handleRequests(_ handler: ((Frame, LinkPeer, _ done: @escaping () -> Void) -> Void)?) {
    sync { onRequest = handler }
  }

  /// Obsluha párování pro okno; nastavuje se na frontě hosta, nil ji odebere.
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

  /// Zamítnutý přístup k místní síti hlásí Bonjour jako PolicyDenied.
  static func isPolicyDenied(_ error: NWError) -> Bool {
    if case .dns(let code) = error { return code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) }
    return false
  }

  /// Znovu spustí listener, který skončil nebo čeká na Místní síť; klíče a pozvánka zůstávají.
  func restartListener() {
    queue.async { [self] in
      guard enabled, !stopping else { return }
      if listener == nil { startListener() } else if networkDenied { refresh() }
    }
  }

  /// Nová pozvánka do QR kódu; předchozí a čekající párování končí.
  func openPairing() -> PairingInvite {
    sync {
      endPendingPair(.inviteExpired)
      saveFailed = false
      reloadIfNeeded()
      let fresh = PairingInvite(macID: store.macID, macName: macName)
      invite = fresh
      inviteUsed = false
      refresh()
      // Po vypršení pozvánky zmizí její klíč z listeneru.
      queue.asyncAfter(deadline: .now() + PairingInvite.lifetime + 1) { [weak self] in
        guard let self, self.invite?.inviteID == fresh.inviteID else { return }
        // Použitá pozvánka už klíč v listeneru nemá; restart by zbytečně odmítl připojení.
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
      // Použitá pozvánka už klíč v listeneru nemá; restart by odmítl první připojení nového iPhonu.
      let live = invite != nil && !inviteUsed
      invite = nil
      endPendingPair(.inviteExpired)
      if live { refresh() }
    }
  }

  /// Schválí jen zobrazený požadavek: tentýž iPhone i kód.
  @discardableResult func confirmPairing(_ request: LinkPairingRequest) -> Bool {
    sync {
      guard let p = pendingPair, p.request.phoneID == request.phoneID,
        request.inviteID.map({ $0 == p.inviteID }) ?? true
      else { return false }
      return confirmPairing(code: request.code)
    }
  }

  /// Potvrzení musí jmenovat zobrazený kód. Vrací false, když kód nesedí nebo párování už neplatí.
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
      // Spojení se starým klíčem končí až po úspěchu; při selhání zůstane platný starý klíč.
      var next = devices
      next.removeAll { $0.id == r.phoneID }
      next.append(device)
      // Nový klíč zatím jen v paměti; uloží se, až kód potvrdí i iPhone (ukončení appky ho tak neztratí napůl).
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
      // Restart listeneru nesmí potvrzení blokovat donekonečna.
      queue.asyncAfter(deadline: .now() + Self.confirmTimeout) { [weak self] in
        if let c = self?.confirming, c.token == p.token, !c.accepted { self?.abortConfirmation(.inviteExpired) }
      }
      let macID = store.macID
      let macName = macName
      // Klíč platí dřív, než se iPhone dozví, že je spárovaný.
      refresh { [weak self] ok in
        // Potvrzení mohlo mezitím skončit zavřením spojení.
        guard let self, self.confirming?.token == p.token else { return }
        guard ok, self.listening, self.isCurrent(device) else {
          self.abortConfirmation(.inviteExpired)
          return
        }
        // iPhone může potvrdit dřív, než doběhne dokončení odeslání.
        self.confirming?.sent = true
        p.link.send(Frame(.pairAccepted(PairAccepted(macID: macID, macName: macName)))) { [weak self] error in
          self?.queue.async {
            guard let self, self.confirming?.token == p.token else { return }
            if error != nil {
              self.abortConfirmation(nil)
              return
            }
            // Klíč platí, až kód potvrdí i iPhone; odmítnutí nebo zavření spojení vrátí předchozí klíč.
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

  /// iPhone potvrdil kód: párování platí.
  private func phoneConfirmed(_ id: Int) {
    guard let c = confirming, c.token == id, c.sent else {
      reject(id, .malformed)
      return
    }
    // Bez uloženého klíče by se iPhone po restartu nepřipojil; párování se nepotvrdí.
    guard isCurrent(c.device), persist(devices, including: c.device) else {
      saveFailed = true
      abortConfirmation(.inviteExpired)
      return
    }
    confirming = nil
    // iPhone si klíč uloží až po tomto potvrzení.
    connections[id]?.link.send(Frame(.pairFinished))
    finishPairing(id)
    // Spojení se starým klíčem téhož iPhonu končí.
    closeStale()
    // Zařízení mohlo být mezitím odebrané nebo znovu spárované.
    if isCurrent(c.device) { onPaired?(c.device) }
  }

  /// Párování se nepovedlo: předchozí klíč zpět, spojení párování končí.
  private func abortConfirmation(_ code: LinkErrorCode?) {
    guard let c = confirming else { return }
    confirming = nil
    rollback(c.device, to: c.previous)
    if let code { reject(c.token, code) }
    endPairing(c.token, LinkPairingEnded(phoneID: c.device.id, inviteID: c.inviteID))
  }

  /// Až po dokončení operace; zpětné volání smí hned otevřít nové párování.
  private func notifyPairingEnded(_ ended: LinkPairingEnded) {
    queue.async { [weak self] in self?.onPairingEnded?(ended) }
  }

  private func isCurrent(_ device: LinkDevice) -> Bool { devices.first { $0.id == device.id } == device }

  /// Párování skončilo bez spárování; spojení už nemá výjimku z limitu na ověření.
  private func endPairing(_ token: Int, _ ended: LinkPairingEnded) {
    finishPairing(token)
    notifyPairingEnded(ended)
  }

  private func finishPairing(_ token: Int) {
    guard connections[token]?.pairing == true else { return }
    connections[token]?.pairing = false
    armAuthTimeout(token)
  }

  /// Vrátí předchozí klíč iPhonu, pokud mezitím nepřišlo jiné párování nebo odebrání.
  private func rollback(_ device: LinkDevice, to previous: LinkDevice?) {
    guard let i = devices.firstIndex(where: { $0.id == device.id }), devices[i] == device else { return }
    if let previous { devices[i] = previous } else { devices.remove(at: i) }
    // V paměti platí vrácený stav i při chybě zápisu; nový klíč iPhone nedostal.
    _ = persist(devices)
    notifyDevicesChanged()
    closeStale()
    refresh()
  }

  /// Odmítne jen zobrazený požadavek; jiný čekající iPhone zůstane.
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

  /// Odebere iPhone; jeho otevřená spojení končí hned. False: Klíčenka zápis odmítla, po restartu by se vrátil.
  @discardableResult func revoke(_ deviceID: UUID) -> Bool {
    sync {
      devices.removeAll { $0.id == deviceID }
      let saved = persist(devices)
      outdated[deviceID] = nil
      store.lastSeen[deviceID] = nil
      defer { notifyDevicesChanged() }
      // Rozběhnuté párování téhož iPhonu končí bez vracení klíče.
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

  /// Na hlavní frontě: pozorovatel čte hosta a fronta hosta nesmí čekat na hlavní vlákno.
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

  /// Listener s aktuálními klíči na stejném portu. Restarty jdou za sebou; `ready` dostane výsledek.
  private func refresh(_ ready: ((Bool) -> Void)? = nil) {
    if let ready { waiters.append(ready) }
    // Nový listener vznikne po zrušení starého, s klíči platnými v tu chvíli.
    if stopping { return }
    if let old = listener {
      // Zrušení hlásí stavový handler listeneru; ten se po startu nemění.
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
    // Poslední známé zamítnutí zůstává; smaže ho až připravený listener.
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
            // Čekatelé dřív než zpětné volání, které může listener hned restartovat.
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
            // Port mohl mezitím obsadit někdo jiný; iPhone najde Mac přes Bonjour i na novém.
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
      // Spojení od listeneru, který mezitím skončil, se zavře.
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

  /// Listener čeká; bez Místní sítě nepřijímá a restart po povolení ho musí vyměnit.
  private func listenerWaiting(_ error: NWError) {
    if Self.isPolicyDenied(error) {
      listening = false
      setNetworkDenied(true)
    }
  }

  /// Stav čekání aktuálního listeneru, jak ho hlásí Network.framework.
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

  // MARK: Spojení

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
    // Zpětná volání drží jen ID; spojení samo sebe nesmí držet.
    c.onClose = { [weak self] _ in
      self?.queue.async {
        guard let self else { return }
        let peer = self.connections[id]?.peer
        self.connections[id] = nil
        // Poslední spojení je konec ověřeného spojení, ne jeho začátek.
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

  /// Neověřené spojení se po limitu zavře; párování má výjimku, po jeho konci běží limit znovu.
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
      // Zařízení mohlo být mezitím odebrané.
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

  /// Rámec je hotový; spojení dostane zpět limit za souvislou řadu od nejstaršího.
  private func complete(_ seq: Int, id: Int) {
    // Úprava přímo v záznamu; kopie by množinu kopírovala při každém rámci.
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
      // Jen pro seznam v okně; ID ještě není ověřené, proto žádný jiný dopad.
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
      // Nový klíč iPhone použije až po odeslání potvrzení; přihlášení jím potvrzení nahradí, kdyby se ztratilo.
      if let pending = confirming, pending.device == device {
        guard pending.sent else {
          reject(id, .badProof)
          return
        }
        connections[id] = conn
        phoneConfirmed(pending.token)
        // Potvrzení mohlo spojení zavřít nebo změnit; dál se pracuje s aktuálním záznamem.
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

  /// Ověřené spojení platí, jen dokud iPhone má tentýž klíč.
  private func isValid(_ peer: LinkPeer) -> Bool {
    if devices.contains(where: { $0.id == peer.deviceID && $0.key == peer.key }) { return true }
    return confirming.map { $0.device.id == peer.deviceID && $0.previous?.key == peer.key } ?? false
  }

  /// Zavře ověřená spojení odebraných iPhonů a spojení s vyměněným klíčem.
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

  /// Odmítnuté spojení už nic dalšího nezpracuje; zavře se po odeslání chyby.
  private func reject(_ id: Int, _ code: LinkErrorCode) {
    guard let c = connections[id]?.link else { return }
    connections[id]?.rejected = true
    // U nesouhlasu verzí Mac řekne svou, iPhone pak ví, kterou appku aktualizovat.
    c.send(Frame(.error(code, macVersion: code == .versionMismatch ? linkProtocolVersion : nil))) { _ in c.cancel() }
  }

  private func digits(_ s: String) -> String { s.filter(\.isNumber) }
}
