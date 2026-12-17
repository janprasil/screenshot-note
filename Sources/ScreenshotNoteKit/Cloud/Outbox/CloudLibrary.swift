import AppKit
import CryptoKit
import ImageIO
import Security

struct CloudJob: Codable {
  let schemaVersion: Int
  let endpoint: String
  let ownerID: UUID
  let sessionID: UUID
  var manifest: CloudManifest
  var manifestDigest: String?
  // Texty stažené relace jako základ tříčestného sloučení při doplnění.
  var base: CloudLibrary.CloudEdit.Fields? = nil
  // Přílohy kontextu nových snímků s hashi; nahrají se po commitu relace.
  var attachments: [CloudAttachment]? = nil
}
struct RemoteSession: Decodable {
  struct Image: Decodable {
    let index: Int
    let path: String
  }
  let id: UUID
  let title: String
  let comment: String
  let captions: [String]
  let images: [Image]
  let revision: FlexibleString?
}

final class CloudLibrary {
  static let shared = CloudLibrary()
  let endpoint: CloudEndpoint
  let queue: URL
  let vault: CloudCredentialStore
  let now: () -> Date
  var connection: CloudConnection?
  private(set) var syncing = false
  var connecting = false
  var retryAt = Date.distantPast
  // Retry-After sdílení platí jen pro účet a origin, pro který přišel.
  var shareRetry: (account: String, until: Date)?
  var nextPoll = Date.distantPast
  var lastError: String?
  // Chyby tarifu (402, 413 billing_storage_limit) hlásíme hned po uložení, ne jen v okně cloudu.
  var onQuotaFailure: ((CloudFailure) -> Void)?
  // Fronta prošla bez chyby; upozornění na tarif nebo úložiště zmizí.
  var onDrained: (() -> Void)?
  // Osobní úloha se nahrála a osobní knihovna nečeká; osobní upozornění zmizí i při blokovaném týmu.
  var onPersonalRecovered: (() -> Void)?
  // 403 device_forbidden při nahrávání; aplikace naplánuje ověření stavu zařízení.
  var onDeviceForbidden: ((String) -> Void)?
  // Čerstvý stav tarifu z /me při každém průchodu fronty.
  var onAccess: ((UUID, CloudAccess?, Date) -> Void)?
  /// Ruční Nahrát teď nečeká na odstup po chybě tarifu nebo úložiště.
  func retryNow() {
    retryAt = .distantPast
    cooldowns.removeAll()
  }
  /// Knihovna úlohy podle vlastníka složky; tarif a kapacita platí pro každou zvlášť.
  enum Library: Hashable {
    case personal
    case team(UUID)
    case unknown(UUID)
    case edit(UUID)
  }
  // Odstup po chybě tarifu nebo úložiště pro jednotlivé knihovny; platí jen pro účet, který ho dostal.
  var cooldowns: [Library: Date] = [:]
  private var cooldownAccount: UUID?
  /// Některá týmová (nebo neznámá) knihovna čeká po chybě tarifu nebo úložiště.
  var teamBlocked: Bool {
    activeCooldowns.contains {
      if case .team = $0.key { return true }
      if case .unknown = $0.key { return true }
      return false
    }
  }
  // Odstupy jiného účtu neplatí ani pro zobrazení před dalším průchodem.
  private var activeCooldowns: [Library: Date] {
    cooldownAccount == connection?.ownerID ? cooldowns.filter { $0.value > now() } : [:]
  }
  /// Do kdy knihovna čeká po chybě tarifu nebo úložiště.
  func cooldown(_ library: Library) -> Date? { activeCooldowns[library] }
  // Blokovaná je jen knihovna, která ještě má čekající úlohu nebo úpravu.
  private var anyLibraryBlocked: Bool {
    let active = activeCooldowns
    guard !active.isEmpty else { return false }
    return jobs().contains { active[library($0.1)] != nil } || edits().contains { active[.edit($0.1.sessionID)] != nil }
  }
  var didChange: (() -> Void)?

  let recycle: (URL) throws -> Void
  init(
    queue: URL = draftRoot.deletingLastPathComponent().appendingPathComponent("Cloud Outbox", isDirectory: true),
    vault: CloudCredentialStore? = nil, endpoint: CloudEndpoint = CloudBuild.endpoint,
    now: @escaping () -> Date = Date.init,
    recycle: @escaping (URL) throws -> Void = { try fm.trashItem(at: $0, resultingItemURL: nil) }
  ) {
    self.queue = queue
    self.endpoint = endpoint
    self.vault = vault ?? CloudKeychain(endpoint: endpoint)
    self.now = now
    self.recycle = recycle
    do {
      if let saved = try self.vault.load() {
        guard CloudEndpoint(saved.endpoint) == endpoint, CloudConnection.validToken(saved.token),
          Self.browserURL(saved) != nil
        else { throw CloudFailure.invalid }
        connection = saved
      }
    } catch { lastError = L("Uložené připojení nelze načíst. Zkontroluj Keychain; lokální data se nemění.") }
  }
  var lastForcedVerify: Date?
  var pendingCount: Int { jobs().count + edits().count + tagEdits().count + removals().count }
  var legacyPendingCount: Int { entries().filter { readJob($0) == nil }.count }
  func readJob(_ directory: URL, strict: Bool = true) -> CloudJob? {
    guard let handle = try? FileHandle(forReadingFrom: directory.appendingPathComponent("job.json")) else { return nil }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: 167_772_161), data.count <= 167_772_160,
      let job = try? JSONDecoder().decode(CloudJob.self, from: data), job.schemaVersion == 1, job.manifest.valid,
      job.manifestDigest == nil || job.manifestDigest!.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
      !strict || directory.lastPathComponent == job.sessionID.uuidString.lowercased()
    else { return nil }
    return job
  }
  func entries() -> [URL] {
    ((try? fm.contentsOfDirectory(at: queue, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
  }
  func jobs() -> [(URL, CloudJob)] {
    guard let c = connection, let owner = c.ownerID else { return [] }
    return entries().compactMap { directory in
      guard let job = readJob(directory), job.endpoint == c.endpoint, job.ownerID == owner,
        directory.lastPathComponent == job.sessionID.uuidString.lowercased()
      else { return nil }
      return (directory, job)
    }
  }
  /// Rozpracované doplnění relace, které ještě není potvrzené serverem.
  func hasPending(_ id: UUID) -> Bool {
    jobs().contains { $0.1.sessionID == id } || edits().contains { $0.1.sessionID == id }
  }
  /// Server odmítl štítky; soubor relace má zůstat místní.
  var onTagsRejected: ((UUID, TagChange) -> Void)?
  /// Odložení se nezapsalo: položka zůstává ve frontě s odstupem a hláška to říká.
  static func unparkedReason(_ title: String, _ error: Error) -> String {
    LF(
      "Změnu relace „%@“ se nepodařilo nahrát ani odložit: %@ Zůstává ve frontě a zkusí se znovu.", title,
      (error as? CloudFailure)?.message ?? error.localizedDescription)
  }
  /// Relace, jejichž úprava se právě odesílá (PATCH nebo načtení pro sloučení).
  var editsInFlight = Set<UUID>()
  var onEditConflict: ((UUID, CloudEdit.Fields) -> Void)?
  func pendingExtension(_ id: UUID) -> Bool {
    jobs().contains { $0.1.sessionID == id && $0.1.manifest.base_images != nil }
  }
  /// Název a typ složky pro hlášky; výchozí z katalogu cloudových složek.
  var folderInfo: (UUID) -> (name: String, team: Bool, owner: UUID)? = { CloudFolders.shared.folderInfo($0) }
  private func teamFolder(_ job: CloudJob) -> String? {
    job.manifest.folder_id.flatMap { folderInfo($0) }.flatMap { $0.team ? $0.name : nil }
  }
  /// Důvod odložení úlohy nahrávání (Odložené…).
  private func uploadParkReason(_ cause: OutboxParkCause, _ job: CloudJob) -> String {
    switch cause {
    case .folderRequired: return L("Relace bez cloudové složky už nejde nahrát. Zůstala odložená ve frontě.")
    case .folderTrashed:
      return L(
        "Cloudová složka je v Koši na webu. Obnov ji na webu a snímky ulož znovu; nové snímky zůstaly odložené ve frontě."
      )
    case .sessionTrashed:
      return L(
        "Relace je na webu v koši. Obnov ji na webu a snímky přidej znovu; nové snímky zůstaly odložené ve frontě.")
    case .roleForbidden:
      return LF(
        "Do cloudové složky „%@“ nemáš oprávnění tuto změnu nahrát. Poznámka zůstala odložená a automaticky se neopakuje.",
        teamFolder(job) ?? job.manifest.configuration)
    case .teamUnavailable:
      return LF(
        "Cloudová složka „%@“ není dostupná (třeba po odchodu z týmu). Poznámka zůstala odložená; po obnovení přístupu ji nahraješ přes Odložené… → Zkusit znovu.",
        teamFolder(job) ?? "")
    case .conflict:
      return job.manifest.base_images == nil
        ? L("Jedna relace už v cloudu existuje v jiné podobě. Místní kopie zůstala odložená ve frontě.")
        : L("Relaci nelze v cloudu doplnit. Nové snímky zůstaly odložené ve frontě.")
    case .cannotExtend, .notFound, .rejected:
      return L("Relaci nelze v cloudu doplnit. Nové snímky zůstaly odložené ve frontě.")
    }
  }
  // Bez záznamu složky vlastníka neznáme; úloha nesmí spadnout do osobní knihovny.
  private func library(_ job: CloudJob) -> Library {
    guard let folder = job.manifest.folder_id, let info = folderInfo(folder) else {
      return .unknown(job.manifest.folder_id ?? job.sessionID)
    }
    return info.team ? .team(info.owner) : .personal
  }
  // Počet chyb jednotlivých úloh a jejich odstup; jedna vadná úloha neblokuje ostatní.
  private struct Failure: Codable {
    var count = 0
    var permanent = 0
    var timeouts = 0
    var next: Double = 0
    var message = ""
  }
  private var failuresFile: URL { queue.appendingPathComponent(".failures.json") }
  private func failures() -> [String: Failure] {
    (try? Data(contentsOf: failuresFile)).flatMap { try? JSONDecoder().decode([String: Failure].self, from: $0) } ?? [:]
  }
  /// Nezapsané čítače chyb znamenají opakování bez odstupu; selhání se zaloguje.
  private func saveFailures(_ value: [String: Failure]) {
    if value.isEmpty {
      bestEffort("outbox failure counters removal") {
        if fm.fileExists(atPath: failuresFile.path) { try fm.removeItem(at: failuresFile) }
      }
      return
    }
    bestEffort("outbox failure counters write") {
      try fm.createDirectory(at: queue, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try JSONEncoder().encode(value).write(to: failuresFile, options: .atomic)
    }
  }
  func clearFailure(_ key: String) {
    var all = failures()
    if all.removeValue(forKey: key) != nil { saveFailures(all) }
  }
  /// Mazání příloh má odstup po souboru fronty (relace a účet); odložení nebo zahození položky ruší odstupy relace ve všech účtech.
  func clearRemovalFailures(_ session: String) {
    var all = failures()
    let keys = all.keys.filter { $0 == "removal:" + session || $0.hasPrefix("removal:" + session + "-") }
    guard !keys.isEmpty else { return }
    for key in keys { all.removeValue(forKey: key) }
    saveFailures(all)
  }
  func removalKey(_ file: URL) -> String { "removal:" + file.deletingPathExtension().lastPathComponent }
  func deferred(_ key: String) -> Bool { (failures()[key]?.next ?? 0) > now().timeIntervalSince1970 }
  /// Počet neúspěšných pokusů úlohy relace (pro zobrazení a testy).
  func failureCount(_ id: UUID) -> Int {
    let lower = id.uuidString.lowercased()
    return (failures()["job:" + lower]?.count ?? 0) + (failures()["edit:" + lower]?.count ?? 0)
  }
  enum FailureKind { case permanent, timeout, transient, stop }
  static func classify(_ error: Error) -> FailureKind {
    if let failure = error as? CloudFailure {
      // Přístup, tarif, plné úložiště a rate limit zastaví úlohu; tarif a úložiště pak sync blokuje jen pro její knihovnu.
      if [401, 403, 429].contains(failure.status) || failure.isQuota { return .stop }
      if [400, 413, 415].contains(failure.status) || failure.invalidResponse { return .permanent }
      return .transient
    }
    if let failure = error as? URLError {
      if failure.code == .timedOut { return .timeout }
      // Celou frontu zastaví jen výpadek připojení; ostatní síťové chyby jsou chybou úlohy.
      let offline: [URLError.Code] = [
        .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
        .internationalRoamingOff, .dataNotAllowed,
      ]
      return offline.contains(failure.code) ? .stop : .transient
    }
    return .transient
  }
  /// Zapíše chybu úlohy s odstupem; vrací, zda zastavit frontu a zda úlohu odložit.
  /// Odmítnutá položka, kterou se nepodařilo odložit: zůstane ve frontě s odstupem (bez ohledu na druh chyby a počet pokusů),
  /// aby se nevracela při každé synchronizaci.
  func holdUnparked(_ error: Error, key: String) {
    var all = failures()
    var entry = all[key] ?? Failure()
    entry.count += 1
    entry.message = (error as? CloudFailure)?.message ?? error.localizedDescription
    entry.next =
      now().timeIntervalSince1970
      + max((error as? CloudFailure)?.retryAfter ?? 0, min(3600, 30 * pow(2, Double(min(entry.count, 8) - 1))))
    all[key] = entry
    saveFailures(all)
  }
  func noteFailure(_ error: Error, key: String) -> (stop: Bool, park: Bool) {
    let kind = Self.classify(error)
    if kind == .stop { return (true, false) }
    var all = failures()
    var entry = all[key] ?? Failure()
    entry.count += 1
    if kind == .permanent { entry.permanent += 1 }
    if kind == .timeout { entry.timeouts += 1 }
    entry.message = (error as? CloudFailure)?.message ?? error.localizedDescription
    let backoff = min(3600, 30 * pow(2, Double(min(entry.count, 8) - 1)))
    entry.next = now().timeIntervalSince1970 + max((error as? CloudFailure)?.retryAfter ?? 0, backoff)
    // Příliš velký požadavek (413 mimo kvótu) se opakováním nespraví; odloží se hned.
    let park = entry.permanent >= 3 || entry.timeouts >= 5 || (error as? CloudFailure)?.status == 413
    if park { all.removeValue(forKey: key) } else { all[key] = entry }
    saveFailures(all)
    return (false, park)
  }
  var drainFailure: String?
  // Hláška tarifu nebo úložiště z tohoto průchodu; nezastaví frontu jako lastError.
  var passQuota: String?
  // Požadavek během běžícího průchodu se zopakuje hned po něm; volající počká na jeho konec.
  private var syncAgain = false
  private var syncWaiters: [CheckedContinuation<Void, Never>] = []
  // Cloudové složky změněné nahráváním; po uložení se stáhnou. Úprava nebo mazání = všechny složky.
  var uploadedFolders = Set<UUID>(), changedAll = false
  /// nil = stáhnout všechny složky.
  func takeChangedFolders() -> Set<UUID>? {
    defer {
      uploadedFolders = []
      changedAll = false
    }
    return changedAll ? nil : uploadedFolders
  }
  @MainActor func sync() async {
    if syncing {
      syncAgain = true
      await withCheckedContinuation { syncWaiters.append($0) }
      return
    }
    // Opakuje se jen při zbývající práci; průchod mohl nové úlohy nahrát sám.
    repeat {
      syncAgain = false
      await syncPass()
    } while syncAgain && pendingCount > 0
    // Čekající volající pokračují až po posledním průchodu, aby nestahovali relace před AI názvem.
    let waiting = syncWaiters
    syncWaiters = []
    for waiter in waiting { waiter.resume() }
  }
  @MainActor private func syncPass() async {
    guard !syncing, !connecting, now() >= retryAt, !needsRepair, let c = connection, let owner = c.ownerID,
      let endpoint = CloudEndpoint(c.endpoint)
    else { return }
    if cooldownAccount != owner {
      cooldowns.removeAll()
      cooldownAccount = owner
    }
    // Všechny čekající úlohy patří knihovnám s odstupem: průchod by nic nenahrál.
    let waiting = jobs()
    let waitingEdits = edits()
    if !(waiting.isEmpty && waitingEdits.isEmpty), removals().isEmpty,
      tagEdits().allSatisfy({ cooldown(.edit($0.1.sessionID)) != nil }),
      waiting.allSatisfy({ cooldown(library($0.1)) != nil }),
      waitingEdits.allSatisfy({ cooldown(.edit($0.1.sessionID)) != nil })
    {
      return
    }
    syncing = true
    lastError = nil
    drainFailure = nil
    passQuota = nil
    didChange?()
    defer {
      syncing = false
      didChange?()
    }
    // Hlášení tarifu přijdou až po průchodu, aby modální dialog nepozdržel ostatní knihovny.
    var reports: [CloudFailure] = []
    var personalUploaded = false
    var personalBlocked = false
    defer {
      if personalUploaded && !personalBlocked && cooldown(.personal) == nil { onPersonalRecovered?() }
      for report in reports { onQuotaFailure?(report) }
    }
    // Čekání na AI názvy běží souběžně s dalšími úlohami; průchod skončí až po nich, i po chybě.
    var titles: [Task<Void, Never>] = []
    do {
      let requestedAt = Date()
      let me = try await CloudTransport.shared.request(endpoint, "/api/v1/me", token: c.token)
      let current = try APIEnvelope<CloudOwner>.decode(me)
      guard current.id == owner else { throw CloudFailure.invalid }
      onAccess?(owner, current.cloud, requestedAt)
      var rebased: [UUID: Int] = [:]
      var tried = Set<String>()
      // Fronta se po každé úloze čte znovu; neúspěšná, odložená a blokovaná úloha se v tomto průchodu přeskočí.
      while let (directory, original) = jobs().first(where: {
        !tried.contains($0.0.lastPathComponent) && !deferred("job:" + $0.0.lastPathComponent)
          && cooldown(library($0.1)) == nil
      }) {
        let key = "job:" + directory.lastPathComponent
        // Složka, kterou tento Mac přestal synchronizovat: nic se neodešle, položka zůstane odložená.
        if stopped(original.manifest.folder_id, original.sessionID) {
          parkJobOrHold(directory, original, reason: Self.stoppedFailure.message, report: false)
          continue
        }
        // Starší úloha bez složky by server odmítl, proto se odloží.
        if original.manifest.folder_id == nil && original.manifest.base_images == nil {
          parkJobOrHold(
            directory, original, reason: L("Relace bez cloudové složky už nejde nahrát. Zůstala odložená ve frontě."))
          continue
        }
        do {
          if let title = try await upload(directory, original, endpoint: endpoint, connection: c, owner: owner) {
            titles.append(title)
          }
          // Úloha, kterou se nepodařilo odložit (odmítnuté video), zůstala ve frontě se svým odstupem.
          if !fm.fileExists(atPath: directory.path) {
            clearFailure(key)
            if library(original) == .personal { personalUploaded = true }
          }
        } catch {
          let addition = original.manifest.base_images != nil
          switch OutboxPolicy.disposition(
            for: error, operation: .upload(addition: addition, team: teamFolder(original) != nil))
          {
          case .rebase where rebased[original.sessionID, default: 0] < 3:
            // Relace se mezitím změnila jinde: texty se sloučí a nové snímky přesunou za cizí.
            rebased[original.sessionID, default: 0] += 1
            do { try await rebase(directory, original, endpoint: endpoint, token: c.token) } catch {
              tried.insert(directory.lastPathComponent)
              // Chyba načtení relace pro sloučení rozhoduje stejná tabulka (ověřená 404 doplnění odloží).
              if case .park(let cause) = OutboxPolicy.disposition(
                for: error, operation: .upload(addition: addition, team: teamFolder(original) != nil))
              {
                parkJobOrHold(directory, original, reason: uploadParkReason(cause, original))
              } else if try jobFailed(error, key: key, directory: directory, job: original) {
                throw error
              }
            }
          case .toFolderRoot where original.manifest.subfolder_id != nil && original.manifestDigest == nil:
            // Podsložka mezitím zmizela: relace se nahraje do kořene složky.
            var job = original
            job.manifest.subfolder_id = nil
            do {
              try JSONEncoder().encode(job).write(to: directory.appendingPathComponent("job.json"), options: .atomic)
            } catch {
              tried.insert(directory.lastPathComponent)
              if try jobFailed(error, key: key, directory: directory, job: original) { throw error }
            }
          case .park(let cause):
            // Neodeslatelná úloha se odloží stranou (Odložené…), aby neblokovala frontu.
            parkJobOrHold(directory, original, reason: uploadParkReason(cause, original))
          case .cooldown:
            // Tarif nebo kapacita zastaví jen knihovnu úlohy; ostatní knihovny pokračují ve stejném průchodu.
            let failure = CloudFailure.of(error)
            let owner = library(original)
            cooldowns[owner] = now().addingTimeInterval(max(900, failure.retryAfter) + Double.random(in: 0...2))
            var reported = failure
            switch owner {
            case .personal: break
            // Tarif a kapacita týmové složky patří týmu; hláška ho jmenuje.
            case .team:
              reported = failure.withMessage(LF("Týmová složka %@: %@", teamFolder(original) ?? "", failure.message))
              reported.team = true
            // Neznámý vlastník se nehlásí dialogem; zůstane jen ve stavu okna.
            case .unknown, .edit: reported.team = true
            }
            if passQuota == nil || owner == .personal { passQuota = reported.message }
            if owner == .personal { personalBlocked = true }
            if case .unknown = owner {} else { reports.append(reported) }
            tried.insert(directory.lastPathComponent)
          default:
            tried.insert(directory.lastPathComponent)
            if try jobFailed(error, key: key, directory: directory, job: original) { throw error }
          }
        }
      }
      for task in titles { await task.value }
      titles = []
      // Úprava nebo mazání může změnit jakoukoli složku; plné stažení i při částečném úspěchu.
      if !edits().isEmpty || !removals().isEmpty { changedAll = true }
      if !tagEdits().isEmpty { changedAll = true }
      try await sendTags(endpoint: endpoint, token: c.token)
      try await sendEdits(endpoint: endpoint, token: c.token)
      try await sendRemovals(endpoint: endpoint, connection: c)
      if let parked = lastError { throw CloudFailure(parked) }
      if let failure = drainFailure {
        // Úlohy s chybou čekají každá na svůj odstup; další průchod začne nejdřív u té nejbližší.
        lastError = failure
        let soonest = failures().values.map(\.next).min() ?? 0
        retryAt = max(now().addingTimeInterval(5), Date(timeIntervalSince1970: soonest))
      }
      if anyLibraryBlocked {
        lastError = passQuota ?? lastError ?? L("Nahrávání do některé knihovny čeká na tarif nebo volné místo.")
      } else if drainFailure == nil {
        onDrained?()
      }
    } catch {
      for task in titles { await task.value }
      if (error as? CloudFailure)?.status == 401 {
        markRevoked(token: c.token)
        return
      }
      if (error as? CloudFailure)?.isDeviceForbidden == true { onDeviceForbidden?(c.token) }
      lastError =
        (error as? CloudFailure)?.message ?? L("Přenos se nezdařil. Lokální fronta zůstává zachovaná pro další pokus.")
      // Tarif nebo úložiště mimo úlohu (úpravy, mazání) zastaví celou frontu na delší dobu.
      let quota = (error as? CloudFailure)?.isQuota ?? false
      if quota, let failure = error as? CloudFailure { reports.append(failure) }
      let delay = max(quota ? 900 : 5, (error as? CloudFailure)?.retryAfter ?? 15)
      retryAt = now().addingTimeInterval(delay + Double.random(in: 0...2))
    }
  }
  static var aiTitleWait: UInt64 = 15_000_000_000
  /// Složka nebo relace, jejíž synchronizaci tento Mac ukončil; nastavuje AppDelegate.
  var isStopped: ((UUID?, UUID) -> Bool)?
  func stopped(_ folder: UUID?, _ session: UUID) -> Bool { isStopped?(folder, session) ?? false }
  static var stoppedFailure: CloudFailure {
    var failure = CloudFailure(
      L(
        "Složka se na tomto Macu už nesynchronizuje. Do cloudu se nic neodešle; relaci ulož lokálně nebo do jiné složky."
      ))
    failure.local = .folderStopped
    return failure
  }
}
