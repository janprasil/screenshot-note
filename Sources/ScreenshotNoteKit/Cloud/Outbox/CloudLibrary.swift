import AppKit
import CryptoKit
import ImageIO
import Security

private struct Envelope<T: Decodable>: Decodable { let data: T }
private struct Pairing: Decodable {
  let id: UUID
  let expires_at: String
  let device_token: String
  let comparison_code: String
  let verification_uri: String
  let interval: Int
}
private struct PairingStatus: Decodable {
  let state: String
  let expires_at: String
  let interval: Int
}
private struct CloudJob: Codable {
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
private struct UploadStatus: Decodable {
  let session_id: UUID
  let state: String
  let manifest_digest: String
  let confirmed_indices: [Int]
}
private struct EditedSession: Decodable {
  let title: String
  let comment: String
  let captions: [String]
  let revision: FlexibleString?
}
private struct RemoteSession: Decodable {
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
/// Ořízne přílohu podle politiky složky (JSON přepíše na místě); false = přílohu vynechat.
func restrictContextFile(_ url: URL, har: Bool, policy: ContextPolicy) -> Bool {
  if har && !policy.includeNetwork { return false }
  guard let data = try? Data(contentsOf: url),
    var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  else { return false }
  // Soubor se přepíše jen při skutečné změně, jinak zůstanou bajty i hash.
  var changed = false
  if har {
    guard !policy.includeBodies, var log = object["log"] as? [String: Any],
      let entries = log["entries"] as? [[String: Any]]
    else { return true }
    log["entries"] = entries.map { entry -> [String: Any] in
      var entry = entry
      if var request = entry["request"] as? [String: Any], request.removeValue(forKey: "postData") != nil {
        entry["request"] = request
        changed = true
      }
      if var response = entry["response"] as? [String: Any], var content = response["content"] as? [String: Any],
        content.removeValue(forKey: "text") != nil
      {
        response["content"] = content
        entry["response"] = response
        changed = true
      }
      return entry
    }
    object["log"] = log
  } else {
    if !policy.includeConsole, (object["console"] as? [Any])?.isEmpty == false {
      object["console"] = []
      changed = true
    }
    if !policy.includeNetwork, var summary = object["summary"] as? [String: Any],
      (summary["failedRequests"] as? [Any])?.isEmpty == false
    {
      summary["failedRequests"] = []
      object["summary"] = summary
      changed = true
    }
    if !policy.includeElements, (object["elements"] as? [Any])?.isEmpty == false {
      object["elements"] = []
      changed = true
    } else if policy.includeElements, !policy.includeElementText, let elements = object["elements"] as? [[String: Any]],
      elements.contains(where: { $0["name"] != nil || $0["text"] != nil })
    {
      object["elements"] = elements.map {
        var e = $0
        e.removeValue(forKey: "name")
        e.removeValue(forKey: "text")
        return e
      }
      changed = true
    }
  }
  guard changed else { return true }
  guard let output = try? JSONSerialization.data(withJSONObject: object) else { return false }
  return (try? output.write(to: url, options: .atomic)) != nil
}
/// Vlastní hlavičky a query parametry cílové složky už musí být v politice, se kterou rozšíření kontext pořídilo.
func contextRedactionCovers(_ bundle: URL, policy: ContextPolicy) -> Bool {
  let wanted = { (names: [String]) in Set(names.map { $0.lowercased() }) }
  if policy.redactHeaders.isEmpty && policy.redactQueryParams.isEmpty { return true }
  guard let data = try? boundedData(bundle, max: CloudAttachment.limit),
    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
    let used = object["policy"] as? [String: Any]
  else { return false }
  let headers = wanted(used["redactHeaders"] as? [String] ?? [])
  let params = wanted(used["redactQueryParams"] as? [String] ?? [])
  return wanted(policy.redactHeaders).isSubset(of: headers) && wanted(policy.redactQueryParams).isSubset(of: params)
}
/// Před odesláním znovu podle aktuální politiky složky; mezitím mohl uživatel kontext vypnout nebo přidat redakci.
func cloudAttachmentAllowed(_ directory: URL, index: Int, folder: UUID?) -> Bool {
  guard let folder else { return true }
  let policy = CloudContextPolicies.policy(folder)
  return policy.enabled
    && contextRedactionCovers(directory.appendingPathComponent("\(index).context.json"), policy: policy)
}
/// Příloha položky v cloudu: kontext (`.context.json`, `.har`), video (`.mp4`) nebo klíčový snímek (`.frame-N.png`), soubor `<index>.<přípona>` ve složce jobu.
struct CloudAttachment: Codable, Equatable {
  static let limit = 16 * 1024 * 1024, videoLimit = 16 * 1024 * 1024, frameLimit = 4 * 1024 * 1024
  let index: Int
  let kind: String
  let bytes: Int
  let sha256: String
  /// Snímek: čas ve videu a sha256 videa, ke kterému patří.
  var timestampMs: Int? = nil
  var video: String? = nil
  /// Video: délka a rozměry, aby šlo odloženou úlohu uložit lokálně i s videem.
  var durationMs: Int? = nil
  var width: Int? = nil
  var height: Int? = nil
  var startedAtMs: Int64? = nil
  var filename: String {
    "\(index)." + (kind == "har" ? "har" : kind == "context" ? "context.json" : kind == "video" ? "mp4" : kind + ".png")
  }
  var isContext: Bool { kind == "context" || kind == "har" }
  static func validKind(_ kind: String) -> Bool {
    ["context", "har", "video"].contains(kind)
      || kind.range(of: "^frame-([1-9]|1[0-2])$", options: .regularExpression) != nil
  }
  var sizeLimit: Int { kind == "video" ? Self.videoLimit : isContext ? Self.limit : Self.frameLimit }
  var contentType: String { kind == "video" ? "video/mp4" : isContext ? "application/json" : "image/png" }
}
/// Odebrání příloh snímků už nahrané relace (Odebrat kontext u znovuotevřené relace).
private struct AttachmentRemoval: Codable {
  let endpoint: String
  let ownerID: UUID
  let sessionID: UUID
  var indices: [Int]
  /// Identita mazaných příloh: sha256 kontextu a HAR snímku podle indexu při zařazení. Před mazáním se index dohledá
  /// v aktuální relaci, protože smazání snímku na webu posune pozice. Bez záznamu (starší fronta) platí index.
  struct Target: Codable, Equatable {
    let index: Int
    let sha256: [String]
  }
  var targets: [Target]? = nil
}
private struct CommittedUpload: Codable {
  let owner: UUID
  let origin: String
  let id: UUID
  let folder: UUID?
  let digest: String
}

final class CloudLibrary {
  static let shared = CloudLibrary()
  let endpoint: CloudEndpoint
  private let queue: URL
  private let vault: CloudCredentialStore
  private let now: () -> Date
  private(set) var connection: CloudConnection?
  private(set) var syncing = false
  private(set) var connecting = false
  private(set) var retryAt = Date.distantPast
  // Retry-After sdílení platí jen pro účet a origin, pro který přišel.
  private var shareRetry: (account: String, until: Date)?
  private var nextPoll = Date.distantPast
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
  private var cooldowns: [Library: Date] = [:]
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

  private let recycle: (URL) throws -> Void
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
  var signedInEmail: String? { connection.flatMap { c in c.ownerID.map { c.email ?? $0.uuidString } } }
  /// Aktivní připojení, které server odvolal nebo kterému vypršela platnost.
  var needsRepair: Bool {
    guard let c = connection, c.ownerID != nil else { return false }
    return c.revoked == true || (Self.date(c.expiresAt).map { $0 <= now() } ?? true)
  }
  /// Po 403 device_forbidden se připojení ověří hned, ne až za 15 minut; true = ověření naplánováno.
  /// Nejvýš jednou za 5 minut, zařízení bez práva zápisu dostává 403 opakovaně.
  @discardableResult func verifySoon(token: String) -> Bool {
    guard let c = connection, c.ownerID != nil, c.token == token, c.revoked != true,
      lastForcedVerify.map({ now().timeIntervalSince($0) >= 300 }) ?? true
    else { return false }
    lastForcedVerify = now()
    nextPoll = .distantPast
    return true
  }
  private var lastForcedVerify: Date?
  /// Po 401 nebo zjištěném odvolání se připojení přepne do stavu nového párování.
  func markRevoked(token: String) {
    // Pozdní 401 požadavku se starým pověřením nesmí označit nové připojení.
    guard var c = connection, c.ownerID != nil, c.token == token else { return }
    c.revoked = true
    try? vault.save(c)
    connection = c
    nextPoll = .distantFuture
    lastError = L(
      "Tento Mac už nemá přístup do cloudu (odvoláno nebo vypršelo). Připoj ho znovu; data ve frontě zůstávají.")
    didChange?()
  }
  var pendingCount: Int { jobs().count + edits().count + tagEdits().count + removals().count }
  var legacyPendingCount: Int { entries().filter { readJob($0) == nil }.count }
  private func readJob(_ directory: URL, strict: Bool = true) -> CloudJob? {
    guard let handle = try? FileHandle(forReadingFrom: directory.appendingPathComponent("job.json")) else { return nil }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: 167_772_161), data.count <= 167_772_160,
      let job = try? JSONDecoder().decode(CloudJob.self, from: data), job.schemaVersion == 1, job.manifest.valid,
      job.manifestDigest == nil || job.manifestDigest!.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
      !strict || directory.lastPathComponent == job.sessionID.uuidString.lowercased()
    else { return nil }
    return job
  }
  static func browserURL(_ c: CloudConnection) -> URL? {
    guard let endpoint = CloudEndpoint(c.endpoint), let url = URL(string: c.verificationURI),
      url == endpoint.path("/pair-device/" + c.id.uuidString.lowercased())
    else { return nil }
    return url
  }
  private static func date(_ raw: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
  }
  @MainActor func startPairing(endpoint: CloudEndpoint, name: String) async throws {
    guard endpoint == self.endpoint, !syncing, !connecting, now() >= retryAt, connection == nil else {
      throw CloudFailure.invalid
    }
    connecting = true
    defer {
      connecting = false
      didChange?()
    }
    let clean = String(
      String.UnicodeScalarView(
        name.unicodeScalars.filter { !CharacterSet.controlCharacters.union(.illegalCharacters).contains($0) }.prefix(
          100)))
    let body = try JSONEncoder().encode(["device_name": clean.isEmpty ? "Mac" : clean])
    let data: Data
    do {
      data = try await CloudTransport.shared.request(endpoint, "/api/v1/device-pairings", method: "POST", body: body)
    } catch {
      retryAt = now().addingTimeInterval(max(5, (error as? CloudFailure)?.retryAfter ?? 15))
      throw error
    }
    let result = try JSONDecoder().decode(Envelope<Pairing>.self, from: data).data
    let saved = CloudConnection(
      endpoint: endpoint.url.absoluteString, token: result.device_token, id: result.id,
      comparisonCode: result.comparison_code, verificationURI: result.verification_uri, expiresAt: result.expires_at)
    guard CloudConnection.validToken(saved.token),
      saved.comparisonCode.range(of: "^[A-F0-9]{8}$", options: .regularExpression) != nil,
      Self.browserURL(saved) != nil, let expires = Self.date(saved.expiresAt), expires > now(),
      expires < now().addingTimeInterval(660), result.interval >= 5
    else { throw CloudFailure.invalid }
    try vault.save(saved)
    connection = saved
    nextPoll = now().addingTimeInterval(TimeInterval(result.interval))
    lastError = nil
    didChange?()
  }
  @MainActor func refreshConnection() async throws {
    guard !connecting, !syncing, let current = connection, let endpoint = CloudEndpoint(current.endpoint) else {
      return
    }
    guard now() >= nextPoll else { return }
    connecting = true
    defer {
      connecting = false
      didChange?()
    }
    nextPoll = now().addingTimeInterval(5)
    let data: Data
    do {
      data = try await CloudTransport.shared.request(endpoint, "/api/v1/device-pairing", token: current.token)
    } catch {
      if (error as? CloudFailure)?.status == 401 {
        markRevoked(token: current.token)
        throw error
      }
      nextPoll = now().addingTimeInterval(max(30, (error as? CloudFailure)?.retryAfter ?? 30))
      throw error
    }
    let status = try JSONDecoder().decode(Envelope<PairingStatus>.self, from: data).data
    nextPoll = now().addingTimeInterval(TimeInterval(max(5, min(3600, status.interval))))
    guard status.state == "active" else {
      if status.state == "pending", current.ownerID == nil, let expiry = Self.date(status.expires_at), expiry > now() {
        return
      }
      nextPoll = .distantFuture
      if current.ownerID != nil { markRevoked(token: current.token) }
      throw CloudFailure(L("Párování bylo odmítnuto, odvoláno nebo vypršelo. Připoj zařízení znovu."), status: 403)
    }
    let ownerData = try await CloudTransport.shared.request(endpoint, "/api/v1/me", token: current.token)
    let owner = try JSONDecoder().decode(Envelope<CloudOwner>.self, from: ownerData).data
    guard current.ownerID == nil || current.ownerID == owner.id, let expiry = Self.date(status.expires_at),
      expiry > now()
    else { throw CloudFailure.invalid }
    var saved = current
    saved.ownerID = owner.id
    saved.email = owner.email
    saved.expiresAt = status.expires_at
    saved.revoked = nil
    try vault.save(saved)
    connection = saved
    lastError = nil
    // Aktivní připojení se ověřuje jen občas, aby se odvolání projevilo bez zátěže serveru.
    if current.ownerID != nil {
      nextPoll = now().addingTimeInterval(900)
    }
    // Nově potvrzené párování: složky a nabídka synchronizace hned, ne až za minutu.
    else {
      NotificationCenter.default.post(name: .cloudConnectionActivated, object: nil)
    }
  }
  @MainActor func cancelPairing() async throws {
    guard !connecting, !syncing, let c = connection, c.ownerID == nil, let endpoint = CloudEndpoint(c.endpoint) else {
      return
    }
    connecting = true
    defer {
      connecting = false
      didChange?()
    }
    _ = try await CloudTransport.shared.request(endpoint, "/api/v1/device-pairing", method: "DELETE", token: c.token)
    try vault.save(nil)
    connection = nil
    lastError = nil
  }
  func forgetConnection() throws {
    guard !syncing, !connecting else { throw CloudFailure.invalid }
    try vault.save(nil)
    connection = nil
    lastError = nil
    didChange?()
  }
  func requireAccount() throws {
    guard let c = connection, c.ownerID != nil, c.revoked != true, let expiry = Self.date(c.expiresAt), expiry > now()
    else {
      throw CloudFailure(L("Nejprve připoj a potvrď tento Mac v Cloudové knihovně."))
    }
  }
  private func entries() -> [URL] {
    ((try? fm.contentsOfDirectory(at: queue, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
  }
  private func jobs() -> [(URL, CloudJob)] {
    guard let c = connection, let owner = c.ownerID else { return [] }
    return entries().compactMap { directory in
      guard let job = readJob(directory), job.endpoint == c.endpoint, job.ownerID == owner,
        directory.lastPathComponent == job.sessionID.uuidString.lowercased()
      else { return nil }
      return (directory, job)
    }
  }
  private func committedFile(_ id: UUID, _ c: CloudConnection) -> URL {
    let name = SHA256.hash(data: Data((c.endpoint + (c.ownerID?.uuidString ?? "") + id.uuidString).utf8)).map {
      String(format: "%02x", $0)
    }.joined()
    return queue.appendingPathComponent(".committed").appendingPathComponent(name)
  }
  func isCommitted(_ id: UUID, folder: UUID?) -> Bool {
    guard let c = connection, let data = try? Data(contentsOf: committedFile(id, c)), data.count < 1024,
      let receipt = try? JSONDecoder().decode(CommittedUpload.self, from: data)
    else { return false }
    return receipt.owner == c.ownerID && receipt.origin == c.endpoint && receipt.id == id && receipt.folder == folder
      && receipt.digest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
  }
  @discardableResult func enqueue(
    _ draft: Draft, root: URL, sessionID: UUID = UUID(), folders: [Topic]? = nil, base: [String]? = nil,
    revision: String? = nil, original: CloudEdit.Fields? = nil
  ) throws -> UUID {
    try requireAccount()
    guard let c = connection, let owner = c.ownerID else { throw CloudFailure.invalid }
    guard (1...30).contains(draft.images.count) else {
      throw CloudFailure(L("Cloudová relace může obsahovat 1 až 30 snímků. Lokální ukládání tento limit nemá."))
    }
    let id = sessionID
    let title = draft.title?.trimmingCharacters(in: .whitespacesAndNewlines)
    if stopped(draft.topic?.cloudFolderID, id) { throw Self.stoppedFailure }
    // Nová cloudová relace musí patřit do cloudové složky.
    guard base != nil || draft.topic?.cloudFolderID != nil else {
      throw CloudFailure(
        L("Do cloudu lze ukládat jen do cloudové složky. Vyber cloudovou složku; poznámka zůstává uložená lokálně."),
        code: .folderRequired)
    }
    if base == nil && isCommitted(id, folder: draft.topic?.cloudFolderID) { return id }
    if let base {
      guard draft.images.count > base.count else {
        throw CloudFailure(L("Přidej do cloudové relace alespoň jeden nový snímek."))
      }
    }
    // Selektor a texty prvků jdou do cloudu jen se zapnutým kontextem složky.
    let policy = draft.topic?.effectiveContextPolicy
    let withContext = policy != nil
    // Selektor a texty prvků jen tehdy, když je cílová složka povoluje.
    let pageData = policy.map { $0.includeElements && $0.includeElementText } ?? false
    let captions = draft.images.map {
      captionWithElements(
        draft.imageNotes?[$0] ?? "", image: root.appendingPathComponent($0),
        pageData: pageData && fm.fileExists(atPath: contextSidecars(root.appendingPathComponent($0))[0].path),
        areas: true)
    }
    func valid(_ s: String, _ points: Int, _ bytes: Int) -> Bool {
      !s.contains("\0") && s.unicodeScalars.count <= points && s.utf8.count <= bytes
    }
    // Bez zadaného názvu: prázdný pro AI návrh nové relace, jinak výchozí název složky.
    // Doplnění AI relace bez názvu nechá název prázdný, aby ho AI mohla dodat.
    let heading = DefaultTitle.cloudTitle(title, topic: draft.topic, allowAI: true)
    let config = draft.topic?.name ?? ""
    let template = draft.topic?.markdownTemplate ?? defaultMarkdownTemplate
    guard valid(heading, 500, 2000), valid(draft.comment, 100000, 100000), valid(config, 200, 800),
      valid(template, 100000, 100000),
      captions.allSatisfy(CloudManifest.captionWithinLimits)
    else { throw CloudFailure(L("Text relace překračuje cloudový limit. Lokální data zůstávají zachovaná.")) }
    let staging = queue.appendingPathComponent("." + id.uuidString, isDirectory: true)
    try? fm.removeItem(at: staging)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: staging) }
    var images: [CloudManifest.Image] = []
    var bytes = 0
    var attachments: [CloudAttachment] = []
    for (index, filename) in draft.images.enumerated() {
      guard URL(fileURLWithPath: filename).lastPathComponent == filename, !filename.contains("/") else {
        throw CloudFailure.invalid
      }
      let data: Data
      if let base, index < base.count {
        // Původní snímky se posílají bajtově shodné se serverem, bez nového kódování.
        var raw = try boundedData(root.appendingPathComponent(filename), max: 52_428_800)
        // Převzatá místní kopie může mít originál; serverové bajty z něj vzniknou převodem.
        // Relace nahrané před zachováním DPI mají na serveru bajty bez pHYs.
        if sessionFingerprint(raw) != base[index],
          let normalized = [true, false].lazy.compactMap({
            try? cloudImage(root.appendingPathComponent(filename), density: $0)
          }).first(where: { sessionFingerprint($0) == base[index] })
        {
          raw = normalized
        }
        data = raw
        guard sessionFingerprint(data) == base[index] else {
          throw CloudFailure(
            L("U cloudové relace lze jen přidávat nové snímky. Původní snímky nelze upravit, odebrat ani přeřadit."))
        }
      } else {
        data = try cloudImage(root.appendingPathComponent(filename))
      }
      bytes += data.count
      guard bytes <= 100_000_000 else {
        throw CloudFailure(L("Relace překračuje limit 100 MB pro jeden cloudový přenos."))
      }
      try data.write(to: staging.appendingPathComponent("\(index + 1).png"), options: .atomic)
      images.append(.init(index: index + 1, bytes: data.count, sha256: sessionFingerprint(data)))
      // Původní snímky už přílohy na serveru mají; nové je přibalí podle politiky složky.
      // Kontext pořízený bez vlastní redakce cílové složky se neposílá vůbec (ani HAR).
      let sides = contextSidecars(root.appendingPathComponent(filename))
      if withContext, index >= (base?.count ?? 0), policy.map({ contextRedactionCovers(sides[0], policy: $0) }) ?? true
      {
        for (kind, source) in zip(["context", "har"], sides) where fm.fileExists(atPath: source.path) {
          let staged = staging.appendingPathComponent("\(index + 1)." + (kind == "har" ? "har" : "context.json"))
          // Příloha nad limit cloudu se vynechá; snímek se uloží bez ní.
          guard let raw = try? boundedData(source, max: CloudAttachment.limit) else { continue }
          try raw.write(to: staged, options: .atomic)
          // Ořez z editoru posune capture stejně jako lokální export, jinak by mapa po stažení neseděla.
          if kind == "context" {
            adjustContextCapture(staged, annotations: annotationSidecar(root.appendingPathComponent(filename)))
          }
          // Kontext pořízený pro jinou složku se ořízne podle politiky cílové cloudové složky.
          if let policy, !restrictContextFile(staged, har: kind == "har", policy: policy) {
            try? fm.removeItem(at: staged)
            continue
          }
          guard let side = try? boundedData(staged, max: CloudAttachment.limit) else {
            try? fm.removeItem(at: staged)
            continue
          }
          attachments.append(
            CloudAttachment(index: index + 1, kind: kind, bytes: side.count, sha256: sessionFingerprint(side)))
        }
      }
      // Video nové položky: MP4 a klíčové snímky s časem; nezávisí na politice kontextu z prohlížeče.
      let video = videoSidecars(root.appendingPathComponent(filename))
      // Video nad limit cloudu nezahodíme potichu: uložení selže a koncept zůstane.
      if index >= (base?.count ?? 0), readVideoInfo(video[1]) != nil,
        let size = try? video[0].resourceValues(forKeys: [.fileSizeKey]).fileSize, size > CloudAttachment.videoLimit
      {
        throw CloudFailure(
          LF(
            "Video položky %ld je větší než 16 MB a do cloudu ho nelze nahrát. Ulož ho do místní složky nebo nahraj kratší záznam.",
            index + 1))
      }
      // Nečitelné video se taky nezahodí potichu.
      if index >= (base?.count ?? 0), fm.fileExists(atPath: video[0].path),
        readVideoInfo(video[1]) == nil || (try? boundedData(video[0], max: CloudAttachment.videoLimit)) == nil
      {
        throw CloudFailure(
          LF("Video položky %ld se nepodařilo připravit k nahrání. Ulož ho do místní složky.", index + 1))
      }
      if index >= (base?.count ?? 0), let info = readVideoInfo(video[1]),
        let mp4 = try? boundedData(video[0], max: CloudAttachment.videoLimit)
      {
        try mp4.write(to: staging.appendingPathComponent("\(index + 1).mp4"), options: .atomic)
        let videoHash = sessionFingerprint(mp4)
        attachments.append(
          CloudAttachment(
            index: index + 1, kind: "video", bytes: mp4.count, sha256: videoHash, durationMs: info.durationMs,
            width: info.width, height: info.height, startedAtMs: info.startedAtMs))
        for (offset, frame) in info.frames.prefix(RecordingLimits.maxFrames).enumerated() {
          guard let png = try? boundedData(video[1].appendingPathComponent(frame.file), max: CloudAttachment.frameLimit)
          else { continue }
          let item = CloudAttachment(
            index: index + 1, kind: "frame-\(offset + 1)", bytes: png.count, sha256: sessionFingerprint(png),
            timestampMs: frame.ms, video: videoHash)
          try png.write(to: staging.appendingPathComponent(item.filename), options: .atomic)
          attachments.append(item)
        }
      }
    }
    if let folder = draft.topic?.cloudFolderID {
      // Osobní nebo týmová složka aktivního účtu; owner relace odvodí server z folder_id.
      guard draft.topic?.cloudOrigin == c.endpoint,
        (folders ?? CloudFolders.shared.topics).contains(where: {
          $0.cloudFolderID == folder && $0.cloudOwnerID == draft.topic?.cloudOwnerID && $0.cloudOrigin == c.endpoint
        })
      else { throw CloudFailure.invalid }
    }
    // Doplnění nese revizi stažené relace, aby nepřepsalo úpravy z webu.
    var manifest = CloudManifest(
      title: heading, comment: draft.comment, configuration: config, template: template, captions: captions,
      images: images, folder_id: draft.topic?.cloudFolderID, base_images: base?.count,
      revision: base != nil && CloudManifest.validRevision(revision) ? revision : nil)
    // Nová relace jde rovnou do zvolené podsložky, pokud ji složka pořád má.
    if base == nil, let key = draft.subfolder, let id = UUID(uuidString: key), let folder = draft.topic?.cloudFolderID,
      (folders ?? CloudFolders.shared.topics).first(where: {
        $0.cloudFolderID == folder && $0.cloudOwnerID == draft.topic?.cloudOwnerID
      })?.subfolders?.contains(where: { $0.id == id }) == true
    {
      manifest.subfolder_id = id
    }
    guard manifest.fitsRequest else {
      throw CloudFailure(L("Text relace překračuje cloudový limit. Lokální data zůstávají zachovaná."))
    }
    let job = CloudJob(
      schemaVersion: 1, endpoint: c.endpoint, ownerID: owner, sessionID: id, manifest: manifest,
      base: base != nil && original?.captions.count == base?.count ? original : nil,
      attachments: attachments.isEmpty ? nil : attachments)
    let final = queue.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    if fm.fileExists(atPath: final.path) {
      guard let existing = readJob(final), existing.ownerID == owner, existing.endpoint == c.endpoint,
        existing.manifest == manifest
      else {
        throw base == nil
          ? CloudFailure.invalid
          : CloudFailure(L("Předchozí doplnění této relace ještě čeká na nahrání. Zkus to znovu po jeho dokončení."))
      }
      return id
    }
    try JSONEncoder().encode(job).write(to: staging.appendingPathComponent("job.json"), options: .atomic)
    try fm.moveItem(at: staging, to: final)
    // Mazání příloh až po úspěšném zařazení doplnění.
    if base != nil { try enqueueAttachmentRemoval(draft, sessionID: id) }
    didChange?()
    return id
  }
  private var removalsDirectory: URL { queue.appendingPathComponent(".attachment-removals", isDirectory: true) }
  /// Snímky znovuotevřené relace s odebraným kontextem; přílohy se na serveru smažou.
  static func removedAttachmentIndices(_ draft: Draft) -> [Int] {
    guard let removed = draft.removedContexts, !removed.isEmpty, let imported = draft.previous?.imported else {
      return []
    }
    return draft.images.enumerated().compactMap {
      imported[$0.element].map(removed.contains) == true ? $0.offset + 1 : nil
    }
  }
  func enqueueAttachmentRemoval(_ draft: Draft, sessionID: UUID) throws {
    let indices = Self.removedAttachmentIndices(draft)
    guard !indices.isEmpty, let c = connection, let owner = c.ownerID else { return }
    let record = SessionIndex.shared.all.first { $0.isCloud && $0.id == sessionID.uuidString.lowercased() }
    try storeRemoval(
      AttachmentRemoval(
        endpoint: c.endpoint, ownerID: owner, sessionID: sessionID, indices: indices,
        targets: Self.removalTargets(indices, record: record)))
    didChange?()
  }
  /// sha256 stažených příloh kontextu snímků podle indexu (z otisků souborů v indexu relací).
  fileprivate static func removalTargets(_ indices: [Int], record: SessionRecord?) -> [AttachmentRemoval.Target]? {
    guard let record else { return nil }
    let targets = indices.compactMap { index -> AttachmentRemoval.Target? in
      guard index >= 1, index <= record.images.count else { return nil }
      let stem = ((record.images[index - 1] as NSString).lastPathComponent as NSString).deletingPathExtension
      let shas = record.files.filter {
        [stem + ".context.json", stem + ".har"].contains(($0.key as NSString).lastPathComponent)
      }.map(\.value).sorted()
      return shas.isEmpty ? nil : AttachmentRemoval.Target(index: index, sha256: shas)
    }
    return targets.isEmpty ? nil : targets
  }
  /// Soubor fronty patří relaci a účtu: stejná relace ve dvou účtech (týmová) má dva soubory a nic se nepřepisuje.
  /// Starší soubor pojmenovaný jen podle relace se převezme, když patří stejnému účtu.
  private func removalFile(_ removal: AttachmentRemoval) -> URL {
    let lower = removal.sessionID.uuidString.lowercased()
    let account = SHA256.hash(data: Data((removal.endpoint + "|" + removal.ownerID.uuidString).utf8)).prefix(6).map {
      String(format: "%02x", $0)
    }.joined()
    let file = removalsDirectory.appendingPathComponent(lower + "-" + account + ".json")
    let legacy = removalsDirectory.appendingPathComponent(lower + ".json")
    if !fm.fileExists(atPath: file.path), let old = readRemoval(legacy), old.endpoint == removal.endpoint,
      old.ownerID == removal.ownerID
    {
      bestEffort("removal queue rename") { try fm.moveItem(at: legacy, to: file) }
    }
    return file
  }
  /// Zapíše mazání do fronty a sloučí ho s čekajícím mazáním stejného účtu.
  private func storeRemoval(_ removal: AttachmentRemoval) throws {
    try fm.createDirectory(
      at: removalsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let file = removalFile(removal)
    var merged = removal
    if let pending = readRemoval(file), pending.endpoint == removal.endpoint, pending.ownerID == removal.ownerID {
      merged.indices = Array(Set(pending.indices + removal.indices)).sorted()
      // Každá identita zůstává samostatně, i když dvě sdílí pozici (snímky se mezi uloženími posunuly);
      // index bez identity (starší fronta) zůstane poziční.
      var targets = pending.targets ?? []
      for target in removal.targets ?? [] where !targets.contains(target) { targets.append(target) }
      merged.targets = targets.isEmpty ? nil : targets
    }
    try JSONEncoder().encode(merged).write(to: file, options: .atomic)
  }
  private func removals() -> [(URL, AttachmentRemoval)] {
    guard let c = connection else { return [] }
    return ((try? fm.contentsOfDirectory(at: removalsDirectory, includingPropertiesForKeys: nil)) ?? []).filter {
      $0.pathExtension == "json"
    }.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { file in
      readRemoval(file).flatMap { $0.endpoint == c.endpoint && $0.ownerID == c.ownerID ? (file, $0) : nil }
    }
  }
  private func readRemoval(_ file: URL) -> AttachmentRemoval? {
    (try? boundedData(file, max: 1_048_576)).flatMap { try? JSONDecoder().decode(AttachmentRemoval.self, from: $0) }
  }
  /// Aktuální index snímku s mazanými přílohami podle sha256 v detailu relace, načteném těsně před mazáním; 0 = přílohy na serveru už nejsou.
  /// Vyhrává snímek s nejvíc shodnými přílohami; při shodě více snímků původní pozice, jinak nejbližší nižší (mazání na webu posouvá dolů).
  @MainActor private func currentIndex(
    _ item: AttachmentRemoval, _ target: AttachmentRemoval.Target, endpoint: CloudEndpoint, token: String
  ) async throws -> Int {
    let remote = try JSONDecoder().decode(
      Envelope<RemoteNote>.self,
      from: await CloudTransport.shared.request(
        endpoint, "/api/v1/sessions/" + item.sessionID.uuidString.lowercased(), token: token,
        limit: CloudTransport.jsonLimit)
    ).data
    let wanted = Set(target.sha256)
    let scored = remote.images.map { image in
      (
        image.index,
        Set((image.attachments ?? []).filter { ["context", "har"].contains($0.kind) }.map(\.sha256)).intersection(
          wanted
        ).count
      )
    }.filter { $0.1 > 0 }
    guard let best = scored.map(\.1).max() else { return 0 }
    let top = scored.filter { $0.1 == best }.map(\.0)
    return top.contains(target.index) ? target.index : (top.filter { $0 < target.index }.max() ?? top[0])
  }
  /// Mazání příloh čeká na nahrání doplnění stejné relace. Konečná je jen ověřená 404 z API (příloha ani relace na serveru není).
  /// Holá 404, koš (409 session_trashed) a souběh (409 job_conflict) se zkusí znovu s odstupem; 400 a 403 mazání odloží (Odložené…).
  @MainActor private func sendRemovals(endpoint: CloudEndpoint, connection c: CloudConnection) async throws {
    for (file, item) in removals() {
      if stopped(nil, item.sessionID) {
        try? fm.removeItem(at: file)
        continue
      }
      if jobs().contains(where: { $0.1.sessionID == item.sessionID }) { continue }
      let key = removalKey(file)
      if deferred(key) { continue }
      do {
        // Identita se dohledá v aktuální relaci před každým snímkem; 0 = přílohy už na serveru nejsou, nic se nemaže.
        // Index bez identity (starší fronta) se maže podle pozice.
        let identified = Set((item.targets ?? []).map(\.index))
        var positions: [(Int, AttachmentRemoval.Target?)] = (item.targets ?? []).map { ($0.index, $0) }
        positions += item.indices.filter { !identified.contains($0) }.map { ($0, nil) }
        for (index, identity) in positions where (1...30).contains(index) {
          var target = index
          if let identity { target = try await currentIndex(item, identity, endpoint: endpoint, token: c.token) }
          guard target > 0 else { continue }
          for kind in ["context", "har"] {
            do {
              _ = try await CloudTransport.shared.request(
                endpoint, "/api/v1/sessions/\(item.sessionID.uuidString.lowercased())/attachments/\(target)/\(kind)",
                method: "DELETE", token: c.token)
            } catch  where OutboxPolicy.disposition(for: error, operation: .removal) == .done {}
          }
        }
        settleRemoval(file, sent: item)
        clearFailure(key)
      } catch {
        switch OutboxPolicy.disposition(for: error, operation: .removal) {
        // Relace ověřeně není (404 detailu nebo mazání): přílohy s ní zmizely.
        case .done:
          settleRemoval(file, sent: item)
          clearFailure(key)
        // Odmítnutí (neplatný požadavek, cizí relace, zařízení bez práva) opakování nespraví; přílohy zůstávají na serveru.
        case .park:
          let failure = CloudFailure.of(error)
          let reason =
            failure.isRoleForbidden
            ? LF(
              "Kontext stránky z relace „%@“ v týmové složce smí odebrat jen autor nebo správce. V cloudu zůstal.",
              sessionTitle(item.sessionID))
            : LF(
              "Server odmítl odebrat kontext stránky z relace „%@“: %@", sessionTitle(item.sessionID), failure.message)
          if !parkRemoval(file, item, reason: reason) { holdUnparked(failure, key: key) }
          // Zařízení bez práva: aplikace ověří stav připojení hned, jako u ostatních front.
          if failure.isDeviceForbidden { onDeviceForbidden?(c.token) }
        default:
          let (stop, parkIt) = noteFailure(error, key: key)
          if stop { throw error }
          if parkIt {
            let reason = LF(
              "Odebrání kontextu stránky z relace „%@“ opakovaně selhalo: %@", sessionTitle(item.sessionID),
              (error as? CloudFailure)?.message ?? error.localizedDescription)
            if !parkRemoval(file, item, reason: reason) { holdUnparked(error, key: key) }
          }
        }
      }
    }
  }
  /// Název cloudové relace z indexu (pro hlášky fronty bez vlastního textu).
  private func sessionTitle(_ id: UUID) -> String {
    let lower = id.uuidString.lowercased()
    let title =
      SessionIndex.shared.all.first { $0.isCloud && $0.id == lower }?.title.trimmingCharacters(
        in: .whitespacesAndNewlines) ?? ""
    return title.isEmpty ? L("Relace bez názvu") : title
  }
  /// Odloží mazání příloh mezi odložené; když se odložení nepovede, zůstane ve frontě a hláška to říká. true = odloženo.
  @discardableResult private func parkRemoval(_ file: URL, _ item: AttachmentRemoval, reason: String) -> Bool {
    guard let target = try? parkedLocation("removal-" + item.sessionID.uuidString.lowercased()),
      bestEffort(
        "parked removal write",
        {
          try fm.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
          try JSONEncoder().encode(item).write(to: target.appendingPathComponent("removal.json"), options: .atomic)
        })
    else {
      lastError = LF(
        "Odebrání kontextu stránky z relace „%@“ se nepodařilo odeslat ani odložit. Zůstává ve frontě a zkusí se znovu.",
        sessionTitle(item.sessionID))
      return false
    }
    lastError = reason
    bestEffort("parked reason write") {
      try Data(reason.utf8).write(to: target.appendingPathComponent("reason.txt"), options: .atomic)
    }
    settleRemoval(file, sent: item)
    clearFailure(removalKey(file))
    didChange?()
    return true
  }
  /// Odeslané (nebo odložené) mazání se uzavře; indexy přidané do fronty během odesílání v ní zůstanou.
  private func settleRemoval(_ file: URL, sent: AttachmentRemoval) {
    // Soubor mezitím zmizel nebo patří jinému účtu (přepnutí účtu během odesílání): zůstane, jak je.
    guard var current = readRemoval(file), current.endpoint == sent.endpoint, current.ownerID == sent.ownerID,
      current.sessionID == sent.sessionID
    else { return }
    // Hotové jsou odeslané identity; nová identita na stejné pozici (zařazená během odesílání) zůstává.
    let sentTargets = sent.targets ?? []
    current.targets = current.targets?.filter { !sentTargets.contains($0) }
    if current.targets?.isEmpty == true { current.targets = nil }
    let identified = Set((current.targets ?? []).map(\.index))
    current.indices = current.indices.filter { !sent.indices.contains($0) || identified.contains($0) }
    if current.indices.isEmpty {
      bestEffort("removal queue removal") { try fm.removeItem(at: file) }
      return
    }
    // Nezapsaný zbytek nesmí zmizet: soubor zůstane celý a odeslané se příště dohledá znovu (identita bez shody nic nesmaže).
    bestEffort("removal queue write") { try JSONEncoder().encode(current).write(to: file, options: .atomic) }
  }
  /// Rozpracované doplnění relace, které ještě není potvrzené serverem.
  func hasPending(_ id: UUID) -> Bool {
    jobs().contains { $0.1.sessionID == id } || edits().contains { $0.1.sessionID == id }
  }
  // Úprava textu cloudové relace (PATCH) čeká ve frontě jako soubor, aby se neztratila bez sítě.
  struct CloudEdit: Codable {
    struct Fields: Codable, Equatable {
      var title: String
      var comment: String
      var captions: [String]
    }
    let endpoint: String
    let ownerID: UUID
    let sessionID: UUID
    var fields: Fields
    var revision: String?
    var base: Fields
    // Změna štítků; ve frontě štítků (.tag-edits) je text beze změny a sending je právě odesílaná část.
    var tags: TagChange? = nil
    var sending: TagChange? = nil
    /// Pořadí uložení úpravy; novější uložení během odesílání (PATCH) se pozná a nepřepíše ani nesmaže.
    var generation: Int? = nil
    /// Celá čekající změna štítků (odesílaná a novější).
    var allTags: TagChange? {
      let all = (sending ?? TagChange(add: [], remove: [])).then(tags ?? TagChange(add: [], remove: []))
      return all.isEmpty ? nil : all
    }
  }
  /// Přidané a odebrané štítky; pozdější změna stejného štítku vyhrává.
  struct TagChange: Codable, Equatable {
    var add: [String]
    var remove: [String]
    var isEmpty: Bool { add.isEmpty && remove.isEmpty }
    /// Navazující změna; štítek přidaný a zase odebraný před odesláním z požadavku zmizí.
    func then(_ next: TagChange) -> TagChange {
      let add = Set(add).subtracting(next.remove).union(Set(next.add).subtracting(remove))
      let remove = Set(remove).subtracting(next.add).union(Set(next.remove).subtracting(self.add))
      return TagChange(add: add.sorted(), remove: remove.subtracting(add).sorted())
    }
    /// Štítky po použití změny na seznam ze serveru.
    func applied(to tags: [String]) -> [String] { sortedTags(Array(Set(tags).subtracting(remove).union(add))) }
  }
  /// Změna štítků z .md ve frontě má stejný formát jako úprava (kvůli Odloženým a ukončení synchronizace).
  typealias TagEdit = CloudEdit
  private var tagsDirectory: URL { queue.appendingPathComponent(".tag-edits", isDirectory: true) }
  private func tagFile(_ id: UUID) -> URL { tagsDirectory.appendingPathComponent(id.uuidString.lowercased() + ".json") }
  private func readTagEdit(_ url: URL) -> TagEdit? { readEdit(url) }
  private func tagEdits() -> [(URL, TagEdit)] {
    guard let c = connection, let owner = c.ownerID else { return [] }
    return
      ((try? fm.contentsOfDirectory(at: tagsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))
      ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url in
        guard let edit = readTagEdit(url), edit.endpoint == c.endpoint, edit.ownerID == owner else { return nil }
        return (url, edit)
      }
  }
  /// Čekající změny štítků relace v pořadí použití (pro vykreslení .md se sloučenými štítky).
  func queuedTags(_ id: UUID) -> [TagChange] {
    guard let c = connection, let owner = c.ownerID, let edit = readTagEdit(tagFile(id)), edit.endpoint == c.endpoint,
      edit.ownerID == owner
    else { return [] }
    return [edit.sending, edit.tags].compactMap { $0 }.filter { !$0.isEmpty }
  }
  /// Změna štítků z .md jde do fronty; offline počká a opakuje se. Odesílaná část se nesčítá.
  @discardableResult func enqueueTags(_ change: TagChange, sessionID: UUID, folder: UUID?, base: CloudEdit.Fields)
    throws -> Bool
  {
    try requireAccount()
    guard let c = connection, let owner = c.ownerID else { throw CloudFailure.invalid }
    if stopped(folder, sessionID) { throw Self.stoppedFailure }
    let file = tagFile(sessionID)
    var next =
      readTagEdit(file).flatMap { $0.endpoint == c.endpoint && $0.ownerID == owner ? $0 : nil }
      ?? TagEdit(endpoint: c.endpoint, ownerID: owner, sessionID: sessionID, fields: base, revision: nil, base: base)
    let tags = (next.tags ?? TagChange(add: [], remove: [])).then(change)
    next.tags = tags.isEmpty ? nil : tags
    next.fields = base
    next.base = base
    if next.tags == nil && next.sending == nil {
      try? fm.removeItem(at: file)
      didChange?()
      return false
    }
    try fm.createDirectory(at: tagsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try JSONEncoder().encode(next).write(to: file, options: .atomic)
    didChange?()
    return true
  }
  /// Server odmítl štítky; soubor relace má zůstat místní.
  var onTagsRejected: ((UUID, TagChange) -> Void)?
  /// Štítky jdou PATCHem /tags; nejdřív odesílaná část, novější změny počkají na další průchod.
  @MainActor private func sendTags(endpoint: CloudEndpoint, token: String) async throws {
    for (file, _) in tagEdits() {
      // Fronta se mezitím mohla změnit; položka se čte až těsně před odesláním.
      guard let original = readTagEdit(file) else { continue }
      let id = original.sessionID
      let key = "tags:" + id.uuidString.lowercased()
      if jobs().contains(where: { $0.1.sessionID == id }) || deferred(key) || cooldown(.edit(id)) != nil { continue }
      var entry = original
      if entry.sending == nil {
        entry.sending = entry.tags
        entry.tags = nil
        try JSONEncoder().encode(entry).write(to: file, options: .atomic)
      }
      guard let change = entry.sending, !change.isEmpty else {
        settleTags(file)
        continue
      }
      if stopped(nil, id) {
        parkTagEdit(file, entry, change, reason: Self.stoppedFailure.message)
        continue
      }
      do {
        let body = try JSONSerialization.data(withJSONObject: ["add": change.add, "remove": change.remove])
        _ = try await CloudTransport.shared.request(
          endpoint, "/api/v1/sessions/" + id.uuidString.lowercased() + "/tags", method: "PATCH", token: token,
          body: body, limit: CloudTransport.jsonLimit)
        settleTags(file)
        clearFailure(key)
      } catch {
        switch OutboxPolicy.disposition(for: error, operation: .tags) {
        case .park(let cause):
          let rejected = CloudFailure.of(error)
          // Starší web: limit štítků přijde jako 409 resource_limit s obecným textem.
          let failure =
            rejected.status == 409 && rejected.has(.resourceLimit)
            ? rejected.withMessage(CloudTransport.message(.tagLimit, status: 409)) : rejected
          let reason: String
          switch cause {
          case .notFound:
            reason = L(
              "Úpravu relace se nepodařilo nahrát: relace v cloudu už neexistuje. Úprava zůstala odložená ve frontě.")
          case .sessionTrashed: reason = L("Relace je na webu v koši. Úprava zůstala odložená ve frontě.")
          case .roleForbidden:
            reason = LF(
              "Štítky relace „%@“ v týmové složce smí měnit jen autor nebo správce. Změna je v Odložených.",
              entry.fields.title)
          default: reason = LF("Server odmítl štítky relace „%@“: %@", entry.fields.title, failure.message)
          }
          // Neodložená změna zůstává ve frontě s odstupem a hláškou, která netvrdí, že je v Odložených.
          guard parkTagEdit(file, entry, change, reason: reason) else {
            holdUnparked(failure, key: key)
            lastError =
              cause == .notFound || cause == .sessionTrashed
              ? Self.unparkedReason(entry.fields.title, failure)
              : LF("Server odmítl štítky relace „%@“: %@", entry.fields.title, failure.message)
            continue
          }
          clearFailure(key)
          guard cause != .notFound && cause != .sessionTrashed else { continue }
          // Novější změna se vztahuje ke stavu bez odmítnutých štítků; jejich odebrání by server znovu odmítl.
          if var current = readTagEdit(file), let next = current.tags {
            let rest = CloudLibrary.TagChange(
              add: next.add.filter { !change.remove.contains($0) },
              remove: next.remove.filter { !change.add.contains($0) })
            current.tags = rest.isEmpty ? nil : rest
            if current.tags == nil && current.sending == nil {
              try? fm.removeItem(at: file)
            } else {
              bestEffort("tag queue write") { try JSONEncoder().encode(current).write(to: file, options: .atomic) }
            }
          }
        case .cooldown:
          let failure = CloudFailure.of(error)
          cooldowns[.edit(id)] = now().addingTimeInterval(max(900, failure.retryAfter) + Double.random(in: 0...2))
          if passQuota == nil { passQuota = failure.message }
        default:
          let (stop, parkIt) = noteFailure(error, key: key)
          if stop { throw error }
          let message = (error as? CloudFailure)?.message ?? error.localizedDescription
          if parkIt {
            let reason = LF("Nahrání relace „%@“ opakovaně selhalo: %@", entry.fields.title, message)
            if !parkTagEdit(file, entry, change, reason: reason) {
              holdUnparked(error, key: key)
              lastError = Self.unparkedReason(entry.fields.title, error)
            }
          } else {
            drainFailure = message
          }
        }
      }
    }
  }
  /// Odložení se nezapsalo: položka zůstává ve frontě s odstupem a hláška to říká.
  static func unparkedReason(_ title: String, _ error: Error) -> String {
    LF(
      "Změnu relace „%@“ se nepodařilo nahrát ani odložit: %@ Zůstává ve frontě a zkusí se znovu.", title,
      (error as? CloudFailure)?.message ?? error.localizedDescription)
  }
  /// Odeslaná část je hotová; novější změny ve frontě zůstanou.
  private func settleTags(_ file: URL) {
    guard var current = readTagEdit(file) else { return }
    current.sending = nil
    if current.tags == nil {
      try? fm.removeItem(at: file)
    } else {
      bestEffort("tag queue write") { try JSONEncoder().encode(current).write(to: file, options: .atomic) }
    }
  }
  /// Odloží odesílanou změnu štítků; novější změny ve frontě zůstanou.
  @discardableResult private func parkTagEdit(_ file: URL, _ entry: TagEdit, _ change: TagChange, reason: String)
    -> Bool
  {
    var parked = CloudEdit(
      endpoint: entry.endpoint, ownerID: entry.ownerID, sessionID: entry.sessionID, fields: entry.fields, revision: nil,
      base: entry.fields)
    parked.tags = change
    // Bez uložené odložené kopie zůstane změna ve frontě a hláška netvrdí, že je v Odložených.
    guard let target = try? parkedLocation("edit-" + entry.sessionID.uuidString.lowercased()) else { return false }
    guard
      bestEffort(
        "parked tag edit write",
        {
          try fm.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
          try JSONEncoder().encode(parked).write(to: target.appendingPathComponent("edit.json"), options: .atomic)
        })
    else {
      try? fm.removeItem(at: target)
      return false
    }
    bestEffort("parked reason write") {
      try Data(reason.utf8).write(to: target.appendingPathComponent("reason.txt"), options: .atomic)
    }
    lastError = reason
    settleTags(file)
    onTagsRejected?(entry.sessionID, change)
    return true
  }

  private var editsDirectory: URL { queue.appendingPathComponent(".edits", isDirectory: true) }
  private func readEdit(_ url: URL) -> CloudEdit? {
    guard let data = try? boundedData(url, max: 134_217_728) else { return nil }
    return try? JSONDecoder().decode(CloudEdit.self, from: data)
  }
  private func edits() -> [(URL, CloudEdit)] {
    guard let c = connection, let owner = c.ownerID else { return [] }
    return
      ((try? fm.contentsOfDirectory(at: editsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))
      ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url in
        guard let edit = readEdit(url), edit.endpoint == c.endpoint, edit.ownerID == owner else { return nil }
        return (url, edit)
      }
  }
  /// Texty relace z konceptu ve tvaru úpravy.
  static func editFields(_ draft: Draft) -> CloudEdit.Fields {
    // Prázdný název v AI složce zůstane prázdný, aby ho AI mohla doplnit.
    return CloudEdit.Fields(
      title: DefaultTitle.cloudTitle(draft.title, topic: draft.topic, allowAI: true), comment: draft.comment,
      captions: draft.images.map { draft.imageNotes?[$0] ?? "" })
  }
  /// Čekající text úpravy relace; znovu otevřená relace ho zobrazí místo staženého.
  func queuedEdit(_ id: UUID) -> CloudEdit.Fields? {
    edits().first { $0.1.sessionID == id && $0.1.fields != $0.1.base }?.1.fields
  }
  /// Uložení znovu otevřené cloudové relace bez nových snímků: jen text, obrázky se nesmí změnit.
  @discardableResult func enqueueEdit(
    _ draft: Draft, root: URL, sessionID: UUID, base shas: [String], original: CloudEdit.Fields, revision: String?,
    draftBase: CloudEdit.Fields? = nil
  ) throws -> Bool {
    try requireAccount()
    guard let c = connection, let owner = c.ownerID else { throw CloudFailure.invalid }
    if stopped(draft.topic?.cloudFolderID, sessionID) { throw Self.stoppedFailure }
    guard draft.images.count == shas.count else {
      throw CloudFailure(
        L("U cloudové relace lze jen přidávat nové snímky. Původní snímky nelze upravit, odebrat ani přeřadit."))
    }
    for (index, filename) in draft.images.enumerated() {
      let url = root.appendingPathComponent(filename)
      let raw = try boundedData(url, max: 52_428_800)
      guard
        sessionFingerprint(raw) == shas[index]
          || [true, false].contains(where: {
            (try? cloudImage(url, density: $0)).map(sessionFingerprint) == shas[index]
          })
      else {
        throw CloudFailure(
          L("U cloudové relace lze jen přidávat nové snímky. Původní snímky nelze upravit, odebrat ani přeřadit."))
      }
    }
    let fields = Self.editFields(draft)
    func valid(_ s: String, _ points: Int, _ bytes: Int) -> Bool {
      !s.contains("\0") && s.unicodeScalars.count <= points && s.utf8.count <= bytes
    }
    guard valid(fields.title, 500, 2000), valid(fields.comment, 100000, 100000),
      fields.captions.allSatisfy(CloudManifest.captionWithinLimits)
    else { throw CloudFailure(L("Text relace překračuje cloudový limit. Lokální data zůstávají zachovaná.")) }
    // Požadavek po JSON escapování musí projít serverovým stropem.
    guard
      ((try? JSONSerialization.data(withJSONObject: [
        "title": fields.title, "comment": fields.comment, "captions": fields.captions,
      ]).count) ?? .max) <= CloudManifest.requestLimit
    else { throw CloudFailure(L("Text relace překračuje cloudový limit. Lokální data zůstávají zachovaná.")) }
    // Mazání příloh až po ověření textu, aby neplatné uložení nic nesmazalo.
    try enqueueAttachmentRemoval(draft, sessionID: sessionID)
    let file = editsDirectory.appendingPathComponent(sessionID.uuidString.lowercased() + ".json")
    // Dřívější čekající úprava si drží původní základ pro sloučení.
    let pending = readEdit(file).flatMap { $0.endpoint == c.endpoint && $0.ownerID == owner ? $0 : nil }
    // Nová úprava se položí na čekající; pole změněné znovu vyhrává novější text.
    let next = pending.map { Self.overlay(fields, base: draftBase ?? original, onto: $0.fields) } ?? fields
    let base = pending?.base ?? draftBase ?? original
    // Vrácení na základ během odesílání PATCH: server po něm bude mít odesílaný text, takže se návrat musí poslat.
    guard next != base || editsInFlight.contains(sessionID) else {
      try? fm.removeItem(at: file)
      return false
    }
    try fm.createDirectory(
      at: editsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var edit = CloudEdit(
      endpoint: c.endpoint, ownerID: owner, sessionID: sessionID, fields: next, revision: pending?.revision ?? revision,
      base: base)
    edit.generation = (pending?.generation ?? 0) + 1
    try JSONEncoder().encode(edit).write(to: file, options: .atomic)
    didChange?()
    return true
  }
  /// Pole, která uživatel oproti svému základu nezměnil, převezmou hodnotu z čekající úpravy.
  static func overlay(_ local: CloudEdit.Fields, base: CloudEdit.Fields, onto queued: CloudEdit.Fields)
    -> CloudEdit.Fields
  {
    func caption(_ i: Int) -> String {
      let mine = local.captions[i]
      return i < base.captions.count && i < queued.captions.count && mine == base.captions[i]
        ? queued.captions[i] : mine
    }
    return CloudEdit.Fields(
      title: local.title == base.title ? queued.title : local.title,
      comment: local.comment == base.comment ? queued.comment : local.comment,
      captions: local.captions.indices.map(caption))
  }
  /// Relace, jejichž úprava se právě odesílá (PATCH nebo načtení pro sloučení).
  private var editsInFlight = Set<UUID>()
  /// Úpravy textu se pošlou PATCHem; při změně jinde se sloučí, nebo zůstanou místní s _cloud.md.
  @MainActor private func sendEdits(endpoint: CloudEndpoint, token: String) async throws {
    for (file, listed) in edits() {
      // Průchod čeká na síť u jiných relací; soubor se čte znovu, aby rozhodoval aktuální stav (novější uložení).
      guard let original = readEdit(file), original.sessionID == listed.sessionID, original.endpoint == listed.endpoint,
        original.ownerID == listed.ownerID
      else { continue }
      if stopped(nil, original.sessionID) {
        if !parkEdit(file, original, reason: Self.stoppedFailure.message) {
          holdUnparked(Self.stoppedFailure, key: "edit:" + original.sessionID.uuidString.lowercased())
        }
        continue
      }
      // Commit doplnění by souběžný PATCH přepsal; úprava počká, až se doplnění nahraje.
      if jobs().contains(where: { $0.1.sessionID == original.sessionID }) { continue }
      let key = "edit:" + original.sessionID.uuidString.lowercased()
      if deferred(key) || cooldown(.edit(original.sessionID)) != nil { continue }
      var edit = original
      let path = "/api/v1/sessions/" + edit.sessionID.uuidString.lowercased()
      // Odložené štítky vrácené do fronty patří do fronty štítků.
      if let change = edit.allTags {
        do { try enqueueTags(change, sessionID: edit.sessionID, folder: nil, base: edit.base) } catch { continue }
        edit.tags = nil
        edit.sending = nil
        if edit.fields == edit.base {
          try? fm.removeItem(at: file)
          continue
        }
        // Nezapsaný stav neublíží: PATCH soubor smaže, jinak se štítky příště zařadí znovu (sloučení je idempotentní).
        bestEffort("edit queue write") { try JSONEncoder().encode(edit).write(to: file, options: .atomic) }
      }
      // Návrat na základ uložený během dřívějšího odesílání se pošle i tak: odesílání mohlo na serveru proběhnout
      // (ztracená odpověď). PATCH se stejným textem nic nezmění, při jiné revizi sloučení soubor uzavře.
      editsInFlight.insert(edit.sessionID)
      defer { editsInFlight.remove(edit.sessionID) }
      do {
        // Bez revize se nejdřív načte stav serveru; PATCH s revizí null by server odmítl.
        if !CloudManifest.validRevision(edit.revision) {
          guard try await rebaseEdit(&edit, file: file, path: path, endpoint: endpoint, token: token) else { continue }
        }
        for _ in 0..<3 {
          let body: [String: Any] = [
            "title": edit.fields.title, "comment": edit.fields.comment, "captions": edit.fields.captions,
            "revision": edit.revision ?? "",
          ]
          do {
            let saved = try await CloudTransport.shared.request(
              endpoint, path, method: "PATCH", token: token, body: JSONSerialization.data(withJSONObject: body),
              limit: CloudTransport.jsonLimit)
            settleEdit(file, sent: edit, response: saved)
            clearFailure(key)
            break
          } catch let failure as CloudFailure where OutboxPolicy.disposition(for: failure, operation: .edit) == .rebase
          {
            guard try await rebaseEdit(&edit, file: file, path: path, endpoint: endpoint, token: token) else { break }
          }
        }
      } catch {
        switch OutboxPolicy.disposition(for: error, operation: .edit) {
        case .park(let cause):
          let failure = CloudFailure.of(error)
          let reason: String
          switch cause {
          case .sessionTrashed: reason = L("Relace je na webu v koši. Úprava zůstala odložená ve frontě.")
          // Cizí týmová relace: úprava zůstane v místním souboru a znovu se neposílá.
          case .roleForbidden:
            reason = LF(
              "Relaci „%@“ v týmové složce smí upravit jen autor nebo správce. Úprava zůstala jen v místním souboru.",
              edit.fields.title)
          case .notFound:
            reason = L(
              "Úpravu relace se nepodařilo nahrát: relace v cloudu už neexistuje. Úprava zůstala odložená ve frontě.")
          // Odmítnutý obsah (400, 413 mimo kvótu) se opakováním nespraví.
          default: reason = LF("Server odmítl úpravu relace „%@“: %@", edit.fields.title, failure.message)
          }
          if parkEditOrHold(file, edit, reason: reason, error: failure), cause == .roleForbidden {
            onEditConflict?(edit.sessionID, edit.fields)
          }
        // Úprava nezná složku; tarif nebo úložiště odloží jen ji, ne celou frontu.
        case .cooldown:
          let failure = CloudFailure.of(error)
          cooldowns[.edit(edit.sessionID)] = now().addingTimeInterval(
            max(900, failure.retryAfter) + Double.random(in: 0...2))
          if passQuota == nil { passQuota = failure.message }
        default:
          // Holá 404 a 405 (proxy, nasazení; PATCH server má) jsou přechodné a zkusí se znovu.
          let (stop, parkIt) = noteFailure(error, key: key)
          if stop { throw error }
          let message = (error as? CloudFailure)?.message ?? error.localizedDescription
          if parkIt {
            parkEditOrHold(
              file, edit, reason: LF("Nahrání relace „%@“ opakovaně selhalo: %@", edit.fields.title, message),
              error: error)
          } else {
            drainFailure = message
          }
        }
      }
    }
  }
  /// Odloží úpravu a hlášku zapíše do lastError; když se odložení nezapíše, úprava zůstane ve frontě s odstupem
  /// a hláška netvrdí, že je odložená. true = odloženo.
  @discardableResult private func parkEditOrHold(_ file: URL, _ edit: CloudEdit, reason: String, error: Error) -> Bool {
    if parkEdit(file, edit, reason: reason) {
      lastError = reason
      return true
    }
    holdUnparked(error, key: "edit:" + edit.sessionID.uuidString.lowercased())
    lastError = Self.unparkedReason(edit.fields.title, error)
    return false
  }
  /// Odeslaná úprava je hotová. Novější uložení během PATCH zůstane ve frontě se základem a revizí podle serveru.
  private func settleEdit(_ file: URL, sent: CloudEdit, response: Data) {
    guard var current = readEdit(file), current.generation != sent.generation, current.endpoint == sent.endpoint,
      current.ownerID == sent.ownerID
    else {
      bestEffort("edit queue removal") { if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) } }
      return
    }
    let revision = (try? JSONDecoder().decode(Envelope<EditedSession>.self, from: response))?.data.revision?.value
    // Bez revize z odpovědi se před dalším PATCH načte stav serveru (rebase).
    current.base = sent.fields
    current.revision = revision.flatMap { CloudManifest.validRevision($0) ? $0 : nil }
    if current.fields == current.base && current.allTags == nil {
      try? fm.removeItem(at: file)
      return
    }
    bestEffort("edit queue write") { try JSONEncoder().encode(current).write(to: file, options: .atomic) }
  }
  /// Soubor fronty má novější uložení, než je odesílaná úprava.
  private func editSuperseded(_ file: URL, _ edit: CloudEdit) -> Bool {
    readEdit(file).map { $0.generation != edit.generation } ?? false
  }
  /// Načte relaci ze serveru, sloučí úpravu a převezme revizi; při střetu úpravu odloží.
  @MainActor private func rebaseEdit(
    _ edit: inout CloudEdit, file: URL, path: String, endpoint: CloudEndpoint, token: String
  ) async throws -> Bool {
    let remote = try JSONDecoder().decode(
      Envelope<EditedSession>.self,
      from: await CloudTransport.shared.request(endpoint, path, token: token, limit: CloudTransport.jsonLimit)
    ).data
    guard let revision = remote.revision?.value, CloudManifest.validRevision(revision) else {
      throw CloudFailure.invalid
    }
    // Uložení během načítání: příští průchod pošle novější úpravu (i se sloučením), stará se neslučuje ani neodkládá.
    if editSuperseded(file, edit) { return false }
    let theirs = CloudEdit.Fields(title: remote.title, comment: remote.comment, captions: remote.captions)
    guard let merged = Self.merge(edit.fields, base: edit.base, remote: theirs) else {
      // Konflikt: místní verze zůstane v souboru, cloudová se stáhne vedle jako _cloud.md.
      let reason = LF(
        "Relace „%@“ byla mezitím změněna jinde. Tvoje úprava zůstala v místním souboru, cloudová verze je vedle jako _cloud.md.",
        edit.fields.title)
      if parkEditOrHold(file, edit, reason: reason, error: CloudFailure(reason, status: 409, code: .sessionChanged)) {
        onEditConflict?(edit.sessionID, edit.fields)
      }
      return false
    }
    // Další sloučení vychází z právě načtené verze serveru.
    edit.fields = merged
    edit.revision = revision
    edit.base = theirs
    if merged == theirs {
      try? fm.removeItem(at: file)
      return false
    }
    try JSONEncoder().encode(edit).write(to: file, options: .atomic)
    return true
  }
  /// Sloučení po pole: co změnil jen jeden, vyhraje; stejné pole změněné oběma je konflikt.
  static func merge(_ local: CloudEdit.Fields, base: CloudEdit.Fields, remote: CloudEdit.Fields) -> CloudEdit.Fields? {
    func pick(_ mine: String, _ old: String, _ theirs: String) -> String? {
      mine == old ? theirs : (theirs == old || theirs == mine ? mine : nil)
    }
    guard let title = pick(local.title, base.title, remote.title),
      let comment = pick(local.comment, base.comment, remote.comment)
    else { return nil }
    // Ubyly snímky (smazání na webu): čísla se posunula a popisky po pozicích by trefily jiný snímek.
    // Přidání jde jen na konec, takže pozice zůstávají; smazání a pak přidání počet nepozná (chce identitu snímků).
    if remote.captions.count < base.captions.count && local.captions != base.captions { return nil }
    var captions = remote.captions
    for i in local.captions.indices where i < captions.count {
      guard let value = pick(local.captions[i], i < base.captions.count ? base.captions[i] : "", captions[i]) else {
        return nil
      }
      captions[i] = value
    }
    return CloudEdit.Fields(title: title, comment: comment, captions: captions)
  }
  private var conflictsDirectory: URL { queue.appendingPathComponent(".conflicts", isDirectory: true) }
  private func parkedLocation(_ name: String) throws -> URL {
    try fm.createDirectory(
      at: conflictsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return conflictsDirectory.appendingPathComponent(
      uniqueName(name + "-" + String(Int(now().timeIntervalSince1970))) {
        fm.fileExists(atPath: self.conflictsDirectory.appendingPathComponent($0).path)
      }, isDirectory: true)
  }
  /// false: odložená kopie se nezapsala a úprava zůstává ve frontě i se svým počtem chyb (odstup běží dál).
  @discardableResult private func parkEdit(_ file: URL, _ original: CloudEdit, reason: String) -> Bool {
    // Novější uložení během odesílání obsahuje i odesílané změny (překryv); odloží se ono, ne starší kopie.
    let latest = readEdit(file).flatMap {
      $0.sessionID == original.sessionID && $0.endpoint == original.endpoint && $0.ownerID == original.ownerID
        && $0.generation != original.generation ? $0 : nil
    }
    var edit = latest ?? original
    edit.tags = edit.allTags
    edit.sending = nil
    guard let target = try? parkedLocation("edit-" + edit.sessionID.uuidString.lowercased()),
      bestEffort(
        "parked edit directory",
        {
          try fm.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        })
    else { return false }
    // Do odložené úpravy se zapíše aktuální stav, ne původní soubor.
    if bestEffort(
      "parked edit write",
      { try JSONEncoder().encode(edit).write(to: target.appendingPathComponent("edit.json"), options: .atomic) })
    {
      // Úprava nesmí zůstat zároveň ve frontě a v Odložených: bez odebrání z fronty se odložená kopie zahodí.
      guard bestEffort("edit queue removal", { if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) } })
      else {
        try? fm.removeItem(at: target)
        return false
      }
    } else if !bestEffort(
      "parked edit move", { try fm.moveItem(at: file, to: target.appendingPathComponent("edit.json")) })
    {
      try? fm.removeItem(at: target)
      return false
    }
    bestEffort("parked reason write") {
      try Data(reason.utf8).write(to: target.appendingPathComponent("reason.txt"), options: .atomic)
    }
    clearFailure("edit:" + edit.sessionID.uuidString.lowercased())
    didChange?()
    return true
  }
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
  private func clearFailure(_ key: String) {
    var all = failures()
    if all.removeValue(forKey: key) != nil { saveFailures(all) }
  }
  /// Mazání příloh má odstup po souboru fronty (relace a účet); odložení nebo zahození položky ruší odstupy relace ve všech účtech.
  private func clearRemovalFailures(_ session: String) {
    var all = failures()
    let keys = all.keys.filter { $0 == "removal:" + session || $0.hasPrefix("removal:" + session + "-") }
    guard !keys.isEmpty else { return }
    for key in keys { all.removeValue(forKey: key) }
    saveFailures(all)
  }
  private func removalKey(_ file: URL) -> String { "removal:" + file.deletingPathExtension().lastPathComponent }
  private func deferred(_ key: String) -> Bool { (failures()[key]?.next ?? 0) > now().timeIntervalSince1970 }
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
  private func holdUnparked(_ error: Error, key: String) {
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
  private func noteFailure(_ error: Error, key: String) -> (stop: Bool, park: Bool) {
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
  private var drainFailure: String?
  // Hláška tarifu nebo úložiště z tohoto průchodu; nezastaví frontu jako lastError.
  private var passQuota: String?
  // Požadavek během běžícího průchodu se zopakuje hned po něm; volající počká na jeho konec.
  private var syncAgain = false
  private var syncWaiters: [CheckedContinuation<Void, Never>] = []
  // Cloudové složky změněné nahráváním; po uložení se stáhnou. Úprava nebo mazání = všechny složky.
  private var uploadedFolders = Set<UUID>(), changedAll = false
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
      let current = try JSONDecoder().decode(Envelope<CloudOwner>.self, from: me).data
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
  /// Chyba jedné úlohy: trvalá se po opakování odloží, přechodná počká; true zastaví celou frontu.
  @MainActor private func jobFailed(_ error: Error, key: String, directory: URL, job: CloudJob) throws -> Bool {
    let (stop, parkIt) = noteFailure(error, key: key)
    if stop { return true }
    let message =
      (error as? CloudFailure)?.message ?? L("Přenos se nezdařil. Lokální fronta zůstává zachovaná pro další pokus.")
    if parkIt {
      parkJobOrHold(
        directory, job,
        reason: (error as? CloudFailure)?.status == 413
          ? LF("Relace „%@“ se nenahrála: %@", job.manifest.title, message)
          : LF("Nahrání relace „%@“ opakovaně selhalo: %@", job.manifest.title, message))
    } else {
      drainFailure = message
    }
    return false
  }
  /// Vrací čekání na AI název nové relace; úloha je z fronty pryč už po nahrání.
  @MainActor private func upload(
    _ directory: URL, _ original: CloudJob, endpoint: CloudEndpoint, connection c: CloudConnection, owner: UUID
  ) async throws -> Task<Void, Never>? {
    var job = original
    let path = "/api/v1/uploads/" + job.sessionID.uuidString.lowercased()
    let created = try await CloudTransport.shared.request(
      endpoint, path, method: "PUT", token: c.token, body: JSONEncoder().encode(job.manifest))
    var state = try JSONDecoder().decode(Envelope<UploadStatus>.self, from: created).data
    func validate(_ state: UploadStatus) throws {
      guard state.session_id == job.sessionID,
        state.manifest_digest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
        job.manifestDigest == nil || job.manifestDigest == state.manifest_digest,
        Set(state.confirmed_indices).count == state.confirmed_indices.count,
        state.confirmed_indices.allSatisfy({ $0 >= 1 && $0 <= job.manifest.images.count }),
        ["uploading", "committed"].contains(state.state)
      else { throw CloudFailure.invalid }
    }
    try validate(state)
    if job.manifestDigest == nil {
      job.manifestDigest = state.manifest_digest
      try JSONEncoder().encode(job).write(to: directory.appendingPathComponent("job.json"), options: .atomic)
    }
    if state.state != "committed" {
      for image in job.manifest.images where !state.confirmed_indices.contains(image.index) {
        let file = directory.appendingPathComponent("\(image.index).png")
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard data.count == image.bytes, sessionFingerprint(data) == image.sha256 else { throw CloudFailure.invalid }
        _ = try await CloudTransport.shared.request(
          endpoint, path + "/images/\(image.index)", method: "PUT", token: c.token, file: file)
      }
      let committed = try await CloudTransport.shared.request(
        endpoint, path + "/commit", method: "POST", token: c.token)
      state = try JSONDecoder().decode(Envelope<UploadStatus>.self, from: committed).data
      try validate(state)
    }
    guard state.state == "committed", job.manifestDigest == state.manifest_digest,
      Set(state.confirmed_indices) == Set(job.manifest.images.map(\.index))
    else { throw CloudFailure.invalid }
    // Doplněná relace přepíše účtenku novým digestem; ID relace zůstává.
    let receipt = committedFile(job.sessionID, c)
    try fm.createDirectory(
      at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
    )
    // Složka se stáhne po uložení, i když přílohy ještě selžou.
    if let folder = job.manifest.folder_id { uploadedFolders.insert(folder) } else { changedAll = true }
    try JSONEncoder().encode(
      CommittedUpload(
        owner: owner, origin: c.endpoint, id: job.sessionID, folder: job.manifest.folder_id,
        digest: state.manifest_digest)
    ).write(to: receipt, options: .atomic)
    // Přílohy až po commitu a účtence; dočasná chyba nechá job ve frontě, opakování pošle znovu, stejný hash server jen potvrdí.
    var videoRejected: String? = nil
    var rejectedVideos = Set<Int>()
    for item in job.attachments ?? [] {
      let file = directory.appendingPathComponent(item.filename)
      guard CloudAttachment.validKind(item.kind),
        !item.isContext || cloudAttachmentAllowed(directory, index: item.index, folder: job.manifest.folder_id)
      else { continue }
      // Snímky k odmítnutému videu server nepřijme (409); job se hned odloží.
      if item.kind.hasPrefix("frame-"), rejectedVideos.contains(item.index) { continue }
      guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.count == item.bytes,
        data.count <= item.sizeLimit, sessionFingerprint(data) == item.sha256
      else { continue }
      var headers = ["Content-Type": item.contentType, "x-bytes": String(item.bytes), "x-sha256": item.sha256]
      if let ms = item.timestampMs, let video = item.video {
        headers["x-timestamp-ms"] = String(ms)
        headers["x-video-sha256"] = video
      }
      if item.kind == "video", let started = item.startedAtMs { headers["x-started-at-ms"] = String(started) }
      do {
        _ = try await CloudTransport.shared.request(
          endpoint, "/api/v1/sessions/\(job.sessionID.uuidString.lowercased())/attachments/\(item.index)/\(item.kind)",
          method: "PUT", token: c.token, file: file,
          headers: headers)
      } catch let failure as CloudFailure where OutboxPolicy.disposition(for: failure, operation: .attachment) == .skip
      {
        // Odmítnutá příloha relaci neblokuje; snímky jsou už v cloudu, uživatel dostane hlášku.
        lastError =
          item.isContext
          ? LF("Kontext snímku %ld se do cloudu nenahrál: %@", item.index, failure.message)
          : LF("Video položky %ld se do cloudu nenahrálo: %@", item.index, failure.message)
        if item.kind == "video" {
          videoRejected = lastError
          rejectedVideos.insert(item.index)
        }
      }
    }
    // Odmítnuté video je jediná kopie záznamu; job se odloží, místo aby se smazal.
    if let videoRejected {
      parkJobOrHold(directory, job, reason: videoRejected, report: false)
      return nil
    }
    // Nová relace bez názvu (AI složka): AI název se čeká před stažením, souběžně s dalšími úlohami.
    try fm.removeItem(at: directory)
    guard job.manifest.base_images == nil, job.manifest.title.isEmpty else { return nil }
    let id = job.sessionID
    return Task { @MainActor in await self.requestAITitle(id, endpoint: endpoint, token: c.token) }
  }
  /// Server zkusí AI název hned; po 15 s nebo při chybě zůstane výchozí název a worker ho dodá později.
  @MainActor private func requestAITitle(_ id: UUID, endpoint: CloudEndpoint, token: String) async {
    let path = "/api/v1/sessions/" + id.uuidString.lowercased() + "/ai-title"
    let call = Task { try? await CloudTransport.shared.request(endpoint, path, method: "POST", token: token) }
    let limit = Task {
      try? await Task.sleep(nanoseconds: Self.aiTitleWait)
      call.cancel()
    }
    _ = await call.value
    limit.cancel()
  }
  static var aiTitleWait: UInt64 = 15_000_000_000
  /// Odloží úlohu; když se přesun nepovede, úloha zůstane ve frontě s odstupem (průchod pokračuje dalšími)
  /// a hláška netvrdí, že je odložená. report: hláška odložení do lastError. true = odloženo.
  @discardableResult private func parkJobOrHold(_ directory: URL, _ job: CloudJob, reason: String, report: Bool = true)
    -> Bool
  {
    do {
      try park(directory, job, reason: reason)
      if report { lastError = reason }
      return true
    } catch {
      holdUnparked(error, key: "job:" + directory.lastPathComponent)
      lastError = Self.unparkedReason(job.manifest.title, error)
      return false
    }
  }
  private func park(_ directory: URL, _ job: CloudJob, reason: String) throws {
    let target = try parkedLocation(job.sessionID.uuidString.lowercased())
    try fm.moveItem(at: directory, to: target)
    bestEffort("parked reason write") {
      try Data(reason.utf8).write(to: target.appendingPathComponent("reason.txt"), options: .atomic)
    }
    clearFailure("job:" + directory.lastPathComponent)
    didChange?()
  }
  @MainActor private func rebase(_ directory: URL, _ job: CloudJob, endpoint: CloudEndpoint, token: String) async throws
  {
    guard let oldBase = job.manifest.base_images else { throw CloudFailure.invalid }
    let path = "/api/v1/sessions/" + job.sessionID.uuidString.lowercased()
    let remote = try JSONDecoder().decode(
      Envelope<RemoteSession>.self,
      from: await CloudTransport.shared.request(endpoint, path, token: token, limit: CloudTransport.jsonLimit)
    ).data
    guard remote.id == job.sessionID, remote.captions.count == remote.images.count,
      (1...30).contains(remote.images.count), remote.images.count >= oldBase,
      remote.images.enumerated().allSatisfy({
        $0.element.index == $0.offset + 1 && $0.element.path == path + "/images/\($0.offset+1)"
      })
    else { throw CloudFailure.invalid }
    let added = Array(job.manifest.images[oldBase...])
    let addedCaptions = Array(job.manifest.captions[oldBase...])
    guard remote.images.count + added.count <= 30 else {
      throw CloudFailure(L("Relace by po doplnění překročila cloudový limit 30 snímků."))
    }
    // Texty: základ je stažená verze, cizí jsou serverové, naše z úlohy; stejné pole změněné oběma je konflikt.
    let theirs = CloudEdit.Fields(title: remote.title, comment: remote.comment, captions: remote.captions)
    let ours = CloudEdit.Fields(
      title: job.manifest.title, comment: job.manifest.comment, captions: Array(job.manifest.captions[..<oldBase]))
    let merged: CloudEdit.Fields
    if let base = job.base {
      guard let value = Self.merge(ours, base: base, remote: theirs) else {
        let reason = LF(
          "Relace „%@“ byla mezitím změněna jinde ve stejném textu. Doplnění se neodeslalo a zůstalo odložené.",
          job.manifest.title)
        parkJobOrHold(directory, job, reason: reason)
        return
      }
      merged = value
    } else {
      // Starší úloha bez základu: popisky původních snímků zůstávají z tohoto Macu.
      merged = CloudEdit.Fields(
        title: ours.title, comment: ours.comment,
        captions: remote.captions.indices.map { $0 < oldBase ? ours.captions[$0] : remote.captions[$0] })
    }
    let staging = queue.appendingPathComponent(".rebase-" + job.sessionID.uuidString.lowercased(), isDirectory: true)
    try? fm.removeItem(at: staging)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: staging) }
    var images: [CloudManifest.Image] = []
    for image in remote.images {
      let data = try await CloudTransport.shared.request(
        endpoint, image.path, token: token, limit: CloudTransport.imageLimit)
      guard connection?.token == token, data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
        throw CloudFailure.invalid
      }
      try data.write(to: staging.appendingPathComponent("\(image.index).png"), options: .atomic)
      images.append(.init(index: image.index, bytes: data.count, sha256: sessionFingerprint(data)))
    }
    var attachments: [CloudAttachment] = []
    for image in added {
      let index = images.count + 1
      try fm.copyItem(
        at: directory.appendingPathComponent("\(image.index).png"), to: staging.appendingPathComponent("\(index).png"))
      images.append(.init(index: index, bytes: image.bytes, sha256: image.sha256))
      // Přílohy jdou s novým indexem snímku.
      for item in (job.attachments ?? []) where item.index == image.index {
        let moved = CloudAttachment(
          index: index, kind: item.kind, bytes: item.bytes, sha256: item.sha256, timestampMs: item.timestampMs,
          video: item.video, durationMs: item.durationMs, width: item.width, height: item.height,
          startedAtMs: item.startedAtMs)
        try fm.copyItem(
          at: directory.appendingPathComponent(item.filename), to: staging.appendingPathComponent(moved.filename))
        attachments.append(moved)
      }
    }
    let revision = remote.revision.map(\.value).flatMap { CloudManifest.validRevision($0) ? $0 : nil }
    let manifest = CloudManifest(
      title: merged.title, comment: merged.comment, configuration: job.manifest.configuration,
      template: job.manifest.template, captions: merged.captions + addedCaptions, images: images,
      folder_id: job.manifest.folder_id, base_images: remote.images.count, revision: revision)
    guard manifest.valid else { throw CloudFailure(L("Relace by po doplnění překročila cloudový limit 30 snímků.")) }
    guard manifest.fitsRequest else {
      throw CloudFailure(L("Text relace překračuje cloudový limit. Lokální data zůstávají zachovaná."))
    }
    try JSONEncoder().encode(
      CloudJob(
        schemaVersion: 1, endpoint: job.endpoint, ownerID: job.ownerID, sessionID: job.sessionID, manifest: manifest,
        base: theirs, attachments: attachments.isEmpty ? nil : attachments)
    ).write(to: staging.appendingPathComponent("job.json"), options: .atomic)
    _ = try fm.replaceItemAt(directory, withItemAt: staging)
  }
  // Odložené a osiřelé položky fronty: vždy viditelné s možností Zkusit znovu / Uložit lokálně / Zahodit.
  struct ParkedItem {
    enum Kind { case upload, addition, edit, removal }
    let url: URL
    let kind: Kind
    let sessionID: UUID
    let title: String
    let reason: String?
    // Položka jiného účtu nebo bez připojení zůstala ve frontě.
    let stranded: Bool
    let retryable: Bool
  }
  private func belongs(_ endpoint: String, _ owner: UUID) -> Bool {
    connection?.endpoint == endpoint && connection?.ownerID == owner
  }
  var parkedItems: [ParkedItem] {
    var result: [ParkedItem] = []
    for url
      in ((try? fm.contentsOfDirectory(
        at: conflictsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []).sorted(by: {
        $0.lastPathComponent < $1.lastPathComponent
      })
    {
      let reason = (try? String(contentsOf: url.appendingPathComponent("reason.txt"), encoding: .utf8)).flatMap {
        $0.isEmpty ? nil : $0
      }
      if let job = readJob(url, strict: false) {
        result.append(
          ParkedItem(
            url: url, kind: job.manifest.base_images == nil ? .upload : .addition, sessionID: job.sessionID,
            title: job.manifest.title, reason: reason, stranded: false, retryable: belongs(job.endpoint, job.ownerID)))
      } else if let edit = readEdit(
        url.hasDirectoryPath || url.pathExtension.isEmpty ? url.appendingPathComponent("edit.json") : url)
        ?? readEdit(url)
      {
        result.append(
          ParkedItem(
            url: url, kind: .edit, sessionID: edit.sessionID, title: edit.fields.title, reason: reason, stranded: false,
            retryable: belongs(edit.endpoint, edit.ownerID)))
      } else if let removal = readRemoval(url.appendingPathComponent("removal.json")) {
        result.append(
          ParkedItem(
            url: url, kind: .removal, sessionID: removal.sessionID, title: sessionTitle(removal.sessionID),
            reason: reason, stranded: false, retryable: belongs(removal.endpoint, removal.ownerID)))
      }
    }
    // Fronta jiného účtu (nebo po odpojení) se nenahrává, ale nesmí zmizet z očí.
    for directory in entries() {
      if let job = readJob(directory), !belongs(job.endpoint, job.ownerID) {
        result.append(
          ParkedItem(
            url: directory, kind: job.manifest.base_images == nil ? .upload : .addition, sessionID: job.sessionID,
            title: job.manifest.title, reason: nil, stranded: true, retryable: false))
      }
    }
    for file
      in ((try? fm.contentsOfDirectory(
        at: editsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
    {
      if let edit = readEdit(file), !belongs(edit.endpoint, edit.ownerID) {
        result.append(
          ParkedItem(
            url: file, kind: .edit, sessionID: edit.sessionID, title: edit.fields.title, reason: nil, stranded: true,
            retryable: false))
      }
    }
    for file
      in ((try? fm.contentsOfDirectory(at: tagsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))
      ?? [])
    {
      if let edit = readEdit(file), !belongs(edit.endpoint, edit.ownerID) {
        result.append(
          ParkedItem(
            url: file, kind: .edit, sessionID: edit.sessionID, title: edit.fields.title, reason: nil, stranded: true,
            retryable: false))
      }
    }
    return result
  }
  private func editFile(_ item: ParkedItem) -> URL {
    item.url.pathExtension.lowercased() == "json" ? item.url : item.url.appendingPathComponent("edit.json")
  }
  /// Složka nebo relace, jejíž synchronizaci tento Mac ukončil; nastavuje AppDelegate.
  var isStopped: ((UUID?, UUID) -> Bool)?
  private func stopped(_ folder: UUID?, _ session: UUID) -> Bool { isStopped?(folder, session) ?? false }
  static var stoppedFailure: CloudFailure {
    var failure = CloudFailure(
      L(
        "Složka se na tomto Macu už nesynchronizuje. Do cloudu se nic neodešle; relaci ulož lokálně nebo do jiné složky."
      ))
    failure.local = .folderStopped
    return failure
  }
  /// Položku, kterou se nepodařilo uložit lokálně, přesune mezi odložené (Odložené…).
  func parkStopped(_ item: ParkedItem) throws {
    if item.kind == .edit {
      guard let edit = readEdit(editFile(item)) else { throw CloudFailure.invalid }
      guard parkEdit(editFile(item), edit, reason: Self.stoppedFailure.message) else {
        throw CloudFailure(L("Úpravu se nepodařilo odložit. Zůstává ve frontě."))
      }
      return
    }
    guard let job = readJob(item.url, strict: false) else { throw CloudFailure.invalid }
    try park(item.url, job, reason: Self.stoppedFailure.message)
  }
  /// Čekající nahrání, doplnění a úpravy jedné cloudové složky; relace složky podle ID z indexu.
  func folderQueue(folder: UUID, sessions: Set<UUID>) -> [ParkedItem] {
    var result: [ParkedItem] = []
    for (url, job) in jobs() where job.manifest.folder_id == folder || sessions.contains(job.sessionID) {
      result.append(
        ParkedItem(
          url: url, kind: job.manifest.base_images == nil ? .upload : .addition, sessionID: job.sessionID,
          title: job.manifest.title, reason: nil, stranded: false, retryable: false))
    }
    for (url, edit) in edits() where sessions.contains(edit.sessionID) {
      result.append(
        ParkedItem(
          url: url, kind: .edit, sessionID: edit.sessionID, title: edit.fields.title, reason: nil, stranded: false,
          retryable: false))
    }
    for (url, edit) in tagEdits() where sessions.contains(edit.sessionID) {
      result.append(
        ParkedItem(
          url: url, kind: .edit, sessionID: edit.sessionID, title: edit.fields.title, reason: nil, stranded: false,
          retryable: false))
    }
    return result
  }
  /// Čekající i odložená mazání příloh relací složky; po ukončení synchronizace se už neposílají.
  func folderRemovals(sessions: Set<UUID>) -> [URL] {
    removals().filter { sessions.contains($0.1.sessionID) }.map(\.0)
      + parkedItems.filter { $0.kind == .removal && sessions.contains($0.sessionID) }.map(\.url)
  }
  func dropRemovals(_ files: [URL]) {
    for file in files { try? fm.removeItem(at: file) }
    didChange?()
  }
  /// Text čekající úpravy (pro zápis do místního souboru).
  func editFields(_ item: ParkedItem) -> CloudEdit.Fields? {
    item.kind == .edit ? readEdit(editFile(item))?.fields : nil
  }
  /// Vrátí odloženou položku do fronty a vynuluje její chyby.
  func retryParked(_ item: ParkedItem) throws {
    guard item.retryable, !item.stranded else { throw CloudFailure.invalid }
    let lower = item.sessionID.uuidString.lowercased()
    if item.kind == .removal {
      // Čekající mazání stejné relace se sloučí; indexy se nezdvojí.
      guard let removal = readRemoval(item.url.appendingPathComponent("removal.json")) else {
        throw CloudFailure.invalid
      }
      // Ukončená synchronizace by mazání z fronty zahodila; zůstane odložené.
      if stopped(nil, item.sessionID) { throw Self.stoppedFailure }
      try storeRemoval(removal)
      try fm.removeItem(at: item.url)
      clearRemovalFailures(lower)
      retryAt = .distantPast
      didChange?()
      return
    }
    if item.kind == .edit {
      let target = editsDirectory.appendingPathComponent(lower + ".json")
      guard !fm.fileExists(atPath: target.path) else {
        throw CloudFailure(L("Pro tuto relaci už čeká jiná úprava. Zkus to znovu po jejím nahrání."))
      }
      try fm.createDirectory(
        at: editsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try fm.moveItem(at: editFile(item), to: target)
      if item.url != editFile(item) { try? fm.removeItem(at: item.url) }
    } else {
      let target = queue.appendingPathComponent(lower, isDirectory: true)
      guard !fm.fileExists(atPath: target.path) else {
        throw CloudFailure(L("Předchozí doplnění této relace ještě čeká na nahrání. Zkus to znovu po jeho dokončení."))
      }
      try? fm.removeItem(at: item.url.appendingPathComponent("reason.txt"))
      try fm.moveItem(at: item.url, to: target)
    }
    clearFailure("job:" + lower)
    clearFailure("edit:" + lower)
    retryAt = .distantPast
    didChange?()
  }
  /// Uloží obsah položky jako místní relaci do zvoleného adresáře a položku z fronty odebere.
  /// `onlyAdded`: u doplnění jen nové snímky (původní relace na disku už je).
  @discardableResult func saveParkedLocally(_ item: ParkedItem, to folder: URL, onlyAdded: Bool = false) throws -> URL {
    // Mazání příloh nemá co uložit.
    if item.kind == .removal { throw CloudFailure.invalid }
    if item.kind == .edit {
      guard let edit = readEdit(editFile(item)) else { throw CloudFailure.invalid }
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
      let file = folder.appendingPathComponent(
        uniqueName(readableSessionName(edit.fields.title, created: Date())) {
          fm.fileExists(atPath: folder.appendingPathComponent($0 + ".md").path)
        } + ".md")
      // Úprava nese jen text; popisky zůstanou v pořadí snímků.
      let captions = edit.fields.captions.enumerated().filter { !$0.element.isEmpty }.map {
        "\($0.offset+1). " + $0.element
      }.joined(separator: "\n\n")
      // Odložené štítky se použijí na poslední známé štítky relace.
      let known =
        SessionIndex.shared.all.first { $0.isCloud && $0.id == edit.sessionID.uuidString.lowercased() }?.tags ?? []
      try Data(
        renderSessionTemplate(
          defaultMarkdownTemplate, title: edit.fields.title, screenshots: captions, text: edit.fields.comment,
          tags: edit.allTags?.applied(to: known) ?? []
        ).utf8
      ).write(to: file, options: .withoutOverwriting)
      try discardParked(item, permanently: true)
      return file
    }
    guard let job = readJob(item.url, strict: false) else { throw CloudFailure.invalid }
    let work = fm.temporaryDirectory.appendingPathComponent(
      "ScreenshotNote-Parked-" + UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: work) }
    var draft = Draft(images: [], comment: job.manifest.comment, title: job.manifest.title, imageNotes: [:])
    let skip = onlyAdded ? (job.manifest.base_images ?? 0) : 0
    for (image, caption) in zip(job.manifest.images, job.manifest.captions) where image.index > skip {
      let name = "\(image.index).png"
      try fm.copyItem(at: item.url.appendingPathComponent(name), to: work.appendingPathComponent(name))
      draft.images.append(name)
      if !caption.isEmpty { draft.imageNotes?[name] = caption }
      // Video z úlohy (MP4 a snímky) se vrátí vedle posteru, jinak by se ztratilo.
      let items = (job.attachments ?? []).filter { $0.index == image.index }
      if let video = items.first(where: { $0.kind == "video" }), let duration = video.durationMs,
        let width = video.width, let height = video.height,
        fm.fileExists(atPath: item.url.appendingPathComponent(video.filename).path)
      {
        let poster = work.appendingPathComponent(name)
        let sides = videoSidecars(poster)
        try fm.copyItem(at: item.url.appendingPathComponent(video.filename), to: sides[0])
        try fm.createDirectory(at: sides[1], withIntermediateDirectories: true)
        var frames: [VideoInfo.Frame] = []
        for frame in items where frame.kind.hasPrefix("frame-") {
          guard let ms = frame.timestampMs, fm.fileExists(atPath: item.url.appendingPathComponent(frame.filename).path)
          else { continue }
          let file = String(frame.kind.dropFirst(6)) + ".png"
          try fm.copyItem(
            at: item.url.appendingPathComponent(frame.filename), to: sides[1].appendingPathComponent(file))
          frames.append(.init(file: file, ms: ms))
        }
        try JSONEncoder().encode(
          VideoInfo(
            durationMs: duration, width: width, height: height, frames: frames.sorted { $0.ms < $1.ms },
            startedAtMs: video.startedAtMs)
        ).write(to: sides[1].appendingPathComponent("video.json"))
      }
    }
    try finish(draft, root: work, dest: folder)
    try discardParked(item, permanently: true)
    return folder
  }
  /// Zahodí položku (do Koše v macOS); obsah po uložení lokálně se maže rovnou.
  func discardParked(_ item: ParkedItem, permanently: Bool = false) throws {
    if permanently { try fm.removeItem(at: item.url) } else { try recycle(item.url) }
    let lower = item.sessionID.uuidString.lowercased()
    clearFailure("job:" + lower)
    clearFailure("edit:" + lower)
    clearRemovalFailures(lower)
    didChange?()
  }
}

private struct CloudShareLink: Decodable {
  let url: String
  var audience: String? = nil
  var revocable: Bool? = nil
}
/// Publikum sdíleného odkazu relace.
enum ShareAudience: String { case `public`, team }
/// Aktivní odkaz relace pro dialog Sdílet odkaz.
struct ShareState: Equatable {
  var audience: ShareAudience
  var url: URL
  var revocable: Bool
}
extension CloudLibrary {
  private var shareAccount: String? { connection.flatMap { c in c.ownerID.map { c.endpoint + "|" + $0.uuidString } } }
  var shareRetryAt: Date { shareRetry.flatMap { $0.account == shareAccount ? $0.until : nil } ?? .distantPast }
  /// ID relace pro Kopírovat odkaz: cloudová složka tohoto účtu, server relaci má a index ji nevede v koši.
  func shareableSessionID(
    _ draft: Draft, index: SessionIndex, serverImages: (PreviousSessionTarget, Topic) -> (UUID, [String])?,
    folders: [Topic]? = nil
  ) -> UUID? {
    guard let previous = draft.previous, let topic = draft.topic, let folder = topic.cloudFolderID, let c = connection,
      let owner = c.ownerID,
      topic.cloudOrigin == c.endpoint,
      topic.cloudOwnerID == owner
        || (folders ?? CloudFolders.shared.topics).contains(where: {
          $0.cloudFolderID == folder && $0.cloudOwnerID == topic.cloudOwnerID && $0.cloudOrigin == c.endpoint
        }),
      let id = previous.session.flatMap({ UUID(uuidString: $0) }) ?? cloudSessionID(previous.original)
    else { return nil }
    let lower = id.uuidString.lowercased()
    let folderKey = folder.uuidString.lowercased()
    guard
      !index.all.contains(where: {
        $0.id == lower && $0.folder == folderKey
          && ($0.trashed == true || $0.askDelete == true || $0.missingSince != nil)
      })
    else { return nil }
    if let (server, _) = serverImages(previous, topic), server == id { return id }
    return isCommitted(id, folder: folder) ? id : nil
  }
  /// Veřejná URL sdílené relace; server vrací pro aktivní odkaz pořád stejnou.
  @MainActor func shareLink(_ id: UUID) async throws -> URL {
    try await createShare(id, audience: .public, replace: false)
  }
  /// Aktivní odkaz relace (nejvýš jeden: veřejný, nebo týmový) s informací, zda ho smím zrušit.
  @MainActor func shareState(_ id: UUID) async throws -> ShareState? {
    let (endpoint, data) = try await shareCall(id, method: "GET")
    guard let links = try? JSONDecoder().decode(Envelope<[CloudShareLink]>.self, from: data).data else {
      throw CloudFailure.invalid
    }
    guard let link = links.first(where: { $0.audience == ShareAudience.public.rawValue }) ?? links.first,
      let audience = ShareAudience(rawValue: link.audience ?? "public"),
      let url = Self.shareURL(link.url, endpoint: endpoint)
    else { return nil }
    return ShareState(audience: audience, url: url, revocable: link.revocable ?? true)
  }
  /// Vytvoří odkaz; `replace` v jedné transakci zruší odkaz druhého publika.
  @MainActor func createShare(_ id: UUID, audience: ShareAudience, replace: Bool) async throws -> URL {
    let body = try JSONSerialization.data(
      withJSONObject: ["audience": audience.rawValue, "replace": replace] as [String: Any])
    let (endpoint, data) = try await shareCall(id, method: "POST", body: body)
    guard let link = try? JSONDecoder().decode(Envelope<CloudShareLink>.self, from: data).data,
      let url = Self.shareURL(link.url, endpoint: endpoint)
    else { throw CloudFailure.invalid }
    return url
  }
  /// Zruší všechny aktivní odkazy relace, které smím zrušit.
  @MainActor func revokeShares(_ id: UUID) async throws { _ = try await shareCall(id, method: "DELETE") }
  @MainActor private func shareCall(_ id: UUID, method: String, body: Data? = nil) async throws -> (CloudEndpoint, Data)
  {
    try requireAccount()
    guard let c = connection, let account = shareAccount, let endpoint = CloudEndpoint(c.endpoint),
      endpoint == self.endpoint
    else { throw CloudFailure.invalid }
    func limited(_ wait: TimeInterval) -> CloudFailure {
      CloudFailure(
        LF("Příliš mnoho požadavků na sdílení. Zkus to znovu za %ld s.", max(1, Int(ceil(wait)))), status: 429,
        retryAfter: wait, code: .rateLimited)
    }
    let wait = shareRetryAt.timeIntervalSince(now())
    guard wait <= 0 else { throw limited(wait) }
    let path = "/api/v1/sessions/" + id.uuidString.lowercased() + "/share"
    do {
      return (
        endpoint,
        try await CloudTransport.shared.request(
          endpoint, path, method: method, token: c.token, body: body, limit: 65536)
      )
    } catch let failure as CloudFailure {
      // Vlastní hlášky sdílení; obecné hlášky přenosu mluví o nahrávání.
      let message: String
      switch (failure.status, failure.code) {
      case (401, _): throw failure
      case (402, .planRequired?):
        message = L(
          "Veřejné odkazy potřebují aktivní placený tarif, ve zkušebním období nejsou. Tarif vybereš na webu v nastavení."
        )
      case (403, .roleForbidden?): message = L("V týmové složce můžeš sdílet jen vlastní relace.")
      case (403, _):
        message = L("Tuto relaci nemůžeš sdílet. Zkontroluj na webu, že má tento Mac oprávnění zapisovat do knihovny.")
      case (404, _): message = L("Relace v cloudu není dostupná nebo je sdílení vypnuté.")
      case (409, .sessionTrashed?): message = L("Relace je v koši. Obnov ji na webu a odkaz zkopíruj znovu.")
      case (409, .linkExists?): message = L("Relace už má týmový odkaz. Zkopíruj ho nebo ho změň na webu.")
      case (409, .shareLinkLimit?):
        message = L("Je dosažen limit sdílených odkazů. Odvolej nepotřebný odkaz na webu a zkus to znovu.")
      // Web před katalogem kódů hlásí limit odkazů jako 413 resource_limit (stejný kód má i příliš velké tělo,
      // z Macu prakticky nedosažitelné); 413 bez tohoto kódu je příliš velký požadavek.
      // Odstranit, až produkční web posílá 409 share_link_limit (fáze 3 webu).
      case (413, .resourceLimit?):
        message = L("Je dosažen limit sdílených odkazů. Odvolej nepotřebný odkaz na webu a zkus to znovu.")
      case (413, _): message = failure.message
      case (429, _):
        let delay = failure.retryAfter > 0 ? failure.retryAfter : 30
        shareRetry = (account, now().addingTimeInterval(delay))
        throw failure.withMessage(limited(delay).message, retryAfter: delay)
      case (0, _), (500..., _): message = L("Sdílení je teď dočasně nedostupné. Zkus to znovu za chvíli.")
      default: message = LF("Odkaz se nepodařilo vytvořit (HTTP %ld).", failure.status)
      }
      throw failure.withMessage(message)
    } catch { throw CloudFailure(L("Odkaz se nepodařilo získat. Zkontroluj připojení k internetu a zkus to znovu.")) }
  }
  /// Přijme jen `/s/sn_share_v1_<43 znaků>` na stejném originu jako API (schéma, host bez velikosti písmen, efektivní port).
  static func shareURL(_ raw: String, endpoint: CloudEndpoint) -> URL? {
    func origin(_ url: URL) -> String? {
      guard let p = URLComponents(url: url, resolvingAgainstBaseURL: false), let scheme = p.scheme?.lowercased(),
        let host = p.host?.lowercased(), !host.isEmpty
      else { return nil }
      return scheme + "://" + host + ":" + String(p.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : -1))
    }
    guard let url = URL(string: raw), let p = URLComponents(url: url, resolvingAgainstBaseURL: false), p.user == nil,
      p.password == nil, p.query == nil, p.fragment == nil,
      let mine = origin(url), mine == origin(endpoint.url),
      p.percentEncodedPath.range(of: "^/s/sn_share_v1_[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil
    else { return nil }
    return url
  }
}
/// Zapíše odkaz do schránky jako prostý text.
func copyShareLink(_ url: URL, to pasteboard: NSPasteboard = .general) {
  pasteboard.clearContents()
  pasteboard.setString(url.absoluteString, forType: .string)
}
