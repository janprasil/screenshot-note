import Foundation
import CryptoKit

private struct FolderSettingsBody: Encodable {
  let name: String
  let description: String
  let combined: Bool
  let combined_file: String
  let markdown_template: String?
  let combined_template: String?
  let revision: String?
  var owner_id: UUID? = nil
  // Jen když server šablony položek zná; nil = beze změny.
  var items: (comment: String?, image: String?)? = nil
  enum CodingKeys: String, CodingKey {
    case name, description, combined, combined_file, markdown_template, combined_template, revision, owner_id,
      comment_template, image_template
  }
  // Prázdné šablony a revize se posílají jako null.
  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(name, forKey: .name)
    try c.encode(description, forKey: .description)
    try c.encode(combined, forKey: .combined)
    try c.encode(combined_file, forKey: .combined_file)
    try c.encode(markdown_template, forKey: .markdown_template)
    try c.encode(combined_template, forKey: .combined_template)
    try c.encode(revision, forKey: .revision)
    if let owner_id { try c.encode(owner_id.uuidString.lowercased(), forKey: .owner_id) }
    if let items {
      try c.encode(items.comment, forKey: .comment_template)
      try c.encode(items.image, forKey: .image_template)
    }
  }
}
extension CloudFolders {
  @MainActor func create(_ name: String, team: CloudLibraryRef? = nil) async throws -> Topic {
    guard let c = currentConnection(), let account = c.ownerID,
      team.map({ $0.isTeam && LibraryRole.manages($0.role) }) != false, let endpoint = CloudEndpoint(c.endpoint),
      !name.isEmpty, name.unicodeScalars.count <= 100,
      !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudFailure.invalid }
    activate(c)
    let owner = team?.id ?? account
    let directory = file.deletingLastPathComponent().appendingPathComponent("Cloud Folder Operations")
    try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let key = SHA256.hash(
      data: Data((c.endpoint + (team == nil ? "" : account.uuidString + ":") + owner.uuidString + "\0" + name).utf8)
    ).map { String(format: "%02x", $0) }.joined()
    let intent = directory.appendingPathComponent(key)
    let id: UUID
    if fm.fileExists(atPath: intent.path) {
      guard let saved = UUID(uuidString: try String(contentsOf: intent, encoding: .utf8)) else {
        throw CloudFailure.invalid
      }
      id = saved
    } else {
      id = UUID()
      try Data(id.uuidString.utf8).write(to: intent, options: .atomic)
    }
    // Vytvoření je PUT s revizí null.
    let body = try JSONEncoder().encode(
      FolderSettingsBody(
        name: name, description: "", combined: false, combined_file: defaultCombinedFile,
        markdown_template: TemplateDefaults.shared.session, combined_template: TemplateDefaults.shared.file,
        revision: nil, owner_id: team?.id))
    let data: Data
    do {
      data = try await send(endpoint, "/api/v1/folders/" + id.uuidString.lowercased(), "PUT", c.token, body)
    } catch let failure as CloudFailure { throw Self.friendly(failure) }
    let result = try APIEnvelope<RemoteFolder>.decode(data)
    guard currentConnection()?.token == c.token, result.id == id, result.name == name else {
      throw CloudFailure.invalid
    }
    var updated = records
    if !updated.contains(where: { $0.id == id && $0.owner == owner && $0.account == account && $0.origin == c.endpoint }
    ) {
      var created = result.record(owner: account, origin: c.endpoint, library: team?.id)
      guard created.owner == owner else { throw CloudFailure.invalid }
      created.ownerKind = (team == nil ? LibraryKind.personal : LibraryKind.team).rawValue
      created.ownerName = team?.name
      created.role = team?.role
      updated.append(created)
    }
    try persist(updated)
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    return updated.first { $0.id == id && $0.owner == owner && $0.account == account && $0.origin == c.endpoint }!.topic
  }
  /// Uloží nastavení cloudové složky na server; při konfliktu načte novou verzi.
  @MainActor func update(_ topic: Topic) async throws -> Topic {
    guard let c = currentConnection(), let owner = c.ownerID, let endpoint = CloudEndpoint(c.endpoint),
      let id = topic.cloudFolderID, topic.cloudOrigin == c.endpoint
    else { throw CloudFailure.invalid }
    activate(c)
    guard let record = records.first(where: { matches($0, topic) && $0.unavailable != true }) else {
      throw CloudFailure.invalid
    }
    guard record.topic.canManageCloudFolder else { throw Self.forbidden }
    var settings = FolderSettingsBody(
      name: topic.name, description: topic.detail, combined: topic.combined, combined_file: topic.combinedFile,
      markdown_template: topic.markdownTemplate, combined_template: topic.combinedTemplate, revision: record.revision)
    if record.itemTemplates == true { settings.items = (topic.commentTemplate, topic.imageTemplate) }
    let body = try JSONEncoder().encode(settings)
    let data: Data
    do {
      data = try await send(endpoint, "/api/v1/folders/" + id.uuidString.lowercased(), "PUT", c.token, body)
    } catch let failure as CloudFailure
      where failure.status == 409 && (failure.code == .folderConflict || failure.code == nil)
    {
      await refresh(c)
      throw CloudFailure(L("Změněno na jiném Macu. Načetl jsem novou verzi."), status: 409, code: .folderConflict)
    } catch let failure as CloudFailure { throw Self.friendly(failure) }
    let result = try APIEnvelope<RemoteFolder>.decode(data)
    guard currentConnection()?.token == c.token, result.id == id,
      let index = records.firstIndex(where: { matches($0, topic) })
    else { throw CloudFailure.invalid }
    var updated = records
    var next = result.record(owner: owner, origin: c.endpoint, library: record.owner)
    // Vlastník složky se úpravou nemění.
    guard next.owner == record.owner else { throw CloudFailure.invalid }
    next.folder = updated[index].folder
    next.migratedLocalIDs = updated[index].migratedLocalIDs
    next.confirmLocalDeletes = updated[index].confirmLocalDeletes
    next.missingRoot = updated[index].missingRoot
    next.detached = updated[index].detached
    next.stopped = updated[index].stopped
    next.ownerKind = record.ownerKind
    next.ownerName = next.ownerName ?? record.ownerName
    next.role = next.role ?? record.role
    // Uložení nastavení AI název nevrací; drží se poslední známý stav.
    next.aiTitle = next.aiTitle ?? updated[index].aiTitle
    next.defaultTitle = next.defaultTitle ?? updated[index].defaultTitle
    // Strom podsložek mění jen jejich vlastní RPC.
    next.subfolders = next.subfolders ?? updated[index].subfolders
    next.subfoldersRevision = next.subfoldersRevision ?? updated[index].subfoldersRevision
    if let name = next.combinedFile, !validCombinedFile(name) { next.combinedFile = nil }
    updated[index] = next
    try persist(updated)
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    return next.topic
  }
  static func friendly(_ failure: CloudFailure) -> CloudFailure {
    switch failure.code {
    case .folderNameTaken?:
      return failure.withMessage(L("Cloudová složka s tímto názvem už existuje. Zvol jiný název."))
    case .folderLimit?: return failure.withMessage(L("Byl dosažen limit počtu cloudových složek."))
    case .notFound?: return failure.withMessage(L("Cloudová složka už na serveru neexistuje."))
    case .folderTrashed?:
      return failure.withMessage(L("Cloudová složka je v Koši na webu. Obnov ji na webu, pak ji půjde upravit."))
    case .roleForbidden?: return failure.withMessage(forbidden.message)
    default: return failure
    }
  }
  /// Nastavení AI názvu složky a měsíční limit její knihovny (osobní účet nebo tým).
  struct AITitleSetting: Decodable, Equatable {
    let enabled: Bool
    let can_change: Bool
    let plan: Bool
    let used: Int
    let limit: Int
    // Starší server tato pole neposílá; library_limit může být 0, limit pak server hlásí jako 1.
    var library_limit: Int? = nil
    var remaining: Int? = nil
    var scope: String? = nil
    var resets_at: String? = nil
    // Globální vypnutí AI na serveru; nil u staršího serveru.
    var available: Bool? = nil
    /// Skutečný měsíční limit knihovny.
    var libraryLimit: Int { library_limit ?? limit }
    /// Zbývající AI názvy v tomto měsíci.
    var left: Int { max(0, min(remaining ?? limit - used, libraryLimit)) }
    /// Tarif knihovny AI názvy obsahuje.
    var includedInPlan: Bool { libraryLimit > 0 }
    /// Limit sdílí všichni členové týmu.
    var shared: Bool { scope == "team" }
    private static let dateParser = ISO8601DateFormatter()
    /// Začátek příštího měsíce UTC, kdy se limit obnoví.
    var resetDate: Date? { resets_at.flatMap { Self.dateParser.date(from: $0) } }
  }
  /// Verze textu z confirmAITitle; server zapne složku jen s tou, kterou zná.
  static let aiTitleNotice = "google-cloud-eu-3"
  private struct AITitleChange: Encodable {
    let enabled: Bool
    let notice: String?
  }
  /// Čte (enable nil) nebo mění AI název cloudové složky; měnit smí vlastník nebo správce.
  @MainActor func aiTitle(_ topic: Topic, enable: Bool? = nil) async throws -> AITitleSetting {
    guard let c = currentConnection(), let endpoint = CloudEndpoint(c.endpoint), let id = topic.cloudFolderID,
      topic.cloudOrigin == c.endpoint
    else { throw CloudFailure.invalid }
    activate(c)
    guard let record = records.first(where: { matches($0, topic) && $0.unavailable != true }) else {
      throw CloudFailure.invalid
    }
    let path = "/api/v1/folders/" + id.uuidString.lowercased() + "/ai-title"
    let data: Data
    do {
      if let enable {
        guard record.topic.canManageCloudFolder else { throw Self.forbidden }
        data = try await send(
          endpoint, path, "PUT", c.token,
          try JSONEncoder().encode(AITitleChange(enabled: enable, notice: enable ? Self.aiTitleNotice : nil)))
      } else {
        data = try await request(endpoint, path, c.token, 4096)
      }
    } catch let failure as CloudFailure where failure.status == 404 && failure.code != .notFound {
      throw CloudFailure(L("Server zatím AI názvy relací nepodporuje."), status: 404, code: failure.code)
    } catch let failure as CloudFailure {
      switch failure.code {
      case .planRequired?:
        throw failure.withMessage(L("AI názvy relací potřebují aktivní cloudový tarif nebo zkušební období."))
      case .aiDisabled?: throw failure.withMessage(L("AI názvy relací zatím nejsou dostupné."))
      case .aiNoticeOutdated?:
        throw failure.withMessage(
          L("Text o předání dat se změnil. Aktualizuj aplikaci, nebo AI názvy zapni v nastavení složky na webu."))
      case .aiTitleUnavailable?: throw failure.withMessage(L("AI názvy relací teď nejsou dostupné. Zkus to později."))
      default: throw Self.friendly(failure)
      }
    }
    let setting = try APIEnvelope<AITitleSetting>.decode(data)
    guard currentConnection()?.token == c.token, setting.limit >= 0, setting.used >= 0,
      (setting.library_limit ?? 0) >= 0, (setting.remaining ?? 0) >= 0,
      let index = records.firstIndex(where: { matches($0, topic) })
    else { throw CloudFailure.invalid }
    if records[index].aiTitle != setting.enabled {
      var updated = records
      updated[index].aiTitle = setting.enabled
      try persist(updated)
      NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    }
    return setting
  }
  private struct DefaultTitleSetting: Decodable { let default_title: String? }
  /// Mění výchozí název relací cloudové složky (nil = dědí); smí vlastník nebo správce.
  @MainActor func setDefaultTitle(_ topic: Topic, _ value: String?) async throws {
    guard let c = currentConnection(), let endpoint = CloudEndpoint(c.endpoint), let id = topic.cloudFolderID,
      topic.cloudOrigin == c.endpoint, value.map(validDefaultTitle) ?? true
    else { throw CloudFailure.invalid }
    activate(c)
    guard let record = records.first(where: { matches($0, topic) && $0.unavailable != true }) else {
      throw CloudFailure.invalid
    }
    guard record.topic.canManageCloudFolder else { throw Self.forbidden }
    let data: Data
    do {
      data = try await send(
        endpoint, "/api/v1/folders/" + id.uuidString.lowercased() + "/default-title", "PUT", c.token,
        try JSONEncoder().encode(["default_title": value]))
    } catch let failure as CloudFailure where failure.status == 404 && failure.code != .notFound {
      throw CloudFailure(L("Server zatím výchozí název nepodporuje."), status: 404, code: failure.code)
    } catch let failure as CloudFailure { throw Self.friendly(failure) }
    let saved = try APIEnvelope<DefaultTitleSetting>.decode(data).default_title
    guard currentConnection()?.token == c.token, let index = records.firstIndex(where: { matches($0, topic) }) else {
      throw CloudFailure.invalid
    }
    if records[index].defaultTitle != saved {
      var updated = records
      updated[index].defaultTitle = saved
      try persist(updated)
      NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    }
  }
  /// Globální výchozí název účtu: neodeslaná místní změna jde na server, jinak platí serverová hodnota.
  // Neodeslaná změna globálního názvu patří účtu, pro který vznikla (endpoint|owner).
  static let pendingDefaultTitleKey = "defaultSessionTitlePendingAccount"
  static func accountKey(_ c: CloudConnection) -> String { c.endpoint + "|" + (c.ownerID?.uuidString ?? "") }
  /// Změna bez připojení zůstane jen místní; při příštím připojení platí hodnota serveru.
  @MainActor func markDefaultTitlePending() {
    // Každý účet má vlastní čekající hodnotu; bez připojení zůstane změna jen místní.
    guard let c = currentConnection() else { return }
    var all = Self.pendingDefaultTitles
    all[Self.accountKey(c)] = DefaultTitle.global ?? ""
    UserDefaults.standard.set(all, forKey: Self.pendingDefaultTitleKey)
  }
  static var pendingDefaultTitles: [String: String] {
    UserDefaults.standard.dictionary(forKey: pendingDefaultTitleKey) as? [String: String] ?? [:]
  }
  static func pendingDefaultTitle(_ account: String) -> String?? {
    pendingDefaultTitles[account].map { $0.isEmpty ? nil : $0 }
  }
  @MainActor func syncDefaultTitle(_ c: CloudConnection) async {
    guard let endpoint = CloudEndpoint(c.endpoint) else { return }
    let account = Self.accountKey(c)
    let marker = Self.pendingDefaultTitle(account)
    let path = "/api/v1/account/default-title"
    let pending = marker != nil
    let local = DefaultTitle.global
    let upload = marker ?? local
    // Bez místní změny se serverová hodnota čte nejvýš jednou za 5 minut.
    if !pending, let last = defaultTitleChecked, last.account == account, Date().timeIntervalSince(last.at) < 300 {
      return
    }
    defaultTitleChecked = (account, Date())
    guard
      let data = try? await
        (pending
        ? send(endpoint, path, "PUT", c.token, try JSONEncoder().encode(["default_title": upload]))
        : request(endpoint, path, c.token, 4096)),
      let remote = try? APIEnvelope<DefaultTitleSetting>.decode(data),
      currentConnection()?.token == c.token
    else { return }
    // Změna během požadavku má přednost; pošle se při další synchronizaci.
    guard DefaultTitle.global == local, Self.pendingDefaultTitle(account) == marker else {
      defaultTitleChecked = nil
      return
    }
    // Změna jiného účtu zůstane čekat na svůj účet.
    if pending {
      var all = Self.pendingDefaultTitles
      all.removeValue(forKey: account)
      UserDefaults.standard.set(all, forKey: Self.pendingDefaultTitleKey)
    }
    let value = remote.default_title.flatMap { validDefaultTitle($0) ? $0 : nil }
    if value != DefaultTitle.global { DefaultTitle.global = value }
  }
  static var forbidden: CloudFailure {
    CloudFailure(
      L("Týmovou složku může přejmenovat, nastavit nebo smazat jen vlastník nebo správce týmu."), status: 403,
      code: .roleForbidden)
  }
}
