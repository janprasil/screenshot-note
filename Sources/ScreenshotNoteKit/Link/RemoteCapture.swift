import AppKit
import CoreGraphics
import ScreenshotNoteLink

/// Displej, jak ho vidí vzdálená spoušť.
struct RemoteDisplay: Equatable {
  let id: CGDirectDisplayID
  let name: String
  /// Globální body Quartz.
  let bounds: CGRect
  let pixelWidth: Int
  let pixelHeight: Int
  /// Displej spí; snímek by byl černý.
  var asleep = false
  func info(thumbnail: Data?) -> DisplayInfo {
    DisplayInfo(id: id, name: name, width: pixelWidth, height: pixelHeight, thumbnail: thumbnail)
  }
}

/// Stav Macu pro vzdálenou spoušť; testy ho nahradí.
protocol RemoteCaptureSystem: AnyObject {
  func displays() -> [RemoteDisplay]
  var isLocked: Bool { get }
  /// Roste s každým zamčením obrazovky; zachytí i zamčení a odemčení mezi dvěma dotazy.
  var lockCount: Int { get }
  /// Roste s každou změnou rozložení displejů; výřez podle bounds pak nemusí sedět.
  var layoutCount: Int { get }
  var hasScreenAccess: Bool { get }
  /// Displej nebo jeho výřez (bounds) do souboru; `completion` na hlavní frontě.
  func capture(_ display: RemoteDisplay, to file: URL, completion: @escaping (Bool) -> Void)
}

/// Skutečný Mac: displeje z CoreGraphics, snímek přes snímací pipeline appky.
final class LiveRemoteCaptureSystem: RemoteCaptureSystem {
  private(set) var lockCount = 0
  private(set) var layoutCount = 0
  private var observer: NSObjectProtocol?
  private var switchObserver: NSObjectProtocol?
  init() {
    observer = DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
    ) { [weak self] _ in self?.lockCount += 1 }
    // Přepnutí na jiného uživatele je pro snímání totéž co zamčení, i když se vrátí zpět.
    switchObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in self?.lockCount += 1 }
    // Systém volá i před změnou rozložení; počítadlo stačí zvednout při každém volání.
    CGDisplayRegisterReconfigurationCallback(
      { _, _, context in
        guard let context else { return }
        let system = Unmanaged<LiveRemoteCaptureSystem>.fromOpaque(context).takeUnretainedValue()
        DispatchQueue.main.async { system.layoutCount += 1 }
      }, Unmanaged.passUnretained(self).toOpaque())
  }
  func displays() -> [RemoteDisplay] {
    var names: [CGDirectDisplayID: String] = [:]
    for screen in NSScreen.screens {
      if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
        names[number.uint32Value] = screen.localizedName
      }
    }
    return Self.onlineDisplays().enumerated().map { index, id in
      let mode = CGDisplayCopyDisplayMode(id)
      let bounds = CGDisplayBounds(id)
      return RemoteDisplay(
        id: id, name: names[id] ?? L("link.remote.display") + " \(index+1)", bounds: bounds,
        pixelWidth: mode?.pixelWidth ?? Int(bounds.width), pixelHeight: mode?.pixelHeight ?? Int(bounds.height),
        asleep: CGDisplayIsAsleep(id) != 0)
    }
  }
  /// Připojené displeje včetně spících; zrcadlené kopie vynechá.
  static func onlineDisplays() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
    return ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
  }
  /// Zamčená obrazovka nebo uživatel mimo konzoli (přepnutý účet).
  var isLocked: Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
    if session["CGSSessionScreenIsLocked"] as? Bool == true { return true }
    return session[kCGSessionOnConsoleKey as String] as? Bool == false
  }
  /// Jen zjištění; žádost o oprávnění by na Macu otevřela dialog bez uživatele u něj.
  var hasScreenAccess: Bool { CGPreflightScreenCaptureAccess() }
  func capture(_ display: RemoteDisplay, to file: URL, completion: @escaping (Bool) -> Void) {
    ScreenCapture.captureDisplay(bounds: display.bounds, to: file, completion: completion)
  }
}

/// Vzdálená spoušť z iPhonu: seznam displejů s náhledy a snímek displeje nebo jeho výřezu.
/// Běží na hlavní frontě.
final class RemoteCaptureService {
  /// Každý proces appky má vlastní složku; pojmenovanou podle PID, aby šly poznat složky ukončených instancí.
  static let shared = RemoteCaptureService(
    system: LiveRemoteCaptureSystem(),
    staging: FileManager.default.temporaryDirectory.appendingPathComponent("ScreenshotNote-Remote")
      .appendingPathComponent(String(ProcessInfo.processInfo.processIdentifier)))
  /// Delší strana náhledu v pixelech.
  static let thumbnailPixels = 320
  /// Nejvýš tolik čekatelů na jeden seznam displejů; další dostanou seznam bez náhledů.
  static let maxDisplayWaiters = 8
  /// Snímek, který čekal ve frontě déle, už nezačne; iPhone na výsledek čeká 20 s a snímek trvá až 10 s.
  static let queueLimit: TimeInterval = 8
  /// Pod touto volnou kapacitou disku se další snímek nepřijme.
  static let minimumFreeBytes: Int64 = 512 << 20

  let system: RemoteCaptureSystem
  /// Snímky sérií, dokud je appka neuloží do relace.
  let staging: URL
  /// Místní snímek nebo záznam právě běží.
  var isBusy: () -> Bool = { false }
  /// Vzdálený snímek začal (true) nebo skončil; místní snímání mezitím čeká.
  var onCapturing: (Bool) -> Void = { _ in }
  /// Monotónní čas; posun systémových hodin nesmí zastavit spoušť ani úklid.
  var now: () -> Date = { Date(timeIntervalSinceReferenceDate: RemoteCaptureService.uptime()) }
  /// Monotónní čas včetně spánku Macu; iPhone mezitím čeká dál.
  static func uptime() -> TimeInterval { ScreenCapture.uptime() }
  /// Na seznam displejů iPhone čeká `LinkTiming.requestTimeout`; odpověď musí odejít dřív, i když požadavek čekal ve frontě.
  static let listBudget: TimeInterval = LinkTiming.requestTimeout - 3
  /// Zámek, kterým tahle instance drží svou složku; úklid jiných instancí ji tak nesmaže.
  private var ownerLock: Int32 = -1
  /// Připojená instance snímá jen do složky, kterou drží zamčenou.
  private var ownsStaging: Bool { !attached || ownerLock >= 0 }
  /// Na výsledek snímku iPhone čeká `LinkTiming.captureTimeout`; rezerva na ukončení procesu a odpověď.
  static let captureBudget: TimeInterval = LinkTiming.captureTimeout - 3
  /// Nejdelší možná práce na požadavku včetně odeslání; pak se spojení zavře a fronta jde dál.
  static let requestLimit: TimeInterval = 30
  /// iPhone na výsledek dávky čeká `LinkTiming.batchEndTimeout`; Mac skončí o 5 s dřív.
  static let batchEndLimit: TimeInterval = LinkTiming.batchEndTimeout - 5
  /// iPhone na seznam čeká `LinkTiming.requestTimeout`; po této době už odpověď nepřijde včas.
  static let uncorrelatedExpiry: TimeInterval = LinkTiming.requestTimeout - 2
  static func isUncorrelated(_ message: LinkMessage) -> Bool {
    switch message {
    case .listDisplays, .listLibrary: return true
    default: return false
    }
  }
  /// Jak dlouho snímek čeká na svůj náhled, než odejde bez něj.
  static let thumbnailWait: TimeInterval = 3
  /// Náhledy displejů se znovu snímají nejdřív po této době; mezitím se vrací uložené.
  /// Náhledy se snímají nejvýš jednou za 30 s; častější žádosti dostanou uložené.
  var thumbnailReuse: TimeInterval = 30
  /// Nejvýš tolik bajtů snímků čeká v dočasné složce.
  var stagingBudget: Int64 = 2 << 30
  /// Série bez nového snímku se po této době uloží a zahodí; iPhone ji zapomene dřív (`LinkTiming.phoneSeriesLifetime`).
  var seriesLifetime: TimeInterval = LinkTiming.remoteSeriesLifetime
  /// Nejvýš tolik rozpracovaných sérií; nejstarší ustoupí.
  var maxSeries = 20
  /// Nejvýš tolik snímků v jedné sérii.
  var maxShotsPerSeries = 500

  private struct SeriesKey: Hashable {
    let device: UUID
    let series: UUID
  }
  /// Hotová série předaná k uložení; `directory` od té chvíle patří příjemci.
  struct Handover {
    let device: UUID
    let series: UUID
    let target: SessionRef
    let files: [URL]
    let directory: URL
    let open: Bool
    var keys: [String] = []
    var notes: [String: String] = [:]
    var fileKeys: [String: String] = [:]
  }
  /// Dávky z Fotek iPhonu; záznamy jsou v Application Support, test si podstrčí vlastní složku.
  var batches = RemoteBatchReceiver(
    root: draftRoot.deletingLastPathComponent().appendingPathComponent("iPhone Batches", isDirectory: true))
  /// Knihovna pro iPhone; bez appky prázdná.
  var library: () -> LibrarySnapshot = { LibrarySnapshot(sessions: [], folders: []) }
  /// Cíl první fotky série musí na Macu existovat nebo jít založit.
  var acceptsTarget: (SessionRef) -> Bool = { _ in true }
  /// Uložení série do relace: Dokončit na iPhonu (`open`), nečinnost nebo ukončení appky. Bez příjemce se série smaže.
  var deliver: ((Handover) -> Void)?
  /// Potvrzení snímku na Macu; odpověď do `within` sekund, jinak se bere jako odmítnutí. Nil = bez potvrzování.
  var confirm: ((_ device: UUID, _ within: TimeInterval, _ answer: @escaping (Bool) -> Void) -> Void)?
  /// Zda se tenhle iPhone teď musí ptát; bez dotazu se potvrzení přeskočí.
  var needsConfirmation: (UUID) -> Bool = { _ in true }
  /// Na Macu je otevřený dotaz na povolení snímku.
  var isAsking: () -> Bool = { false }
  /// Snímek je v sérii: indikátor a zvuk závěrky.
  /// iPhone dostal náhledy displejů; Mac to ukáže (náhled je snímek obrazovky v malém).
  var previewTaken: (_ device: UUID) -> Void = { _ in }
  var shotTaken: (_ device: UUID, _ series: UUID, _ index: Int, _ target: SessionRef) -> Void = { _, _, _, _ in }
  /// Na odpověď z Macu zbude tolik času před limitem iPhonu, aby se stihl snímek i náhled.
  static let captureReserve: TimeInterval = 6
  /// Nejdéle čekání na potvrzení na Macu.
  static let confirmLimit: TimeInterval = 10
  /// Série, která čeká na dokončení rozběhnutého snímku.
  private var finishAfterShot: Set<SeriesKey> = []
  /// Cíl platí od prvního snímku série.
  private struct Series {
    let target: SessionRef
    let directory: URL
    var files: [URL]
    var lastShot: Date
    var bytes: Int64 = 0
  }
  /// Poslední náhledy a rozložení displejů, ze kterého vznikly.
  /// Nedávné náhledy; platí jen bez zamčení a změny rozložení od jejich pořízení.
  private var thumbnailCache:
    (at: Date, displays: [RemoteDisplay], thumbnails: [CGDirectDisplayID: Data], locks: Int, layout: Int)?
  private var series: [SeriesKey: Series] = [:]
  private var capturing = false
  /// Série, do které právě vzniká snímek; úklid ji nechá být.
  private var inFlight: SeriesKey?
  private var throttle = CaptureThrottle()
  /// Rozběhnutý seznam displejů; další požadavky dostanou jeho výsledek.
  private var displayWaiters: [(wanted: () -> Bool, completion: ([DisplayInfo]) -> Void)]?
  /// Soubory, které se nepodařilo smazat; počítají se do rozpočtu a úklid je zkouší znovu.
  private var orphans: [URL: Int64] = [:]
  /// Složky, které se právě mažou na pozadí.
  private var removing: Set<URL> = []
  /// Složka je založená a zamčená; do té doby se nesnímá.
  var isReady: Bool { ownerLock >= 0 }
  private var cleanupScheduled = false
  /// Náhledy, jejichž proces ještě běží (i po limitu obnovy); další obnova mezitím nesnímá.
  private var previewsRunning = 0
  /// Rozpracované dekódování náhledu snímku; víc souběžných se nespustí.
  private var decoding = 0
  /// Poslední snímek každé série, dokud iPhone nepotvrdí doručení výsledku.
  private var unacknowledged: [SeriesKey: (request: UUID, file: URL, size: Int64, previous: Date)] = [:]
  /// Rozpracované požadavky po iPhonech, počítané na frontě hosta.
  private let pendingLock = NSLock()
  /// Čekající práce po iPhonech; jen hlavní fronta.
  private var queues: [UUID: [(@escaping () -> Void) -> Void]] = [:]
  /// Nad tolik rozpracovaných požadavků jednoho iPhonu se další zahodí; běžný iPhone jich má pár.
  static let maxPendingRequests = 16
  private var pendingRequests: [UUID: Int] = [:]
  /// Do této doby musí přijít seznam displejů, i bez všech náhledů.
  var displayListDeadline: TimeInterval = 8
  /// Služba obsluhuje listener; staging smí mazat jen tahle instance appky.
  private(set) var attached = false

  init(system: RemoteCaptureSystem, staging: URL) {
    self.system = system
    self.staging = staging
  }

  /// Požadavky ověřených iPhonů jdou sem; snímky z minulého běhu se smažou.
  func attach(to host: LinkHost) {
    attached = true
    // Založení složky a úklid cizích běží pod společným zámkem; dvě spouštěné instance si nesmažou složky.
    let parent = staging.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    let setup = open(parent.appendingPathComponent(".setup").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    // Bez společného zámku instance složku nezakládá ani neuklízí; snímání pak hlásí chybu.
    // Čekání na zámek a mazání neblokuje start appky; do té doby snímání hlásí chybu.
    let staging = staging
    DispatchQueue.global(qos: .utility).async { [weak self] in
      var locked = setup >= 0
      while locked, flock(setup, LOCK_EX) != 0 { if errno != EINTR { locked = false } }
      var owner: Int32 = -1
      if locked {
        try? FileManager.default.removeItem(at: staging)
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        owner = Self.lockOwnership(of: staging)
        Self.removeAbandoned(besides: staging)
      }
      if setup >= 0 { close(setup) }
      DispatchQueue.main.async {
        guard let self, self.attached else {
          if owner >= 0 { close(owner) }
          return
        }
        self.ownerLock = owner
      }
    }
    host.handleRequests { [weak self, weak host] frame, peer, request in
      let message = frame.message
      guard let self else {
        request()
        return
      }
      // Zahlcující iPhone přijde o spojení; jinak by drobné rámce dál plnily frontu.
      // Části dávky omezuje přijímací limit spojení; do počtu požadavků se nepočítají, proud by jinak spojení zavřel.
      let streamed: Bool = {
        if case .chunk = message { return true }
        return false
      }()
      guard let release = streamed ? request : self.admit(device: peer.deviceID, release: request) else {
        request()
        peer.close()
        return
      }
      // Požadavky jednoho iPhonu jdou po sobě; odpovědi a uvolnění limitu tak drží pořadí rámců.
      let admitted = Self.uptime()
      DispatchQueue.main.async {
        self.enqueue(peer.deviceID) { next in
          // Vše na hlavní frontě: odeslání i hlídač dokončí požadavek nejvýš jednou.
          var finished = false
          var watchdog: DispatchWorkItem?
          let done = {
            guard !finished else { return }
            finished = true
            watchdog?.cancel()
            watchdog = nil
            release()
            next()
          }
          // iPhone mohl být mezitím odebraný nebo odpojený; jeho požadavek už nic nespustí.
          guard host?.isAuthorized(peer) == true else {
            done()
            return
          }
          // Seznamy nemají ID požadavku; pozdní odpověď by iPhone spároval s další obnovou, spojení se proto zavře.
          if Self.uptime() - admitted >= Self.uncorrelatedExpiry, Self.isUncorrelated(message) {
            peer.close()
            done()
            return
          }
          // iPhone, který nečte odpovědi, by frontu zablokoval i pro své další spojení.
          // Výsledek snímku, který čeká na odeslání; hlídač ho vrátí ze série dřív, než fronta pustí další.
          var pendingShot: UUID?
          let device = peer.deviceID
          let item = DispatchWorkItem { [weak peer] in
            if let id = pendingShot { self.acknowledge(id, device: device, delivered: false) }
            peer?.close()
            done()
          }
          watchdog = item
          // Konec dávky ověřuje a převádí videa; iPhone na výsledek čeká 120 s.
          let limit: TimeInterval = {
            if case .batchEnd = message { return Self.batchEndLimit }
            return Self.requestLimit
          }()
          DispatchQueue.main.asyncAfter(deadline: .now() + limit, execute: item)
          self.handle(
            message, body: frame.body, device: peer.deviceID,
            reply: { reply in
              var shot: UUID?
              if case .captureResult(let result) = reply, result.failure == nil { shot = result.requestID }
              // Po hlídači už se nic neposílá; snímek, který přišel pozdě, se vrátí ze série.
              guard !finished else {
                if let shot { self.acknowledge(shot, device: peer.deviceID, delivered: false) }
                return
              }
              // Seznam, na který iPhone už nečeká, by se spároval s další obnovou.
              if Self.isUncorrelated(message), Self.uptime() - admitted >= Self.uncorrelatedExpiry + 1 {
                peer.close()
                done()
                return
              }
              pendingShot = shot
              // Odeslání, které se zasekne po limitu iPhonu, zavře spojení dřív než obecný hlídač; snímek se vrátí ze série.
              let cutoff: TimeInterval? =
                Self.isUncorrelated(message)
                ? Self.uncorrelatedExpiry + 1 : (shot != nil ? Self.captureBudget + 2 : nil)
              if let cutoff {
                ScreenCapture.after(cutoff, since: admitted) { [weak peer] in
                  guard !finished else { return }
                  if let shot { self.acknowledge(shot, device: device, delivered: false) }
                  peer?.close()
                  done()
                }
              }
              peer.send(Frame(reply)) { delivered in
                guard !finished else { return }
                // Nedoručený snímek se vrátí ze série; iPhone by jinak přišel o pořadí.
                if let shot { self.acknowledge(shot, device: peer.deviceID, delivered: delivered) }
                pendingShot = nil
                done()
              }
            }, finished: done, authorized: { host?.isAuthorized(peer) == true }, waited: Self.uptime() - admitted)
        }
      }
    }
  }

  /// Zamkne složku pro tuhle instanci; zámek drží otevřený soubor a zmizí s procesem.
  static func lockOwnership(of directory: URL) -> Int32 {
    let fd = open(directory.appendingPathComponent(".owner").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return -1 }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
      close(fd)
      return -1
    }
    return fd
  }

  /// Smaže složky jiných instancí, které nikdo nedrží zamčené; PID se může opakovat, zámek ne.
  static func removeAbandoned(besides staging: URL) {
    let parent = staging.deletingLastPathComponent()
    // Jen složky instancí (pojmenované číslem procesu); cizí soubory a složky zůstanou.
    for name in (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
    where name != staging.lastPathComponent && !name.isEmpty && name.allSatisfy(\.isASCII)
      && name.allSatisfy(\.isNumber)
    {
      let directory = parent.appendingPathComponent(name)
      var isDirectory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue
      else { continue }
      let fd = open(directory.appendingPathComponent(".owner").path, O_RDONLY | O_CLOEXEC)
      // Smaže se jen složka bez zámku nebo bez souboru zámku; jiná chyba (třeba EMFILE) ji nechá být.
      if fd >= 0 {
        let held = flock(fd, LOCK_EX | LOCK_NB) != 0
        close(fd)
        if held { continue }
      } else if errno != ENOENT {
        continue
      }
      try? FileManager.default.removeItem(at: directory)
    }
  }

  /// Počítá rozpracované požadavky iPhonu; nil = zahlcuje. Vrací uvolnění započtení.
  private func admit(device: UUID, release: @escaping () -> Void) -> (() -> Void)? {
    pendingLock.lock()
    defer { pendingLock.unlock() }
    guard pendingRequests[device, default: 0] < Self.maxPendingRequests else { return nil }
    pendingRequests[device, default: 0] += 1
    return { [weak self] in
      if let self {
        self.pendingLock.lock()
        self.pendingRequests[device, default: 1] -= 1
        self.pendingLock.unlock()
      }
      release()
    }
  }

  /// Fronta požadavků jednoho iPhonu; práce dostane `next`, které spustí další.
  private func enqueue(_ device: UUID, _ job: @escaping (_ next: @escaping () -> Void) -> Void) {
    queues[device, default: []].append(job)
    if queues[device]!.count == 1 { run(device) }
  }

  private func run(_ device: UUID) {
    guard let job = queues[device]?.first else { return }
    var called = false
    job { [weak self] in
      guard !called else { return }
      called = true
      DispatchQueue.main.async {
        guard let self else { return }
        self.queues[device]?.removeFirst()
        if self.queues[device]?.isEmpty == true { self.queues[device] = nil }
        self.run(device)
      }
    }
  }

  /// Každý požadavek skončí právě jednou: odpovědí `reply`, nebo bez ní voláním `finished`.
  /// `authorized`: iPhone pořád smí; seznam displejů bez oprávněného čekatele další náhledy nesnímá.
  /// `waited`: jak dlouho požadavek čekal ve frontě; zkracuje limit obnovy a starý snímek nespustí.
  func handle(
    _ message: LinkMessage, body: Data = Data(), device: UUID, reply: @escaping (LinkMessage) -> Void,
    finished: @escaping () -> Void = {}, authorized: @escaping () -> Bool = { true }, waited: TimeInterval = 0
  ) {
    dispatchPrecondition(condition: .onQueue(.main))
    if batches.handle(message, body: body, device: device, authorized: authorized, reply: reply, finished: finished) {
      return
    }
    switch message {
    case .listDisplays:
      listDisplays(device: device, wanted: authorized, within: Self.listBudget - waited) { reply(.displays($0)) }
    case .capture(let request):
      if waited > Self.queueLimit {
        reply(.captureResult(CaptureResult(requestID: request.requestID, failure: .tooSoon)))
        return
      }
      capture(
        request, device: device, authorized: authorized, deadline: Self.uptime() + Self.captureBudget - waited,
        awaitsDelivery: true
      ) { [weak self] result in
        reply(.captureResult(result))
        // Dokončit, které přišlo během snímku, se provede po něm.
        let key = SeriesKey(device: device, series: request.seriesID)
        if let self, self.finishAfterShot.remove(key) != nil { self.finish(device: device, series: request.seriesID) }
      }
    case .listLibrary: reply(.library(library()))
    case .finishSeries(let id):
      finish(device: device, series: id)
      finished()
    default: finished()
    }
  }

  /// Při ukončení appky: nedokončené série se uloží, zbytek stagingu zmizí.
  func clear() {
    guard attached else { return }
    ScreenCapture.terminateAll()
    inFlight = nil
    for (key, s) in series { hand(key, s, open: false, now: true) }
    series.removeAll()
    orphans.removeAll()
    unacknowledged.removeAll()
    thumbnailCache = nil
    try? FileManager.default.removeItem(at: staging)
    if ownerLock >= 0 {
      close(ownerLock)
      ownerLock = -1
    }
  }

  /// Dokončit na iPhonu: série jde do relace a ta se otevře.
  func finish(device: UUID, series id: UUID) {
    let key = SeriesKey(device: device, series: id)
    // Snímek, který právě vzniká, do série ještě patří.
    if inFlight == key {
      finishAfterShot.insert(key)
      return
    }
    guard let s = series[key] else { return }
    hand(key, s, open: true)
  }

  /// Předá sérii příjemci mimo staging; `now` jen při ukončení appky, jinak až po návratu do smyčky.
  private func hand(_ key: SeriesKey, _ s: Series, open: Bool, now: Bool = false) {
    series[key] = nil
    unacknowledged[key] = nil
    finishAfterShot.remove(key)
    if let deliver, !s.files.isEmpty {
      let moved = handoverRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
      do {
        try FileManager.default.createDirectory(at: handoverRoot, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: s.directory, to: moved)
        let handover = Handover(
          device: key.device, series: key.series, target: s.target,
          files: s.files.map { moved.appendingPathComponent($0.lastPathComponent) }, directory: moved, open: open)
        if now { deliver(handover) } else { DispatchQueue.main.async { deliver(handover) } }
        return
      } catch {
        // Bez přesunu se předá přímo ze stagingu; snímky se nesmažou.
        NSLog("Screenshot Note: remote series not moved: %@", error.localizedDescription)
        let handover = Handover(
          device: key.device, series: key.series, target: s.target, files: s.files, directory: s.directory, open: open)
        if now { deliver(handover) } else { DispatchQueue.main.async { deliver(handover) } }
        return
      }
    }
    removeInBackground(s.directory, bytes: s.bytes)
  }
  /// Předané série mimo staging; úklid stagingu na ně nesahá.
  var handoverRoot: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("ScreenshotNote-RemoteSeries", isDirectory: true)
  }

  /// Snímky série v pořadí pořízení.
  func files(device: UUID, series id: UUID) -> [URL] { series[SeriesKey(device: device, series: id)]?.files ?? [] }

  // MARK: Displeje

  /// `within`: kolik času zbývá do limitu iPhonu; bez rezervy přijde hned seznam bez snímání.
  /// `device`: kdo náhledy chce; se zapnutým potvrzováním (mimo okno povolení) dostane seznam bez náhledů a náhled ukáže kartu.
  func listDisplays(
    device: UUID? = nil, wanted: @escaping () -> Bool = { true }, within: TimeInterval = listBudget,
    _ reply: @escaping ([DisplayInfo]) -> Void
  ) {
    if let device, needsConfirmation(device) {
      reply(Self.fitted(system.displays().map { $0.info(thumbnail: nil) }))
      return
    }
    let completion: ([DisplayInfo]) -> Void = { [weak self] list in
      if let device, list.contains(where: { $0.thumbnail != nil }) { self?.previewTaken(device) }
      reply(list)
    }
    let plain = { completion(Self.fitted(self.system.displays().map { $0.info(thumbnail: self.cachedThumbnail($0)) })) }
    guard within >= 1 else {
      plain()
      return
    }
    // Souběžné obnovy sdílí jedno snímání; procesy se nehromadí.
    if displayWaiters != nil {
      // Rozběhnutá obnova skončí do svého limitu; kdo má méně času, dostane seznam hned.
      guard displayWaiters!.count < Self.maxDisplayWaiters, within >= displayListDeadline else {
        plain()
        return
      }
      displayWaiters!.append((wanted, completion))
      return
    }
    displayWaiters = [(wanted, completion)]
    collectDisplays(
      deadline: min(displayListDeadline, within - 0.5),
      wanted: { [weak self] in self?.displayWaiters?.contains { $0.wanted() } ?? false }
    ) { [self] list in
      let waiters = displayWaiters ?? []
      displayWaiters = nil
      for waiter in waiters { waiter.completion(list) }
    }
  }

  private func collectDisplays(
    deadline: TimeInterval, wanted: @escaping () -> Bool, _ completion: @escaping ([DisplayInfo]) -> Void
  ) {
    let displays = system.displays()
    // Bez oprávnění, na zamčeném Macu nebo s plným diskem přijde seznam bez náhledů.
    guard ownsStaging, system.hasScreenAccess, !system.isLocked, stagedBytes < stagingBudget, hasFreeSpace(),
      previewsRunning == 0
    else {
      completion(Self.fitted(displays.map { $0.info(thumbnail: cachedThumbnail($0)) }))
      return
    }
    // Častá obnova dostane nedávné náhledy, pokud se rozložení displejů nezměnilo.
    // Zámek a oprávnění znovu těsně před odesláním; dotaz na disk mohl trvat.
    if let cache = thumbnailCache, now().timeIntervalSince(cache.at) < thumbnailReuse, cache.displays == displays,
      cache.locks == system.lockCount, cache.layout == system.layoutCount, !system.isLocked, system.hasScreenAccess
    {
      completion(Self.fitted(displays.map { $0.info(thumbnail: cache.thumbnails[$0.id]) }))
      return
    }
    let directory = staging.appendingPathComponent("displays-" + UUID().uuidString)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var thumbnails: [CGDirectDisplayID: Data] = [:]
    // Displeje jeden po druhém; na disku leží nejvýš jeden plný snímek.
    var queue = displays.filter { !$0.asleep }
    var done = false
    var blocked = false
    let locks = system.lockCount
    let layout = system.layoutCount
    // Celá obnova má jeden limit, iPhone na odpověď čeká 15 s; po něm jdou hotové náhledy.
    // Hodiny i limit běží i ve spánku Macu; iPhone mezitím čeká dál.
    let end = Self.uptime() + deadline
    ScreenCapture.after(deadline, since: Self.uptime()) { finish() }
    func next() {
      guard !done else { return }
      // Zamčení nebo ztráta oprávnění během obnovy zahodí celou dávku, i když se mezitím vrátí.
      if system.isLocked || system.lockCount != locks || system.layoutCount != layout || !system.hasScreenAccess {
        blocked = true
      }
      // Bez oprávněného čekatele (odebraný iPhone) se další displej nesnímá.
      // Po limitu nebo s plným diskem jde ven, co je hotové.
      guard !blocked, !queue.isEmpty, wanted(), Self.uptime() < end, stagedBytes < stagingBudget, hasFreeSpace() else {
        finish()
        return
      }
      let display = queue.removeFirst()
      let file = directory.appendingPathComponent("\(display.id).png")
      previewsRunning += 1
      system.capture(display, to: file) { [self] ok in
        // Displej, který se mezitím přesunul, by v náhledu ukázal jiný obsah; po odpovědi se už nedekóduje.
        let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        guard ok, !done, isUnchanged(display) else {
          discard(file, bytes: size)
          previewsRunning -= 1
          next()
          return
        }
        // Slot drží i dekódování; další obnova nezačne, dokud plný obrázek leží v paměti.
        Self.makeThumbnail(file) { thumbnail in
          discard(file, bytes: size)
          previewsRunning -= 1
          if !done { thumbnails[display.id] = thumbnail }
          next()
        }
      }
    }
    func finish() {
      guard !done else { return }
      done = true
      discard(directory)
      // Mac se mohl mezitím zamknout nebo přeskládat displeje; takové náhledy nejdou ven.
      let allowed =
        !blocked && system.lockCount == locks && system.layoutCount == layout && system.hasScreenAccess
        && !system.isLocked
      // Odpověď z čerstvého seznamu; náhled jen u displeje, který se nezměnil.
      let current = system.displays()
      // Výčet displejů mohl trvat; zámek a oprávnění znovu těsně před odpovědí.
      let permitted = allowed && !system.isLocked && system.hasScreenAccess
      let kept = thumbnails.filter { id, _ in permitted && displays.contains { $0.id == id && current.contains($0) } }
      // Obnova bez jediného náhledu se neukládá; další požadavek to zkusí znovu.
      thumbnailCache = permitted && !kept.isEmpty ? (now(), current, kept, locks, layout) : nil
      completion(Self.fitted(current.map { $0.info(thumbnail: kept[$0.id]) }))
    }
    next()
  }

  /// Náhledy nad tento součet se vynechají, aby odpověď prošla limitem rámce.
  static let maxThumbnailBytes = 600_000
  /// Seznam se vejde do rámce: náhledy navíc se od konce vynechají, displeje zůstanou všechny.
  static func fitted(_ list: [DisplayInfo]) -> [DisplayInfo] {
    var total = 0
    return list.map { info in
      var info = info
      let size = info.thumbnail?.count ?? 0
      if total + size > maxThumbnailBytes { info.thumbnail = nil } else { total += size }
      return info
    }
  }

  /// Vrátí poslední snímek série zpět; jen pokud je v ní pořád poslední.
  /// `previous`: čas předchozího snímku; série po vrácení nevypadá novější, než je.
  private func rollBack(_ key: SeriesKey, file: URL, size: Int64, previous: Date) {
    guard var s = series[key], s.files.last == file else { return }
    s.files.removeLast()
    s.bytes -= size
    s.lastShot = previous
    series[key] = s.files.isEmpty ? nil : s
    discard(file, bytes: size)
    if s.files.isEmpty { discard(s.directory) }
  }

  /// Výsledek snímku odešel; nedoručený se ze série vrátí.
  func acknowledge(_ requestID: UUID, device: UUID, delivered: Bool) {
    guard let (key, shot) = unacknowledged.first(where: { $0.key.device == device && $0.value.request == requestID })
    else { return }
    unacknowledged[key] = nil
    if delivered {
      evictOverLimit(keeping: key)
    } else {
      rollBack(key, file: shot.file, size: shot.size, previous: shot.previous)
    }
  }

  /// Nedávný náhled displeje, který se od té doby nezměnil; jen na odemčeném Macu s oprávněním.
  private func cachedThumbnail(_ display: RemoteDisplay) -> Data? {
    guard system.hasScreenAccess, !system.isLocked, let cache = thumbnailCache, cache.locks == system.lockCount,
      cache.layout == system.layoutCount, now().timeIntervalSince(cache.at) < thumbnailReuse,
      cache.displays.contains(display)
    else { return nil }
    return cache.thumbnails[display.id]
  }

  /// Displej je pořád připojený na stejném místě a nespí.
  private func isUnchanged(_ display: RemoteDisplay) -> Bool {
    system.displays().contains { $0.id == display.id && $0.bounds == display.bounds && !$0.asleep }
  }

  /// Náhled se počítá mimo hlavní frontu, výsledek přijde na ni.
  private static func makeThumbnail(_ file: URL, _ completion: @escaping (Data?) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
      let thumbnail = ScreenCapture.thumbnail(of: file, maxPixels: thumbnailPixels)
      DispatchQueue.main.async { completion(thumbnail) }
    }
  }

  // MARK: Snímek

  /// `deadline`: čas podle `uptime()`, po kterém už iPhone nečeká; pozdní snímek se zahodí.
  /// `awaitsDelivery`: snímek platí až po `acknowledge`; do té doby kvůli němu žádná série neustoupí.
  func capture(
    _ request: ScreenshotNoteLink.CaptureRequest, device: UUID, authorized: @escaping () -> Bool = { true },
    deadline: TimeInterval = .infinity, awaitsDelivery: Bool = false, confirmed: Bool = false,
    completion: @escaping (CaptureResult) -> Void
  ) {
    func fail(_ failure: CaptureFailure) { completion(CaptureResult(requestID: request.requestID, failure: failure)) }
    let key = SeriesKey(device: device, series: request.seriesID)
    guard request.target.isWellFormed else {
      fail(.targetUnavailable)
      return
    }
    // Cíl se ověří prvním snímkem série; další snímky ho jen převezmou.
    guard series[key] != nil || acceptsTarget(request.target) else {
      fail(.targetUnavailable)
      return
    }
    // Otevřený dotaz na Macu: další snímek by ho zachytil, nebo by se ptal přes něj.
    guard !capturing, !isBusy(), !isAsking() else {
      fail(.tooSoon)
      return
    }
    guard !system.isLocked else {
      fail(.macLocked)
      return
    }
    guard system.hasScreenAccess else {
      fail(.noScreenPermission)
      return
    }
    guard let display = system.displays().first(where: { $0.id == request.displayID }) else {
      fail(.displayGone)
      return
    }
    guard !display.asleep else {
      fail(.macLocked)
      return
    }
    // Zapnuté potvrzování: Mac se zeptá, po povolení proběhnou všechny kontroly znovu.
    if !confirmed, let confirm, needsConfirmation(device) {
      let within = min(Self.confirmLimit, deadline - Self.uptime() - Self.captureReserve)
      guard within > 1 else {
        fail(.tooSoon)
        return
      }
      var answered = false
      confirm(device, within) { [weak self] ok in
        guard !answered else { return }
        answered = true
        guard let self, ok else {
          fail(.declinedOnMac)
          return
        }
        self.capture(
          request, device: device, authorized: authorized, deadline: deadline, awaitsDelivery: awaitsDelivery,
          confirmed: true, completion: completion)
      }
      return
    }
    expireSeries()
    // Nová série má vždy novou složku; nesmazaná složka dřívějšího pokusu se tak znovu nepoužije.
    let current =
      series[key]
      ?? Series(
        target: request.target,
        directory: staging.appendingPathComponent(
          device.uuidString + "-" + request.seriesID.uuidString + "-" + UUID().uuidString), files: [], lastShot: now())
    // Plná série nebo skoro plný disk: snímek by Mac stejně neudržel.
    guard ownsStaging, current.files.count < maxShotsPerSeries, stagedBytes < stagingBudget, hasFreeSpace() else {
      fail(.internalError)
      return
    }
    // Odstup se hlídá i na Macu, nejen na iPhonu.
    guard throttle.allow(at: now()) else {
      fail(.tooSoon)
      return
    }
    do { try FileManager.default.createDirectory(at: current.directory, withIntermediateDirectories: true) } catch {
      fail(.internalError)
      return
    }
    // Příprava mohla trvat (spánek, pomalý disk): těsně před spuštěním znovu limit, oprávnění a zámek.
    guard Self.uptime() <= deadline, authorized(), !system.isLocked, system.hasScreenAccess else {
      if series[key] == nil { discard(current.directory) }
      fail(system.isLocked ? .macLocked : (system.hasScreenAccess ? .internalError : .noScreenPermission))
      return
    }
    let file = current.directory.appendingPathComponent(UUID().uuidString + ".png")
    capturing = true
    inFlight = key
    onCapturing(true)
    let locks = system.lockCount
    let layout = system.layoutCount
    system.capture(Self.region(request.region, of: display), to: file) { [self] ok in
      capturing = false
      inFlight = nil
      onCapturing(false)
      // Displej se mohl během snímku odpojit nebo přeskládat; snímek by pak ukazoval něco jiného.
      let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
      // Snímek se přijme jen z odemčeného Macu s oprávněním, z nezměněného displeje a v bajtovém limitu.
      // Odebraný iPhone už snímek nedostane a do série se nepřidá.
      guard ok, authorized(), Self.uptime() <= deadline, isUnchanged(display), system.layoutCount == layout,
        !system.isLocked, system.lockCount == locks, system.hasScreenAccess, stagedBytes + size <= stagingBudget
      else {
        discard(file, bytes: size)
        // Série bez jediného snímku by složku nechala ležet mimo úklid.
        if series[key] == nil { discard(current.directory) }
        fail(failure(for: display, locks: locks, layout: layout))
        return
      }
      var updated = series[key] ?? current
      let previous = updated.lastShot
      updated.files.append(file)
      updated.lastShot = now()
      updated.bytes += size
      series[key] = updated
      // Snímek čeká na doručení od chvíle, kdy je v sérii; kvůli němu mezitím nic neustoupí.
      if awaitsDelivery { unacknowledged[key] = (request.requestID, file, size, previous) }
      scheduleCleanup()
      let index = updated.files.count
      var answered = false
      func answer(_ thumbnail: Data?) {
        guard !answered else { return }
        answered = true
        // iPhone už nečeká (spánek Macu): snímek se vrátí ze série, jinak by iPhonu chybělo pořadí.
        if Self.uptime() > deadline {
          if unacknowledged[key]?.file == file { unacknowledged[key] = nil }
          rollBack(key, file: file, size: size, previous: previous)
          fail(.internalError)
          return
        }
        // Nad limitem ustoupí nejstarší série, až když nová snímek opravdu má.
        if !awaitsDelivery { evictOverLimit(keeping: key) }
        // Snímek vznikl na odemčeném Macu; náhled po zamčení už nejde ven.
        let allowed = system.hasScreenAccess && !system.isLocked && system.lockCount == locks
        shotTaken(device, request.seriesID, index, updated.target)
        // Použitý výřez; iPhone bez něj ví, že vznikl snímek celého displeje.
        completion(
          CaptureResult(
            requestID: request.requestID, indexInSeries: index, thumbnail: allowed ? thumbnail : nil,
            region: Self.appliedRegion(request.region, of: display)))
      }
      // Pomalé dekódování náhledu nezdrží potvrzení přes limit iPhonu.
      ScreenCapture.after(max(0, min(Self.thumbnailWait, deadline - Self.uptime() - 1)), since: Self.uptime()) {
        answer(nil)
      }
      // Dekódování běží nejvýš jedno; jinak snímek odejde bez náhledu.
      guard decoding == 0 else {
        answer(nil)
        return
      }
      decoding += 1
      Self.makeThumbnail(file) { [self] thumbnail in
        decoding -= 1
        answer(thumbnail)
      }
    }
  }

  /// Výřez z iPhonu jako displej s menšími bounds; nevalidní nebo chybějící výřez = celý displej.
  /// Výřez, který se opravdu použije; nil = celý displej.
  static func appliedRegion(_ region: CaptureRegion?, of display: RemoteDisplay) -> CaptureRegion? {
    guard let region, region.rect(in: display.bounds) != nil else { return nil }
    return region
  }

  static func region(_ region: CaptureRegion?, of display: RemoteDisplay) -> RemoteDisplay {
    guard let region, let rect = region.rect(in: display.bounds) else { return display }
    let scale = Double(display.pixelWidth) / max(display.bounds.width, 1)
    return RemoteDisplay(
      id: display.id, name: display.name, bounds: rect, pixelWidth: max(1, Int((rect.width * scale).rounded())),
      pixelHeight: max(1, Int((rect.height * scale).rounded())), asleep: display.asleep)
  }

  var stagedBytes: Int64 { series.values.reduce(0) { $0 + $1.bytes } + orphans.values.reduce(0, +) }

  /// Smaže soubor nebo složku; co nejde smazat, zůstane v rozpočtu a úklid to zkusí znovu.
  func discard(_ url: URL, bytes: Int64 = 0) {
    do {
      try FileManager.default.removeItem(at: url)
      orphans[url] = nil
    } catch  where FileManager.default.fileExists(atPath: url.path) {
      NSLog("Screenshot Note: remote capture staging not removed: %@", error.localizedDescription)
      orphans[url] = max(orphans[url] ?? 0, bytes)
      scheduleCleanup()
    } catch { orphans[url] = nil }
  }

  /// Skutečně volné místo (bez mazatelných cache) nad rezervou i po plném snímku největšího displeje.
  private func hasFreeSpace() -> Bool {
    // Dotaz na neexistující složku selže; měří se na nejbližší existující nadřazené.
    var probe = staging
    while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
      probe = probe.deletingLastPathComponent()
    }
    let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityKey])
    let largest = system.displays().map { Int64($0.pixelWidth) * Int64($0.pixelHeight) * 4 }.max() ?? 0
    // Místo i pro snímky, které se právě zapisují.
    let writes = Int64(1 + previewsRunning + (capturing ? 1 : 0))
    // Neznámé volné místo se bere jako plný disk.
    return (values?.volumeAvailableCapacity).map { Int64($0) >= Self.minimumFreeBytes + largest * writes } ?? false
  }

  /// Úklid opuštěných sérií běží i bez dalších snímků.
  private func scheduleCleanup() {
    guard !cleanupScheduled else { return }
    cleanupScheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + min(seriesLifetime, 600)) { [weak self] in
      guard let self else { return }
      self.cleanupScheduled = false
      self.expireSeries()
      if !self.series.isEmpty || !self.orphans.isEmpty { self.scheduleCleanup() }
    }
  }

  /// Série bez snímku déle než `seriesLifetime` se uloží bez otevření (bez příjemce smaže); rozběhnutou nechá.
  func expireSeries() {
    for (url, bytes) in orphans where !removing.contains(url) { removeInBackground(url, bytes: bytes) }
    let limit = now().addingTimeInterval(-seriesLifetime)
    for (old, s) in series where old != inFlight && s.lastShot < limit { remove(old, s) }
  }

  private func evictOverLimit(keeping key: SeriesKey) {
    // Série, jejíž první snímek ještě nedošel, se do limitu nepočítá; kvůli ní nic neustoupí.
    let committed = series.filter { $0.key == key || unacknowledged[$0.key] == nil || $0.value.files.count > 1 }.count
    let others = series.filter { $0.key != key && $0.key != inFlight && unacknowledged[$0.key] == nil }.sorted {
      $0.value.lastShot < $1.value.lastShot
    }
    for (old, s) in others.prefix(max(0, committed - maxSeries)) { remove(old, s) }
  }

  /// Vypršelá nebo vytlačená série se uloží bez otevření; snímky se neztratí.
  private func remove(_ key: SeriesKey, _ s: Series) { hand(key, s, open: false) }

  /// Mazání složek mimo hlavní frontu; do jeho konce se bajty počítají do rozpočtu.
  private func removeInBackground(_ url: URL, bytes: Int64) {
    orphans[url] = max(orphans[url] ?? 0, bytes)
    removing.insert(url)
    DispatchQueue.global(qos: .utility).async { [weak self] in
      var removed = true
      do { try FileManager.default.removeItem(at: url) } catch  where FileManager.default.fileExists(atPath: url.path) {
        removed = false
        NSLog("Screenshot Note: remote capture staging not removed: %@", error.localizedDescription)
      } catch {}
      DispatchQueue.main.async {
        guard let self else { return }
        self.removing.remove(url)
        if removed { self.orphans[url] = nil } else { self.scheduleCleanup() }
      }
    }
  }

  /// Proč snímek nevznikl, podle stavu Macu po pokusu.
  private func failure(for display: RemoteDisplay, locks: Int, layout: Int, fallback: CaptureFailure = .internalError)
    -> CaptureFailure
  {
    if system.isLocked || system.lockCount != locks { return .macLocked }
    // Displeje se během snímku přeskládaly; výřez mohl zachytit jiný displej.
    if system.layoutCount != layout { return .displayGone }
    if !system.hasScreenAccess { return .noScreenPermission }
    guard let live = system.displays().first(where: { $0.id == display.id }), live.bounds == display.bounds else {
      return .displayGone
    }
    return live.asleep ? .macLocked : fallback
  }
}
