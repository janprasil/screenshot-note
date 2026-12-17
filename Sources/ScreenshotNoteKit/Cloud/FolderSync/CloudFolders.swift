import AppKit
import CryptoKit

private struct FolderEnvelope<T: Decodable>: Decodable { let data: T }
private struct RemoteFolder: Decodable {
  let id: UUID
  let name: String
  let revision: String
  let description: String?
  let combined: Bool?
  let combined_file: String?
  let markdown_template: String?
  let combined_template: String?
  // Týmy: starší server pole neposílá a složka je osobní.
  var owner_id: UUID? = nil
  var owner_kind: String? = nil
  var owner_name: String? = nil
  var role: String? = nil
  // Šablony položek; items říká, že je server zná (starší server neposílá klíče a cizí odmítne).
  var comment_template: String? = nil
  var image_template: String? = nil
  var items = false
  // AI název; starší server pole neposílá.
  var ai_title: Bool? = nil
  // Výchozí název relace; null = dědí z účtu.
  var default_title: String? = nil
  // Strom podsložek; starší server ho neposílá.
  var subfolders: [CloudSubfolder]? = nil
  var subfolders_revision: String? = nil
  enum CodingKeys: String, CodingKey {
    case id, name, revision, description, combined, combined_file, markdown_template, combined_template, owner_id,
      owner_kind, owner_name, role, comment_template, image_template, ai_title, default_title, subfolders,
      subfolders_revision
  }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    revision = try c.decode(String.self, forKey: .revision)
    description = try c.decodeIfPresent(String.self, forKey: .description)
    combined = try c.decodeIfPresent(Bool.self, forKey: .combined)
    combined_file = try c.decodeIfPresent(String.self, forKey: .combined_file)
    markdown_template = try c.decodeIfPresent(String.self, forKey: .markdown_template)
    combined_template = try c.decodeIfPresent(String.self, forKey: .combined_template)
    owner_id = try c.decodeIfPresent(UUID.self, forKey: .owner_id)
    owner_kind = try c.decodeIfPresent(String.self, forKey: .owner_kind)
    owner_name = try c.decodeIfPresent(String.self, forKey: .owner_name)
    role = try c.decodeIfPresent(String.self, forKey: .role)
    comment_template = try c.decodeIfPresent(String.self, forKey: .comment_template)
    image_template = try c.decodeIfPresent(String.self, forKey: .image_template)
    items = c.contains(.comment_template) && c.contains(.image_template)
    ai_title = try c.decodeIfPresent(Bool.self, forKey: .ai_title)
    default_title = (try? c.decodeIfPresent(String.self, forKey: .default_title)).flatMap {
      validDefaultTitle($0) ? $0 : nil
    }
    // Vadný strom nezablokuje katalog; neplatné položky se zahodí.
    if let list = try? c.decodeIfPresent([RemoteSubfolder].self, forKey: .subfolders) {
      subfolders = validSubfolderTree(list.map(\.value))
    }
    subfolders_revision = (try? c.decodeIfPresent(FlexibleString.self, forKey: .subfolders_revision))?.value
  }
  func record(owner account: UUID, origin: String, library: UUID? = nil) -> CloudFolderRecord {
    var value = CloudFolderRecord(
      id: id, name: name, owner: owner_id ?? library ?? account, origin: origin, revision: revision,
      description: description, combined: combined, combinedFile: combined_file, markdownTemplate: markdown_template,
      combinedTemplate: combined_template)
    value.accountID = account
    value.ownerKind = owner_kind
    value.ownerName = owner_name
    value.role = role
    if items {
      value.commentTemplate = comment_template
      value.imageTemplate = image_template
      value.itemTemplates = true
    }
    value.aiTitle = ai_title
    value.defaultTitle = default_title
    value.subfolders = subfolders
    value.subfoldersRevision = subfolders_revision
    return value
  }
}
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
private struct RemoteNoteList: Decodable {
  struct Note: Decodable {
    let id: UUID
    let deleting: Bool?
    let updated_at: String?
    let created_at: String?
    let trashed_at: String?
    var revision: FlexibleString? = nil
    var author: CloudAuthor? = nil
    // Umístění v podsložce; starší server ho neposílá.
    var subfolder_id: UUID? = nil
    var location_revision: FlexibleString? = nil
    var subfolder: String? { subfolder_id?.uuidString.lowercased() }
  }
  struct Pagination: Decodable { let has_more: Bool }
  let data: [Note]
  let pagination: Pagination
}
private struct RemoteNoteStamp: Decodable {
  let updated_at: String?
  let created_at: String?
  let trashed_at: String?
  let revision: FlexibleString?
}
// Účtenka stažení; starší verze byla jen text „otisk\nadresář“.
private struct DownloadReceipt: Codable {
  var fingerprint: String
  var name: String
  var updated: String? = nil
  var shas: [String]? = nil
  var files: [String: String]? = nil
  var note: RemoteNote? = nil
}

final class CloudFolders {
  static let shared = CloudFolders()
  private let file: URL
  private let currentConnection: () -> CloudConnection?
  private let localTopics: () -> [Topic]
  private let request: (CloudEndpoint, String, String, Int) async throws -> Data
  private let send: (CloudEndpoint, String, String, String, Data) async throws -> Data
  private let now: () -> Date
  private let storedLocal: () -> [Topic]
  private let saveLocal: ([Topic]) throws -> Void
  private let recycle: (URL) throws -> Void
  private let pending: (UUID) -> Bool
  private(set) var records: [CloudFolderRecord] = []
  private var account: (UUID, String)?
  private var readable = true
  var isReadable: Bool { readable }
  private(set) var syncing = false
  // Adresáře podsložek podle kořene z posledního průchodu.
  private var resolvedSubfolders: [String: [UUID: URL]] = [:]
  // Přesun z Finderu čeká na server; stahování relaci v tomto průchodu nevrací.
  private var localMoves = Set<String>()
  var lastError: String?
  // Upozornění ze synchronizace koše, každé jen jednou za relaci.
  private var messages: [String] = []
  /// Upozornění: jednorázové zprávy a živý stav zadržených mazání (zmizí po vyřešení).
  var notices: [String] {
    messages + missingRoots.map { LF("Místní adresář složky %@ chybí.", $0.displayName) }
      + unmountedRoots.map { LF("Disk se složkou %@ není připojený.", $0.displayName) }
      + heldFolders.map {
        LP(
          $0.1, "Ve složce %@ zmizela %ld relace. Čeká na potvrzení přesunu do Koše (Zmizelé relace…).",
          "Ve složce %@ zmizely %ld relace. Čeká na potvrzení přesunu do Koše (Zmizelé relace…).",
          "Ve složce %@ zmizelo %ld relací. Čeká na potvrzení přesunu do Koše (Zmizelé relace…).", $0.0.displayName,
          $0.1)
      }
  }
  /// Totožnost zadržené dávky; nová dávka se ptá znovu.
  func heldBatch(_ topic: Topic) -> String {
    SessionIndex.shared.all.filter { $0.held == true && Self.inFolder($0, topic) }.map(\.id).sorted().joined(
      separator: ",")
  }
  /// Záznam indexu patří do složky (a do jejího adresáře; stejnou týmovou složku můžou mít dva účty).
  static func inFolder(_ record: SessionRecord, _ topic: Topic) -> Bool {
    record.folder == topic.cloudFolderID?.uuidString.lowercased()
      && (topic.folder.isEmpty || record.base == nil || record.base == SessionIndex.key(topic.destination))
  }
  /// Záznam patří aktivnímu účtu.
  private func mine(_ record: CloudFolderRecord) -> Bool {
    account.map { record.account == $0.0 && record.origin == $0.1 } ?? false
  }
  private func matches(_ record: CloudFolderRecord, _ topic: Topic) -> Bool {
    mine(record) && record.id == topic.cloudFolderID && record.owner == topic.cloudOwnerID
      && record.origin == topic.cloudOrigin
  }
  /// Osobní a týmové složky aktivního účtu; osobní první, jinak pořadí katalogu.
  var topics: [Topic] {
    let list = records.filter { mine($0) && $0.remoteDeleted != true && $0.unavailable != true && $0.stopped != true }
    return (list.filter { !$0.isTeam } + list.filter(\.isTeam)).map(\.topic)
  }
  /// Složky smazané na webu, které mají místní adresář.
  var deletedRemotely: [CloudFolderRecord] {
    records.filter { mine($0) && $0.remoteDeleted == true && $0.unavailable != true }
  }
  /// Složka aktivního účtu skrytá po ztrátě přístupu k týmu.
  func isUnavailable(_ topic: Topic) -> Bool { records.contains { matches($0, topic) && $0.unavailable == true } }
  /// Název a typ složky podle ID pro hlášky fronty.
  func folderInfo(_ id: UUID) -> (name: String, team: Bool, owner: UUID)? {
    records.first { mine($0) && $0.id == id }.map { ($0.topic.displayName, $0.isTeam, $0.owner) }
  }
  var allTopics: [Topic] { records.map(\.topic) }
  var migratedLocalIDs: Set<String> { Set(records.flatMap { $0.migratedLocalIDs ?? [] }) }
  init(
    file: URL = draftRoot.deletingLastPathComponent().appendingPathComponent("Cloud Folders.json"),
    connection: @escaping () -> CloudConnection? = { CloudLibrary.shared.connection },
    localTopics: @escaping () -> [Topic] = { Topics.local },
    request: @escaping (CloudEndpoint, String, String, Int) async throws -> Data = { endpoint, path, token, limit in
      try await CloudTransport.shared.request(endpoint, path, token: token, limit: limit)
    },
    send: @escaping (CloudEndpoint, String, String, String, Data) async throws -> Data = {
      endpoint, path, method, token, body in
      try await CloudTransport.shared.request(endpoint, path, method: method, token: token, body: body)
    }, now: @escaping () -> Date = Date.init,
    pending: @escaping (UUID) -> Bool = { CloudLibrary.shared.hasPending($0) },
    storedLocal: @escaping () -> [Topic] = { Topics.storedLocal },
    saveLocal: @escaping ([Topic]) throws -> Void = { try Topics.storeLocal($0) },
    recycle: @escaping (URL) throws -> Void = { try fm.trashItem(at: $0, resultingItemURL: nil) }
  ) {
    self.file = file
    currentConnection = connection
    self.localTopics = localTopics
    self.request = request
    self.send = send
    self.now = now
    self.pending = pending
    self.storedLocal = storedLocal
    self.saveLocal = saveLocal
    self.recycle = recycle
    if fm.fileExists(atPath: file.path) {
      do {
        let data = try Data(contentsOf: file)
        guard data.count <= 2_000_000 else { throw CloudFailure.invalid }
        records = try JSONDecoder().decode([CloudFolderRecord].self, from: data)
      } catch {
        readable = false
        lastError = L("Uložené cloudové složky nelze načíst. Místní data zůstávají zachovaná.")
      }
    }
  }
  func activate(_ connection: CloudConnection?) {
    account = connection.flatMap { c in c.ownerID.map { ($0, c.endpoint) } }
  }
  private func persist(_ updated: [CloudFolderRecord]) throws {
    guard readable else { throw CloudFailure.invalid }
    let hidden = Set(updated.flatMap { $0.migratedLocalIDs ?? [] })
    try Topics.validateDestinations(localTopics().filter { !hidden.contains($0.id) } + updated.map(\.topic))
    let data = try JSONEncoder().encode(updated)
    guard data.count <= 2_000_000 else { throw CloudFailure.invalid }
    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: file, options: .atomic)
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    records = updated
  }
  /// Ostatní složky pro kontrolu adresáře; lokální přesunuté do cloudu se nepočítají.
  private var otherTopics: [Topic] { localTopics().filter { !migratedLocalIDs.contains($0.id) } + allTopics }
  /// `namedAfter`: appka adresář pojmenovala podle složky (přejmenování na webu ho pak přejmenuje); jinak ho vybral uživatel.
  func setFolder(_ topic: Topic, path: String, namedAfter: String? = nil) throws {
    guard let i = records.firstIndex(where: { matches($0, topic) && $0.unavailable != true }) else {
      throw CloudFailure.invalid
    }
    // Nový adresář nesmí ležet v jiné složce ani ji obsahovat.
    if !path.isEmpty {
      try Topics.validateDestination(
        records[i].topic, folder: URL(fileURLWithPath: path, isDirectory: true), among: otherTopics)
    }
    var updated = records
    updated[i].folder = path
    updated[i].missingRoot = nil
    updated[i].detached = path.isEmpty ? updated[i].detached : nil
    updated[i].namedAfter = path.isEmpty ? nil : namedAfter
    try persist(updated)
  }
  /// Katalog aktivního účtu. `libraries` z /me; nil (starší server) znamená jen osobní library.
  func accept(_ folders: [CloudFolderRecord], libraries: [CloudLibraryRef]? = nil) throws {
    guard let account else { throw CloudFailure.invalid }
    let teams = Dictionary(
      (libraries ?? []).filter { $0.isTeam && $0.id != account.0 }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    guard folders.count <= 400, Set(folders.map { [$0.owner, $0.id] }).count == folders.count,
      folders.allSatisfy({
        $0.account == account.0 && $0.origin == account.1 && ($0.owner == account.0 || teams[$0.owner] != nil)
          && !$0.name.isEmpty && $0.name.unicodeScalars.count <= 100 && !$0.name.contains("\0")
          && ($0.ownerName?.unicodeScalars.count ?? 0) <= 100 && ($0.markdownTemplate?.utf8.count ?? 0) <= 100000
          && ($0.combinedTemplate?.utf8.count ?? 0) <= 100000 && ($0.description?.utf8.count ?? 0) <= 10000
      })
    else { throw CloudFailure.invalid }
    var updated = records.filter { !mine($0) }
    var lost: [CloudFolderRecord] = []
    var gone: [CloudFolderRecord] = []
    var renamed: [(CloudFolderRecord, String)] = []
    for var folder in folders {
      let previous = records.first(where: { mine($0) && $0.id == folder.id && $0.owner == folder.owner })
      // Adresář pojmenovaný podle starého názvu (i odložené přejmenování z dřívější synchronizace).
      if let previous, !previous.folder.isEmpty, let named = Self.namedAfter(previous), named != folder.name {
        renamed.append((previous, folder.name))
      }
      folder.folder = previous?.folder ?? ""
      folder.migratedLocalIDs = previous?.migratedLocalIDs
      folder.confirmLocalDeletes = previous?.confirmLocalDeletes
      folder.namedAfter = previous.flatMap(Self.namedAfter)
      folder.missingRoot = previous?.missingRoot
      folder.detached = previous?.detached
      folder.stopped = previous?.stopped
      folder.accountID = account.0
      folder.unavailable = nil
      // Týmová složka: chybějící název a role se doplní z /me.
      if let team = teams[folder.owner] {
        folder.ownerKind = LibraryKind.team.rawValue
        folder.ownerName = folder.ownerName ?? team.name
        folder.role = folder.role ?? team.role
      } else {
        folder.ownerKind = LibraryKind.personal.rawValue
        folder.ownerName = nil
        folder.role = nil
      }
      if let name = folder.combinedFile, !validCombinedFile(name) { folder.combinedFile = nil }
      updated.append(folder)
    }
    for var previous in records
    where mine(previous) && !folders.contains(where: { $0.id == previous.id && $0.owner == previous.owner }) {
      // Tým zmizel z /me: záznam zůstává skrytý i s mapováním, nic se nemaže ani nepřesouvá.
      if previous.owner != account.0 && teams[previous.owner] == nil {
        if previous.unavailable != true { lost.append(previous) }
        previous.accountID = account.0
        previous.unavailable = true
        updated.append(previous)
        continue
      }
      // Na webu smazaná složka s místním adresářem čeká na rozhodnutí, nic se nemaže.
      if !previous.folder.isEmpty {
        previous.remoteDeleted = true
        previous.unavailable = nil
        updated.append(previous)
      } else if previous.stopped == true {
        gone.append(previous)
      }
    }
    try persist(updated)
    for (previous, name) in renamed { followRename(previous, to: name) }
    // Na webu smazaná složka, kterou tento Mac přestal synchronizovat: lokální kopie už není její kopií.
    if !gone.isEmpty {
      var local = storedLocal()
      var changed = false
      for i in local.indices
      where gone.contains(where: {
        $0.id == local[i].formerCloudFolderID && $0.owner == local[i].formerCloudOwnerID
          && $0.origin == local[i].formerCloudOrigin
      }) {
        local[i].formerCloudFolderID = nil
        local[i].formerCloudOwnerID = nil
        local[i].formerCloudOrigin = nil
        local[i].formerCloudOwnerName = nil
        local[i].detachedCopy = nil
        changed = true
      }
      if changed { try saveLocal(local) }
    }
    // Rozpracované detekce mazání se zahodí, aby se po návratu do týmu nic neodvodilo ze staré doby.
    if !lost.isEmpty {
      let index = SessionIndex.shared
      index.batch {
        for var record in index.all
        where lost.contains(where: { Self.inFolder(record, $0.topic) })
          && (record.missingSince != nil || record.held != nil || record.askDelete != nil) && record.keptLocal != true
        {
          record.missingSince = nil
          record.held = nil
          record.askDelete = nil
          record.confirmed = nil
          index.put(record)
        }
      }
    }
  }
  private func localCopy(_ record: CloudFolderRecord) -> Topic {
    // Týmovou složku mohou mít dva účty; její lokální kopie má v ID i účet.
    var topic = Topic(
      id: "former-cloud:" + (record.isTeam ? record.account.uuidString.lowercased() + ":" : "")
        + record.id.uuidString.lowercased(), name: record.name, detail: record.description ?? "", folder: record.folder,
      combined: record.combined ?? false,
      combinedFile: record.combinedFile.flatMap { $0.isEmpty ? nil : $0 } ?? defaultCombinedFile,
      markdownTemplate: record.markdownTemplate, combinedTemplate: record.combinedTemplate)
    topic.formerCloudFolderID = record.id
    topic.formerCloudOwnerID = record.owner
    topic.formerCloudOrigin = record.origin
    topic.commentTemplate = record.commentTemplate
    topic.imageTemplate = record.imageTemplate
    topic.defaultTitle = record.defaultTitle
    return topic
  }
  // Lokální složky dříve přesunuté do cloudu se stejným adresářem nahradí nová lokální kopie.
  private func superseded(_ record: CloudFolderRecord, _ list: [Topic]) -> Set<String> {
    let ids = Set(record.migratedLocalIDs ?? [])
    let target = try? Topics.checkedDestination(record.folder)
    return Set(
      list.filter { topic in
        ids.contains(topic.id)
          && (target.map { t in
            (try? Topics.checkedDestination(topic.folder)).map { Topics.sameDestination($0, t) } ?? false
          } ?? false)
      }.map(\.id))
  }
  private func without(_ chosen: [CloudFolderRecord]) -> [CloudFolderRecord] {
    records.filter { record in
      !chosen.contains {
        $0.id == record.id && $0.owner == record.owner && $0.origin == record.origin && $0.account == record.account
      }
    }
  }
  /// Po odhlášení se cloudové složky účtu stanou lokálními; adresáře, soubory i index zůstávají.
  /// Skryté týmové složky zůstávají záznamem, aby po návratu do týmu navázaly.
  @discardableResult func convertToLocal(owner: UUID, origin: String, only: Set<UUID>? = nil) throws -> [String: String]
  {
    guard readable else { throw CloudFailure.invalid }
    // Při odhlášení zůstávají týmové složky skrytým záznamem s mapováním; po přihlášení navážou bez reconnectu.
    let chosen = records.filter { record in
      record.account == owner && record.origin == origin && record.unavailable != true && record.stopped != true
        && (only.map { $0.contains(record.id) } ?? !record.isTeam)
    }
    guard !chosen.isEmpty else { return [:] }
    var local = storedLocal()
    var mapping: [String: String] = [:]
    for record in chosen where !record.folder.isEmpty {
      let topic = localCopy(record)
      let old = superseded(record, local)
      local.removeAll { old.contains($0.id) || $0.id == topic.id }
      local.append(topic)
      mapping[record.topic.id] = topic.id
      for id in old { mapping[id] = topic.id }
    }
    let remaining = without(chosen)
    try Topics.validateDestinations(local + remaining.map(\.topic))
    try saveLocal(local)
    try persist(remaining)
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    return mapping
  }
  /// Na webu smazaná složka zůstane jako lokální.
  @discardableResult func keepDeleted(_ id: UUID) throws -> [String: String] {
    guard let record = deletedRemotely.first(where: { $0.id == id }) else { return [:] }
    return try convertToLocal(owner: record.account, origin: record.origin, only: [id])
  }
  /// Na webu smazaná složka se přesune do Koše v macOS.
  func discardDeleted(_ id: UUID) throws {
    guard let record = deletedRemotely.first(where: { $0.id == id }) else { return }
    try recycleFolder(record.folder)
    let old = superseded(record, storedLocal())
    if !old.isEmpty { try saveLocal(storedLocal().filter { !old.contains($0.id) }) }
    try persist(without([record]))
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  /// Cloudové složky, jejichž místní adresář zmizel; oznámení platí, dokud adresář chybí.
  var missingRoots: [Topic] { missingRecords.filter { !Topics.volumeMissing($0.folder) }.map(\.topic) }
  /// Složky na nepřipojeném disku: jen oznámení, adresář se nevytváří ani nezapomíná.
  var unmountedRoots: [Topic] { missingRecords.filter { Topics.volumeMissing($0.folder) }.map(\.topic) }
  private var missingRecords: [CloudFolderRecord] {
    records.filter {
      mine($0) && $0.missingRoot == true && $0.remoteDeleted != true && $0.unavailable != true && !$0.folder.isEmpty
        && !fm.fileExists(atPath: $0.folder)
    }
  }
  func isMissing(_ topic: Topic) -> Bool { records.contains { matches($0, topic) && $0.missingRoot == true } }
  /// Složka odpojená na tomto Macu se znovu nenabízí k namapování.
  func isDetached(_ topic: Topic) -> Bool { records.contains { matches($0, topic) && $0.detached == true } }
  private func markMissing(_ topic: Topic, _ value: Bool) throws {
    guard let i = records.firstIndex(where: { matches($0, topic) }), (records[i].missingRoot == true) != value else {
      return
    }
    var updated = records
    updated[i].missingRoot = value ? true : nil
    try persist(updated)
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  /// Zapomene místní stav zmizelého adresáře; data na serveru zůstávají.
  private func forget(_ topic: Topic) {
    guard let id = topic.cloudFolderID, !topic.folder.isEmpty, let base = try? Topics.checkedDestination(topic.folder)
    else { return }
    let index = SessionIndex.shared
    index.batch {
      for record in index.cloudRecords(base: base, folder: id) { index.remove(record) }
      index.clearRoot(base)
    }
  }
  /// Stáhnout znovu: prázdný adresář a nové stažení všech relací.
  func redownload(_ topic: Topic) throws {
    guard isMissing(topic), !topic.folder.isEmpty else { throw CloudFailure.invalid }
    // Adresář se mezitím vrátil: jen se zruší stav, další synchronizace ho porovná.
    if !fm.fileExists(atPath: topic.folder) {
      try Topics.ensureVolume(topic.folder)
      forget(topic)
      try fm.createDirectory(at: topic.destination, withIntermediateDirectories: true)
    }
    try markMissing(topic, false)
  }
  /// Jiný adresář pro složku se zmizelým adresářem; starý stav se zapomene.
  func relocate(_ topic: Topic, path: String) throws {
    let old = try? Topics.checkedDestination(topic.folder)
    let new = try Topics.checkedDestination(path)
    try setFolder(topic, path: path)
    // Přesunutý adresář (stejná identita nebo známé relace uvnitř) si index ponechá; jinak nové stažení.
    if let old, !Topics.sameDestination(old, new) { if !rebase(topic, from: old, to: new) { forget(topic) } }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  /// Název, podle kterého appka pojmenovala adresář složky. Mapování z doby před `namedAfter`:
  /// adresář přímo ve výchozí nadřazené složce cloudu s názvem podle složky.
  static func namedAfter(_ record: CloudFolderRecord) -> String? {
    if let named = record.namedAfter { return named }
    guard let root = FolderDialogs.cloudRoot, !record.folder.isEmpty else { return nil }
    let dir = URL(fileURLWithPath: record.folder, isDirectory: true)
    return SessionIndex.key(dir.deletingLastPathComponent()) == SessionIndex.key(root)
      && dir.lastPathComponent == FolderDialogs.folderName(record.name) ? record.name : nil
  }
  /// Na webu přejmenovaná složka: adresář, který appka pojmenovala podle složky, se přejmenuje i s obsahem
  /// (soubory, které appka nenahrává, jdou s ním). Adresář vybraný uživatelem zůstává, mění se jen název složky.
  /// Při otevřené relaci, chybějícím disku nebo chybě zůstane adresář beze změny a zkusí se při další synchronizaci.
  func followRename(_ previous: CloudFolderRecord, to name: String) {
    guard previous.stopped != true, previous.remoteDeleted != true, previous.unavailable != true,
      !previous.folder.isEmpty, let named = Self.namedAfter(previous)
    else { return }
    let old = URL(fileURLWithPath: previous.folder, isDirectory: true)
    let fresh = FolderDialogs.folderName(name)
    let was = FolderDialogs.folderName(named)
    func record() -> CloudFolderRecord? {
      records.first(where: { $0.id == previous.id && $0.owner == previous.owner && $0.accountID == previous.accountID })
    }
    // Jen název, který appka dala (případně s příponou " 2" při kolizi); jinak adresář přejmenoval uživatel.
    let current = old.lastPathComponent
    guard current == was || (current.hasPrefix(was + " ") && Int(current.dropFirst(was.count + 1)) != nil) else {
      if let r = record() { try? setFolder(r.topic, path: r.folder) }
      return
    }
    // Stejný název adresáře (jiný jen mimo povolené znaky): jen se zapamatuje nový název.
    if current == fresh {
      if let r = record() { try? setFolder(r.topic, path: r.folder, namedAfter: name) }
      return
    }
    guard !sessionIsOpen(), !Topics.volumeMissing(old.path) else { return }
    var directory: ObjCBool = false
    guard fm.fileExists(atPath: old.path, isDirectory: &directory), directory.boolValue else { return }
    let parent = old.deletingLastPathComponent()
    // Změna jen velikosti písmen: na APFS bez rozlišení velikosti je cíl tentýž adresář, přípona by nedávala smysl.
    let sameName =
      current.precomposedStringWithCanonicalMapping.lowercased()
      == fresh.precomposedStringWithCanonicalMapping.lowercased()
    let target = parent.appendingPathComponent(
      sameName ? fresh : uniqueName(fresh) { fm.fileExists(atPath: parent.appendingPathComponent($0).path) },
      isDirectory: true)
    let from = SessionIndex.key(old)
    guard rename(old.path, target.path) == 0 else {
      NSLog("Cloud folder directory not renamed: %@", String(cString: strerror(errno)))
      return
    }
    let to = SessionIndex.key(target)
    let index = SessionIndex.shared
    if from != to { index.movePaths(from: from, to: to) }
    guard let r = record() else { return }
    do {
      try relocate(r.topic, path: target.path)
      // Stejný adresář (jen jiná velikost písmen) relocate nepřepíše a klíč staré cesty se po přejmenování
      // vyhodnotí jako nový; kořen záznamů se přepíše podle klíčů zachycených před přejmenováním.
      if sameName, from != to, let id = r.topic.cloudFolderID?.uuidString.lowercased() {
        index.batch {
          for record in index.all where record.base == from && record.folder == id {
            var next = record
            next.base = to
            index.remove(record)
            index.put(next)
          }
        }
      }
      if let moved = record() { try? setFolder(moved.topic, path: moved.folder, namedAfter: name) }
    } catch {
      // Nový adresář nejde použít (kolize s jinou složkou): vše zpět.
      if rename(target.path, old.path) == 0, from != to { index.movePaths(from: to, to: from) }
      NSLog("Cloud folder directory rename reverted: %@", error.localizedDescription)
    }
  }
  /// Přepíše záznamy indexu na nový kořen, pokud jde o tentýž přesunutý adresář.
  private func rebase(_ topic: Topic, from old: URL, to new: URL) -> Bool {
    guard let id = topic.cloudFolderID else { return false }
    let index = SessionIndex.shared
    let from = SessionIndex.key(old)
    let to = SessionIndex.key(new)
    let list = index.cloudRecords(base: old, folder: id)
    func moved(_ path: String) -> String { path.hasPrefix(from + "/") ? to + path.dropFirst(from.count) : path }
    let same = index.root(old) != nil && index.root(old) == itemIdentity(new)
    guard same || list.contains(where: { fm.fileExists(atPath: moved($0.file)) }) else { return false }
    index.batch {
      for record in list {
        var next = record
        next.base = to
        next.file = moved(record.file)
        next.away = record.away.map(moved)
        next.trashNote = record.trashNote.map(moved)
        next.missingSince = nil
        next.held = nil
        next.askDelete = nil
        next.confirmed = nil
        index.remove(record)
        index.put(next)
      }
      index.clearRoot(old)
    }
    return true
  }
  /// Odpojit na tomto Macu: složka zůstává v cloudu, místní kopie se nestahuje.
  /// Index zůstává, aby nové namapování na stejný adresář nevytvořilo duplikáty.
  func detach(_ topic: Topic) throws {
    guard let i = records.firstIndex(where: { matches($0, topic) && $0.unavailable != true }) else {
      throw CloudFailure.invalid
    }
    var updated = records
    updated[i].folder = ""
    updated[i].missingRoot = nil
    updated[i].detached = true
    try persist(updated)
    if let id = topic.cloudFolderID, let base = try? Topics.checkedDestination(topic.folder) {
      let index = SessionIndex.shared
      index.batch {
        for var record in index.cloudRecords(base: base, folder: id)
        where record.keptLocal != true && (record.missingSince != nil || record.held != nil || record.askDelete != nil)
        {
          record.missingSince = nil
          record.held = nil
          record.askDelete = nil
          record.confirmed = nil
          index.put(record)
        }
      }
    }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  /// ID relací složky z indexu (pro frontu).
  func sessionIDs(_ topic: Topic) -> Set<UUID> {
    Set(SessionIndex.shared.all.filter { Self.inFolder($0, topic) }.compactMap { UUID(uuidString: $0.id) })
  }
  /// Záznam složky, jejíž synchronizaci tento Mac ukončil, podle lokální kopie.
  private func stoppedRecord(_ local: Topic) -> Int? {
    records.firstIndex {
      mine($0) && $0.stopped == true && $0.id == local.formerCloudFolderID && $0.owner == local.formerCloudOwnerID
        && $0.origin == local.formerCloudOrigin
    }
  }
  /// Lokální kopie složky, jejíž synchronizaci tento Mac ukončil; cloudová složka pořád existuje.
  func isStopped(_ local: Topic) -> Bool { local.cloudFolderID == nil && stoppedRecord(local) != nil }
  /// Přestat synchronizovat na tomto Macu: místní soubory převezme lokální složka, cloud zůstává beze změny.
  /// Index relací zůstává, aby opětovné zapnutí spárovalo relace podle ID. Vrací lokální složku (nil bez adresáře).
  @discardableResult func stopSync(_ topic: Topic) throws -> Topic? {
    guard readable,
      let i = records.firstIndex(where: { matches($0, topic) && $0.unavailable != true && $0.stopped != true }),
      !records[i].folder.isEmpty
    else { throw CloudFailure.invalid }
    let record = records[i]
    var updated = records
    updated[i].folder = ""
    updated[i].stopped = true
    updated[i].missingRoot = nil
    updated[i].detached = nil
    updated[i].migratedLocalIDs = nil
    var local = storedLocal()
    var copy: Topic? = nil
    var moved: [String: String] = [:]
    if !record.folder.isEmpty {
      var value = localCopy(record)
      // Týmová složka zůstane jako odpojená kopie s názvem týmu.
      if record.isTeam {
        value.detachedCopy = true
        value.formerCloudOwnerName = record.ownerName
      }
      let old = superseded(record, local)
      local.removeAll { old.contains($0.id) || $0.id == value.id }
      local.append(value)
      copy = value
      for id in [record.topic.id] + old { moved[id] = value.id }
    }
    let hidden = Set(updated.flatMap { $0.migratedLocalIDs ?? [] })
    try Topics.validateDestinations(local.filter { !hidden.contains($0.id) } + updated.map(\.topic))
    try saveLocal(local)
    try persist(updated)
    rememberMoved(moved)
    // Rozpracovaná mazání z disku se zahodí; nic z nich už nemá jít do cloudu.
    if let base = try? Topics.checkedDestination(record.folder), !record.folder.isEmpty {
      let index = SessionIndex.shared
      index.batch {
        for var item in index.cloudRecords(base: base, folder: record.id)
        where item.missingSince != nil || item.held != nil || item.askDelete != nil {
          item.missingSince = nil
          item.held = nil
          item.askDelete = nil
          item.confirmed = nil
          index.put(item)
        }
      }
    }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    return copy
  }
  /// Smaže z cloudu osobní složku, jejíž synchronizaci tento Mac ukončil (30 dní v Koši na webu); místní soubory zůstávají.
  @MainActor func trashStopped(_ local: Topic) async throws {
    guard let i = stoppedRecord(local), let c = currentConnection(), let endpoint = CloudEndpoint(c.endpoint),
      account?.0 == c.ownerID, records[i].origin == c.endpoint
    else { throw CloudFailure.invalid }
    let record = records[i]
    guard !record.isTeam else { throw Self.forbidden }
    do {
      _ = try await send(
        endpoint, "/api/v1/folders/" + record.id.uuidString.lowercased() + "/trash", "POST", c.token, Data("{}".utf8))
    } catch let failure as CloudFailure where failure.status == 404 && failure.code == .notFound {} catch let failure
      as CloudFailure
    { throw Self.friendly(failure) }
    guard currentConnection()?.token == c.token else { throw CloudFailure.invalid }
    try unlink(record)
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  /// Cloudová složka zmizela: lokální kopie přestane být její kopií, aby se příště nahrála celá.
  private func unlink(_ record: CloudFolderRecord) throws {
    var local = storedLocal()
    for i in local.indices
    where local[i].formerCloudFolderID == record.id && local[i].formerCloudOwnerID == record.owner
      && local[i].formerCloudOrigin == record.origin
    {
      local[i].formerCloudFolderID = nil
      local[i].formerCloudOwnerID = nil
      local[i].formerCloudOrigin = nil
      local[i].formerCloudOwnerName = nil
      local[i].detachedCopy = nil
    }
    try saveLocal(local)
    try persist(without([record]))
  }
  /// Vrátí ukončení synchronizace po nepovedeném znovupropojení.
  func restopStopped(_ local: Topic) {
    guard
      let i = records.firstIndex(where: {
        mine($0) && $0.id == local.formerCloudFolderID && $0.owner == local.formerCloudOwnerID
          && $0.origin == local.formerCloudOrigin && $0.folder.isEmpty
      })
    else { return }
    // Selhání se zapíše do logu; složka pak zůstane zapnutá jako po úspěšném znovupropojení.
    var updated = records
    updated[i].stopped = true
    bestEffort("stopped folder restore") { try persist(updated) }
  }
  /// Úloha fronty patří složce, jejíž synchronizaci tento Mac ukončil (podle složky, jinak podle relace v indexu).
  func isStopped(folder: UUID?, session: UUID) -> Bool {
    let ids = Set(records.filter { mine($0) && $0.stopped == true }.map(\.id))
    guard !ids.isEmpty else { return false }
    if let folder { return ids.contains(folder) }
    let lower = session.uuidString.lowercased()
    return SessionIndex.shared.all.contains {
      $0.id == lower && $0.isCloud && ($0.folder.flatMap(UUID.init(uuidString:)).map(ids.contains) ?? false)
    }
  }
  /// Znovu zapnout synchronizaci lokální kopie: cloudová složka se vrátí a spáruje se přes znovupropojení.
  func resumeStopped(_ local: Topic) throws {
    guard let i = stoppedRecord(local) else { throw CloudFailure.invalid }
    var updated = records
    updated[i].stopped = nil
    try persist(updated)
  }
  /// Adresáře jiných složek uvnitř kořene (dřívější vnoření); synchronizace ani mazání do nich nelezou.
  func nestedRoots(_ base: URL) -> Set<String> {
    Set(
      otherTopics.filter(\.savesLocally).compactMap { try? Topics.checkedDestination($0.folder) }.filter {
        Topics.inside($0, base)
      }.map { SessionIndex.key($0) })
  }
  /// Soubory, které zapsala aplikace: Markdown relací, jejich obrázky (v kořeni i v podsložkách) a vygenerované kopie.
  func knownFiles(_ directory: URL) -> Set<String> {
    let key = SessionIndex.key(directory)
    let nested = nestedRoots(directory)
    var known = Set<String>()
    func add(_ url: URL) { if fm.fileExists(atPath: url.path) { known.insert(SessionIndex.key(url)) } }
    // Soubory vnořené složky patří jí, ne této složce.
    func foreign(_ path: String) -> Bool { nested.contains { path.hasPrefix($0 + "/") } }
    for record in SessionIndex.shared.all
    where record.file.hasPrefix(key + "/") && !record.file.hasPrefix(key + "/.trash/") && !foreign(record.file) {
      let markdown = URL(fileURLWithPath: record.file)
      let parent = markdown.deletingLastPathComponent()
      add(markdown)
      // Plochá relace má obrázky ve společném assets/, starší podsložka ve vlastním.
      let flat = record.flat == true || SessionIndex.key(parent) == key
      // Obrázky leží v assets/ vedle Markdownu (kořen i podsložka).
      for image in record.images {
        let directory = parent.appendingPathComponent("assets")
        add(directory.appendingPathComponent(image))
        for file in assetContextFiles(directory, image) { add(file) }
        // Video: MP4 a soubory ve složce snímků patří relaci.
        let video = assetVideoFiles(directory, image)
        add(video[0])
        for file in regularFiles(video[1]) { add(file) }
      }
      if !flat { for name in record.files.keys { add(parent.appendingPathComponent(name)) } }
    }
    for path in SessionIndex.shared.generatedFiles
    where path.hasPrefix(key + "/") && !path.hasPrefix(key + "/.trash/") && !foreign(path) {
      add(URL(fileURLWithPath: path))
    }
    return known
  }
  /// Běžné soubory stromu bez skrytých položek (včetně .trash).
  private func regularFiles(_ url: URL) -> [URL] {
    guard
      let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
    else { return [] }
    return walker.compactMap { $0 as? URL }.filter {
      (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
    }
  }
  /// Co jde do Koše: podsložka jen se soubory aplikace celá, jinak jednotlivé známé soubory.
  func knownItems(_ directory: URL) -> [URL] {
    let known = knownFiles(directory)
    var items: [URL] = []
    for child
      in ((try? fm.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []).sorted(by: {
        $0.lastPathComponent < $1.lastPathComponent
      })
    {
      guard (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
        if known.contains(SessionIndex.key(child)) { items.append(child) }
        continue
      }
      let inside = regularFiles(child)
      if child.lastPathComponent != "assets", !inside.isEmpty,
        inside.allSatisfy({ known.contains(SessionIndex.key($0)) })
      {
        items.append(child)
      } else {
        items += inside.filter { known.contains(SessionIndex.key($0)) }
      }
    }
    return items
  }
  /// Adresář (rekurzivně, i assets/ a podsložky) obsahuje soubory, které aplikace nezná.
  func hasUnknownFiles(_ path: String) -> Bool {
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    let known = knownFiles(directory)
    return regularFiles(directory).contains { !known.contains(SessionIndex.key($0)) }
  }
  /// Celý adresář jde do Koše jen bez cizích souborů; jinak se přesunou jen soubory aplikace.
  private func recycleFolder(_ path: String) throws {
    guard !path.isEmpty, fm.fileExists(atPath: path) else { return }
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    // S vnořenou složkou uvnitř nikdy celý adresář.
    if !hasUnknownFiles(path), nestedRoots(directory).isEmpty {
      try recycle(directory)
      return
    }
    for item in knownItems(directory) { try recycle(item) }
    let assets = directory.appendingPathComponent("assets")
    if let left = try? fm.contentsOfDirectory(atPath: assets.path), left.allSatisfy({ $0.hasPrefix(".") }) {
      try recycle(assets)
    }
  }
  /// Lokální složky, které dřív patřily do cloudu tohoto účtu a ta složka na webu pořád je.
  var repairCandidates: [Topic] {
    guard let account else { return [] }
    let hidden = migratedLocalIDs
    let active = topics
    return storedLocal().filter { local in
      local.formerCloudOrigin == account.1
        && (local.formerCloudOwnerID == account.0
          || (local.detachedCopy == true
            && local.id.hasPrefix("former-cloud:" + account.0.uuidString.lowercased() + ":")))
        && !hidden.contains(local.id)
        && active.contains {
          $0.cloudFolderID != nil && $0.cloudFolderID == local.formerCloudFolderID
            && $0.cloudOwnerID == local.formerCloudOwnerID
        }
    }
  }
  /// Znovupropojení: místní relace se nahrají existující cestou přesunu, cloudové se stáhnou.
  @MainActor func repair(_ source: Topic, library: CloudLibrary = .shared, transfers: FolderTransfers = .shared)
    async throws -> Bool
  {
    guard
      let target = topics.first(where: { $0.cloudFolderID != nil && $0.cloudFolderID == source.formerCloudFolderID })
    else { throw CloudFailure.invalid }
    // Po propojení se každá relace porovná s cloudem znovu, aby rozdílné verze dostaly _cloud.md.
    let former = source.formerCloudFolderID!.uuidString.lowercased()
    let index = SessionIndex.shared
    index.batch {
      for var record in index.all where record.isCloud && record.folder == former && record.digest != nil {
        record.digest = nil
        record.updated = nil
        index.put(record)
      }
    }
    return try await transfers.move(source, to: target, library: library, folders: self)
  }
  /// Smaže cloudovou složku (30 dní v Koši na webu) a místní adresář přesune do Koše v macOS.
  @MainActor func trashFolder(_ topic: Topic) async throws {
    guard let c = currentConnection(), let endpoint = CloudEndpoint(c.endpoint), let id = topic.cloudFolderID,
      topic.cloudOrigin == c.endpoint, account?.0 == c.ownerID,
      let record = records.first(where: { matches($0, topic) && $0.unavailable != true })
    else { throw CloudFailure.invalid }
    guard record.topic.canManageCloudFolder else { throw Self.forbidden }
    do {
      _ = try await send(
        endpoint, "/api/v1/folders/" + id.uuidString.lowercased() + "/trash", "POST", c.token, Data("{}".utf8))
    } catch let failure as CloudFailure where failure.status == 404 && failure.code != .notFound {
      throw CloudFailure(L("Server zatím mazání cloudových složek nepodporuje. Nic se nesmazalo."), status: 404)
    } catch let failure as CloudFailure where failure.status == 404 {} catch let failure as CloudFailure {
      throw Self.friendly(failure)
    }
    guard currentConnection()?.token == c.token else { throw CloudFailure.invalid }
    let old = superseded(record, storedLocal())
    if !old.isEmpty { try saveLocal(storedLocal().filter { !old.contains($0.id) }) }
    try persist(without([record]))
    try recycleFolder(record.folder)
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  /// Lokální složka zmizí z aplikace a její adresář jde do Koše v macOS.
  func deleteLocalFolder(_ topic: Topic) throws {
    guard topic.cloudFolderID == nil else { throw CloudFailure.invalid }
    try recycleFolder(topic.folder)
    try saveLocal(storedLocal().filter { $0.id != topic.id })
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  /// Potvrzeně nahraná místní relace se zapíše jako materializace cloudové relace na svém místě.
  func adoptUpload(_ session: PreviousSession, id: UUID, source: Topic, target: Topic, changed: Bool) {
    guard let base = try? Topics.checkedDestination(source.folder) else { return }
    let file = URL(fileURLWithPath: session.target.path)
    let directory = file.deletingLastPathComponent()
    let lower = id.uuidString.lowercased()
    let index = SessionIndex.shared
    let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
    let heading = title.isEmpty ? DefaultTitle.resolve(source) : title
    let template = compatibleSessionTemplate(source.markdownTemplate ?? defaultMarkdownTemplate)
    let path = "/api/v1/sessions/" + lower
    let assets = directory.appendingPathComponent("assets")
    var note = RemoteNote(
      id: id, title: heading, comment: session.comment, template: template,
      captions: session.images.map { session.imageNotes[$0] ?? "" },
      images: session.images.indices.map { .init(index: $0 + 1, path: path + "/images/\($0+1)") })
    // Otisk odpovídá souboru vykreslenému šablonami zdrojové složky.
    note.comment_template = source.commentTemplate
    note.image_template = source.imageTemplate
    let local = index.records(file: file).first { $0.id == session.target.session && !$0.isCloud }
    var record = SessionRecord(
      id: lower, file: SessionIndex.key(file), start: session.target.start, length: session.target.length,
      hash: sessionFingerprint(Data(session.target.original.utf8)), heading: firstLine(session.target.original),
      title: heading, comment: session.comment, template: template, images: session.images, notes: session.imageNotes,
      combined: source.combined, footer: local?.footer ?? "", files: [:], seen: 0, base: SessionIndex.key(base),
      folder: target.cloudFolderID?.uuidString.lowercased(), owner: target.cloudOwnerID?.uuidString.lowercased(),
      origin: target.cloudOrigin)
    // Změna během přesunu: bez otisku serveru se cloudová verze zapíše vedle jako _cloud.
    record.digest = changed ? nil : sessionFingerprint((try? JSONEncoder.sorted.encode(note)) ?? Data())
    record.shas = session.images.map {
      (try? cloudImage(assets.appendingPathComponent($0))).map(sessionFingerprint) ?? ""
    }
    record.render = cloudRenderVersion
    record.imageTemplate = source.imageTemplate
    var hashes: [String: String] = [:]
    for image in session.images { hashes["assets/" + image] = fileHash(assets.appendingPathComponent(image)) }
    if source.combined {
      record.note = note
      record.stem = uniqueStem(
        readableSessionName(heading, created: Date(), fallback: DefaultTitle.resolve(source)), base: base)
      record.files = hashes
    } else {
      hashes[file.lastPathComponent] = fileHash(file)
      record.files = hashes
    }
    index.batch {
      if let local { index.remove(local) }
      index.put(record)
    }
    if source.combined {
      tagCombinedFile(file)
    } else if SessionIndex.key(directory) == SessionIndex.key(base) {
      writeSessionTag(file, lower)
    } else {
      writeSessionTag(directory, lower)
      writeSessionTag(file, lower)
    }
  }
  /// Upravit nebo doplnit relaci týmové složky smí autor nebo vlastník/správce; neznámý autor = cizí.
  func mayChange(_ id: UUID, topic: Topic) -> Bool {
    guard !topic.canManageCloudFolder else { return true }
    guard let account, !topic.folder.isEmpty, let base = try? Topics.checkedDestination(topic.folder),
      let record = SessionIndex.shared.cloud(id, base: base)
    else { return false }
    return record.authorID == account.0.uuidString.lowercased()
  }
  /// Ručně změněné štítky v .md jdou do fronty jako rozdíl; soubor pak platí za netknutý.
  func captureTagEdits(_ topic: Topic, base: URL, library: CloudLibrary = .shared) {
    guard let folder = topic.cloudFolderID else { return }
    let index = SessionIndex.shared
    let records = index.cloudRecords(base: base, folder: folder).filter {
      $0.trashed != true && $0.missingSince == nil && $0.held != true && $0.askDelete != true && !$0.file.isEmpty
    }
    for (path, group) in Dictionary(grouping: records, by: \.file) {
      let file = URL(fileURLWithPath: path)
      let combined = group.contains { $0.stem != nil }
      guard let baseline = combined ? index.generated(file) : group.first?.files[file.lastPathComponent],
        group.count == 1 || combined,
        let data = try? boundedData(file, max: markdownReadLimit), sessionFingerprint(data) != baseline,
        let text = String(data: data, encoding: .utf8)
      else { continue }
      let ordered = group.sorted { $0.start < $1.start }
      guard
        let result = revertTagLines(
          text,
          blocks: ordered.map {
            TagBlock(
              start: combined ? $0.start : 0, length: $0.length, template: $0.template, tags: $0.tags ?? [],
              hash: $0.hash)
          }),
        sessionFingerprint(Data(result.restored.utf8)) == baseline
      else { continue }
      let changed = ordered.indices.filter { Set(result.tags[$0]) != Set(ordered[$0].tags ?? []) }
      guard !changed.isEmpty else { continue }
      // Oprávnění po relacích: cizí relace v týmu zůstane jen v souboru, stejně jako u textu.
      let foreign = Set(
        changed.filter { UUID(uuidString: ordered[$0].id).map { !mayChange($0, topic: topic) } ?? true })
      if !foreign.isEmpty, foreignTagNotices.insert(path).inserted {
        notify(L("Úprava cizí relace v týmové složce zůstala jen v místním souboru."))
      }
      if !combined && !foreign.isEmpty { continue }
      var queued = Set<Int>()
      for i in changed where !foreign.contains(i) {
        let old = Set(ordered[i].tags ?? [])
        let new = Set(result.tags[i])
        guard let id = UUID(uuidString: ordered[i].id), let (fields, _) = editBase(id, topic: topic),
          bestEffort(
            "tag edit enqueue",
            {
              try library.enqueueTags(
                .init(add: new.subtracting(old).sorted(), remove: old.subtracting(new).sorted()), sessionID: id,
                folder: folder, base: fields)
            })
        else { continue }
        queued.insert(i)
      }
      guard !queued.isEmpty else { continue }
      // Řádek štítků zařazených relací se srovná do zapsané podoby, aby další úprava šla znovu poznat.
      let output = NSMutableString(string: text)
      var ranges = combined ? result.ranges : [NSRange(location: 0, length: (text as NSString).length)]
      for i in queued.sorted().reversed() {
        let piece = output.substring(with: ranges[i])
        guard
          let normal = revertTagLines(
            piece,
            blocks: [
              TagBlock(
                start: 0, length: (piece as NSString).length, template: ordered[i].template, tags: result.tags[i],
                hash: nil)
            ])?.restored
        else { continue }
        output.replaceCharacters(in: ranges[i], with: normal)
        let delta = (normal as NSString).length - ranges[i].length
        ranges[i].length += delta
        for j in ranges.indices where j > i { ranges[j].location += delta }
      }
      let normalized = output as String
      let hash = sessionFingerprint(Data(normalized.utf8))
      if normalized != text,
        !bestEffort("tag line write", { try Data(normalized.utf8).write(to: file, options: .atomic) })
      {
        continue
      }
      // Nezařazená změna (cizí relace, chyba fronty) drží soubor jako ručně upravený.
      let local = queued.count < changed.count
      index.batch {
        for (i, record) in ordered.enumerated() {
          var next = record
          if queued.contains(i) { next.tags = result.tags[i].isEmpty ? nil : result.tags[i] }
          if combined {
            next.start = ranges[i].location
            next.length = ranges[i].length
            next.hash = sessionFingerprint(Data((normalized as NSString).substring(with: ranges[i]).utf8))
          } else {
            next.files[file.lastPathComponent] = hash
            next.start = 0
            next.length = (normalized as NSString).length
            next.hash = hash
          }
          index.put(next)
        }
        // Nezařazená změna drží soubor jako ručně upravený (otisk se neposune).
        if combined && !local { index.setGenerated(file, hash) }
      }
    }
  }
  /// Server štítky odmítl (změna je v Odložených): řádek v souboru se vrátí do stavu bez ní, aby zachytávání dál fungovalo.
  func tagsRejected(_ id: UUID, _ change: CloudLibrary.TagChange) {
    let index = SessionIndex.shared
    let inverse = CloudLibrary.TagChange(add: change.remove, remove: change.add)
    for target in index.all where target.isCloud && target.id == id.uuidString.lowercased() && !target.file.isEmpty {
      let file = URL(fileURLWithPath: target.file)
      let combined = target.stem != nil
      let group = index.all.filter { $0.isCloud && $0.file == target.file }.sorted { $0.start < $1.start }
      // Soubor upravený i potom zůstane, jak je; další zachycení ho stejně neověří.
      guard let baseline = combined ? index.generated(file) : target.files[file.lastPathComponent],
        let data = try? boundedData(file, max: markdownReadLimit),
        sessionFingerprint(data) == baseline, let text = String(data: data, encoding: .utf8),
        let i = group.firstIndex(where: { $0.id == target.id })
      else { continue }
      let tags = inverse.applied(to: target.tags ?? [])
      let range =
        combined
        ? NSRange(location: target.start, length: target.length)
        : NSRange(location: 0, length: (text as NSString).length)
      guard NSMaxRange(range) <= (text as NSString).length else { continue }
      let piece = (text as NSString).substring(with: range)
      guard
        let normal = revertTagLines(
          piece,
          blocks: [
            TagBlock(start: 0, length: (piece as NSString).length, template: target.template, tags: tags, hash: nil)
          ])?.restored
      else { continue }
      let output = (text as NSString).replacingCharacters(in: range, with: normal)
      let delta = (normal as NSString).length - range.length
      let hash = sessionFingerprint(Data(output.utf8))
      if output != text,
        !bestEffort("rejected tag line write", { try Data(output.utf8).write(to: file, options: .atomic) })
      {
        continue
      }
      index.batch {
        for (j, record) in group.enumerated() {
          var next = record
          if j == i {
            next.tags = tags.isEmpty ? nil : tags
            next.length += delta
            next.hash = sessionFingerprint(Data(normal.utf8))
          } else if j > i {
            next.start += delta
          }
          if !combined {
            next.files[file.lastPathComponent] = hash
            next.start = 0
            next.length = (output as NSString).length
            next.hash = hash
          }
          index.put(next)
        }
        if combined { index.setGenerated(file, hash) }
      }
    }
  }
  private var foreignTagNotices = Set<String>()
  /// Původní texty a revize stažené cloudové relace pro úpravu PATCHem.
  func editBase(_ id: UUID, topic: Topic) -> (CloudLibrary.CloudEdit.Fields, String?)? {
    guard !topic.folder.isEmpty, let base = try? Topics.checkedDestination(topic.folder),
      let r = SessionIndex.shared.cloud(id, base: base), r.trashed != true, r.askDelete != true
    else { return nil }
    return (.init(title: r.title, comment: r.comment, captions: r.images.map { r.notes[$0] ?? "" }), r.revision)
  }
  /// Při konfliktu úprav zůstane místní text v souboru relace; stahování pak zapíše cloudovou verzi jako _cloud.md.
  @discardableResult func keepLocalEdit(_ id: UUID, _ fields: CloudLibrary.CloudEdit.Fields, base: URL? = nil) -> Bool {
    var written = false
    for r in SessionIndex.shared.all
    where r.isCloud && r.id == id.uuidString.lowercased() && r.stem == nil && r.trashed != true
      && (base.map { r.base == SessionIndex.key($0) } ?? true)
    {
      let file = URL(fileURLWithPath: r.file)
      guard fileHash(file) == r.files[file.lastPathComponent], r.images.count == fields.captions.count else { continue }
      // Beze změny textu soubor zůstane, jak je (i ve starším tvaru), aby přepis nevypadal jako místní úprava.
      if fields.title == r.title && fields.comment == r.comment
        && fields.captions == r.images.map({ r.notes[$0] ?? "" })
      {
        written = true
        continue
      }
      let screenshots = renderImageBlocks(
        zip(r.images, fields.captions.map(escapeServerMarkdown)).map { ImageBlock(name: $0.0, caption: $0.1) },
        template: r.imageTemplate)
      let text = renderSessionTemplate(
        r.template,
        title: titleWithoutLinks(
          fields.title.isEmpty
            ? (r.fallback.flatMap { $0.isEmpty ? nil : $0 } ?? DefaultTitle.global ?? builtInSessionTitle)
            : fields.title), screenshots: screenshots, text: escapeServerMarkdown(fields.comment),
        author: titleWithoutLinks(r.author ?? ""), tags: r.tags ?? [])
      guard bestEffort("kept local edit write", { try Data(text.utf8).write(to: file, options: .atomic) }) else {
        continue
      }
      writeSessionTag(file, r.id)
      written = true
    }
    return written
  }
  func finishTransfer(_ source: Topic, to target: Topic) throws {
    // Cíl je osobní nebo dostupná týmová složka aktivního účtu.
    guard let account, source.cloudFolderID == nil, target.cloudOrigin == account.1,
      let index = records.firstIndex(where: { matches($0, target) && $0.unavailable != true })
    else { throw CloudFailure.invalid }
    var updated = records
    if updated[index].folder.isEmpty {
      // Složka si nese adresář, který už měla; starší vnoření přesun nezablokuje až po nahrání.
      try Topics.validateDestination(
        updated[index].topic, folder: source.destination, among: otherTopics.filter { $0.id != source.id }, nested: true
      )
      updated[index].folder = source.folder
      updated[index].detached = nil
    }
    updated[index].migratedLocalIDs = Array(Set((updated[index].migratedLocalIDs ?? []) + [source.id])).sorted()
    try persist(updated)
    if UserDefaults.standard.string(forKey: "defaultTopic") == source.id {
      UserDefaults.standard.set(updated[index].topic.id, forKey: "defaultTopic")
    }
  }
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
    let result = try JSONDecoder().decode(FolderEnvelope<RemoteFolder>.self, from: data).data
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
    let result = try JSONDecoder().decode(FolderEnvelope<RemoteFolder>.self, from: data).data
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
    let setting = try JSONDecoder().decode(FolderEnvelope<AITitleSetting>.self, from: data).data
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
    let saved = try JSONDecoder().decode(FolderEnvelope<DefaultTitleSetting>.self, from: data).data.default_title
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
  // Poslední čtení globálního názvu pro daný účet a server.
  private var defaultTitleChecked: (account: String, at: Date)?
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
      let remote = try? JSONDecoder().decode(FolderEnvelope<DefaultTitleSetting>.self, from: data).data,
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
  // Požadavek během běžícího průchodu se nezahodí; další průchod (všech nebo vybraných složek) proběhne hned po něm.
  private var againAll = false, againFolders = Set<UUID>()
  // Složky, jejichž poslední průchod selhal; chybu a odstup smaže až jejich úspěch.
  private var failedFolders = Set<UUID>()
  // Odstup jedné složky po chybě serveru (Retry-After, jinak minuta); ostatní složky se stahují dál.
  private var folderRetryAt = [UUID: Date]()
  /// folders: jen tyto cloudové složky (po uložení snímku); nil = všechny.
  @MainActor func refresh(_ connection: CloudConnection?, folders: Set<UUID>? = nil) async {
    if syncing {
      if let folders { againFolders.formUnion(folders) } else { againAll = true }
      return
    }
    var scope = folders
    var next = connection
    while true {
      // Plný průchod pokryje i dříve odložené požadavky.
      if scope == nil {
        againAll = false
        againFolders = []
      }
      await refreshPass(next, folders: scope)
      guard againAll || !againFolders.isEmpty else { return }
      // Po chybě s odstupem počká odložený požadavek na další průchod.
      guard now() >= retryAt else { return }
      scope = againAll ? nil : againFolders
      againAll = false
      againFolders = []
      next = currentConnection()
    }
  }
  @MainActor private func refreshPass(_ connection: CloudConnection?, folders: Set<UUID>?) async {
    activate(connection)
    guard !syncing, readable, let c = connection, let owner = c.ownerID, let endpoint = CloudEndpoint(c.endpoint) else {
      return
    }
    syncing = true
    defer {
      syncing = false
      NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    }
    // Chyba jedné složky v omezeném průchodu neodkládá ostatní složky; globální odstup jen při 401/429 nebo chybě mimo složky.
    var folderOnly = false
    do {
      // Týmy z /me; tým, který zmizel, skryje své složky dřív, než se cokoli stáhne.
      var libraries = try await self.libraries(endpoint: endpoint, token: c.token, owner: owner)
      // Až 200 složek se šablonami a popisy; limit s rezervou.
      let data = try await request(endpoint, "/api/v1/folders", c.token, 33_554_432)
      guard currentConnection()?.token == c.token else { throw CloudFailure.invalid }
      let remote = try JSONDecoder().decode(FolderEnvelope<[RemoteFolder]>.self, from: data).data
      // Zmizelá týmová složka může znamenat odchod z týmu těsně po /me; /me se ověří znovu.
      let teamIDs: Set<UUID> = Set((libraries ?? []).filter(\.isTeam).map(\.id))
      let listed: Set<[UUID]> = Set(remote.map { [$0.id, $0.owner_id ?? owner] })
      if records.contains(where: { record in
        mine(record) && record.isTeam && record.unavailable != true && record.remoteDeleted != true
          && teamIDs.contains(record.owner) && !listed.contains([record.id, record.owner])
      }) {
        libraries = try await self.libraries(endpoint: endpoint, token: c.token, owner: owner)
      }
      let allowed = Set([owner] + (libraries ?? []).filter(\.isTeam).map(\.id))
      // Složka týmu, ke kterému už přístup není (souběh s /me), se v tomto průchodu vynechá.
      try accept(
        remote.map { $0.record(owner: owner, origin: c.endpoint) }.filter { allowed.contains($0.owner) },
        libraries: libraries)
      // Chybu jiné složky smaže jen průchod všech složek; složka čekající na odstup ji zase vrátí.
      let previousError = lastError
      if folders == nil { lastError = nil }
      // Globální výchozí název (nastavení aplikace) jen ve sdílené instanci, před stahováním kvůli jménům souborů.
      if self === CloudFolders.shared { await syncDefaultTitle(c) }
      // Chyba jedné složky nezastaví ostatní; ohlásí se první z nich.
      var failure: Error?
      for topic in topics
      where topic.savesLocally && (folders.map { only in topic.cloudFolderID.map(only.contains) ?? false } ?? true) {
        if let id = topic.cloudFolderID, let wait = folderRetryAt[id], wait > now() {
          lastError = lastError ?? previousError
          continue
        }
        do {
          try Topics.validateDestination(topic, folder: topic.destination, among: otherTopics, nested: true)
          let active = try await notes(topic, state: nil, endpoint: endpoint, token: c.token).filter {
            $0.trashed_at == nil
          }
          // Starší server koš nezná; bez seznamu koše se koš nesynchronizuje.
          let trashed = try? await notes(topic, state: "trashed", endpoint: endpoint, token: c.token).filter {
            $0.trashed_at != nil
          }
          try await reconcile(topic, active: active, trashed: trashed, endpoint: endpoint, token: c.token)
          if let id = topic.cloudFolderID {
            failedFolders.remove(id)
            folderRetryAt[id] = nil
          }
        } catch {
          if let id = topic.cloudFolderID {
            failedFolders.insert(id)
            let cloud = error as? CloudFailure
            if error is URLError || (cloud.map { $0.status >= 500 || $0.retryAfter > 0 } ?? false) {
              folderRetryAt[id] = now().addingTimeInterval(min(3600, max(60, cloud?.retryAfter ?? 0)))
            }
          }
          failure = failure ?? error
          if let cloud = error as? CloudFailure, [401, 429].contains(cloud.status) { break }
        }
      }
      if let failure {
        folderOnly = folders != nil
        throw failure
      }
      // Složka, která ještě čeká na svůj odstup, zůstává mezi selhanými.
      if folders == nil { failedFolders = failedFolders.filter { (folderRetryAt[$0] ?? .distantPast) > now() } }
      // Chybu a odstup ruší úspěch všech složek, které předtím selhaly.
      if failedFolders.isEmpty {
        lastError = nil
        failures = 0
        retryAt = .distantPast
      }
    } catch {
      lastError =
        (error as? CloudFailure)?.message
        ?? L("Cloudové složky se nepodařilo synchronizovat. Místní data zůstávají zachovaná.")
      // Potíže serveru nebo sítě prodlužují odstup (Retry-After má přednost); vadná jedna relace ne.
      let cloud = error as? CloudFailure
      let serviceWide = !folderOnly || (cloud.map { $0.status == 401 || $0.status == 429 } ?? false)
      if serviceWide
        && (error is URLError
          || (cloud.map { $0.status == 401 || $0.status == 429 || $0.status >= 500 || $0.retryAfter > 0 } ?? false))
      {
        failures += 1
        retryAt = now().addingTimeInterval(
          max(cloud?.retryAfter ?? 0, min(3600, 60 * pow(2, Double(min(failures, 7) - 1)))))
      } else if folders == nil {
        failures = 0
        retryAt = .distantPast
      }
      if cloud?.status == 401 { onUnauthorized?(c.token) }
      // Odebrané zařízení vrací 403 device_forbidden; stav ověří párovací endpoint.
      if cloud?.isDeviceForbidden == true { onDeviceForbidden?(c.token) }
    }
  }
  // Čerstvý stav tarifu z /me (pozastavená synchronizace).
  var onAccess: ((CloudAccess?, Date) -> Void)?
  // Poslední stav tarifu a spravovaných týmů z /me pro aktivní účet.
  private var access: (owner: UUID, cloud: CloudAccess?, teams: [CloudLibraryRef])?
  /// Nahrávat do osobního cloudu jde s tarifem nebo trialem; neznámý stav nic neblokuje.
  var personalCloudAllowed: Bool {
    guard let access, access.owner == currentConnection()?.ownerID, let cloud = access.cloud else { return true }
    return cloud.upload_allowed
  }
  /// Tarif osobní knihovny z /me pro aktivní účet; nil = neznámý, starší server nebo vypnutý billing.
  var personalCloudAccess: CloudAccess? {
    guard let access, access.owner == currentConnection()?.ownerID else { return nil }
    return access.cloud
  }
  /// Stav tarifu z /me získaný jinde (fronta nahrávání); týmy zůstávají z poslední odpovědi.
  func noteAccess(owner: UUID, cloud: CloudAccess?, requestedAt: Date) {
    access = (owner, cloud, access?.owner == owner ? access!.teams : [])
    onAccess?(cloud, requestedAt)
  }
  /// Přesun do cloudu má smysl s osobním tarifem nebo spravovaným týmem.
  var canMoveToCloud: Bool {
    personalCloudAllowed || (access.map { $0.owner == currentConnection()?.ownerID && !$0.teams.isEmpty } ?? false)
  }
  /// Týmy z /me, ve kterých smí uživatel zakládat složky (owner/admin).
  @MainActor func manageableTeams() async throws -> [CloudLibraryRef] {
    guard let c = currentConnection(), let account = c.ownerID, let endpoint = CloudEndpoint(c.endpoint) else {
      return []
    }
    return (try await libraries(endpoint: endpoint, token: c.token, owner: account) ?? []).filter {
      $0.isTeam && LibraryRole.manages($0.role)
    }
  }
  /// Library z /me; chybějící pole (starší server) je nil = jen osobní.
  @MainActor private func libraries(endpoint: CloudEndpoint, token: String, owner: UUID) async throws
    -> [CloudLibraryRef]?
  {
    let requestedAt = Date()
    let me = try JSONDecoder().decode(
      FolderEnvelope<CloudOwner>.self, from: await request(endpoint, "/api/v1/me", token, 524288)
    ).data
    guard currentConnection()?.token == token, me.id == owner else { throw CloudFailure.invalid }
    access = (owner, me.cloud, me.libraries?.filter { $0.isTeam && LibraryRole.manages($0.role) } ?? [])
    onAccess?(me.cloud, requestedAt)
    guard let list = me.libraries else { return nil }
    guard list.count <= 100, Set(list.map(\.id)).count == list.count,
      list.allSatisfy({
        LibraryKind(rawValue: $0.kind) != nil && ($0.isTeam || $0.id == owner)
          && ($0.name?.unicodeScalars.count ?? 0) <= 100
      })
    else { throw CloudFailure.invalid }
    return list
  }
  /// Před mazáním podle 404 v týmové složce se ověří, že tým v /me pořád je; jinak se složka skryje.
  @MainActor private func stillMember(_ topic: Topic, endpoint: CloudEndpoint, token: String) async throws -> Bool {
    guard topic.cloudTeam == true, let account, let team = topic.cloudOwnerID else { return true }
    let list = try await libraries(endpoint: endpoint, token: token, owner: account.0)
    if list?.contains(where: { $0.id == team && $0.isTeam }) == true { return true }
    var updated = records
    var lost: [CloudFolderRecord] = []
    for i in updated.indices where mine(updated[i]) && updated[i].owner == team {
      updated[i].unavailable = true
      lost.append(updated[i])
    }
    try persist(updated)
    let index = SessionIndex.shared
    index.batch {
      for var record in index.all
      where lost.contains(where: { Self.inFolder(record, $0.topic) }) && record.keptLocal != true
        && (record.missingSince != nil || record.held != nil || record.askDelete != nil)
      {
        record.missingSince = nil
        record.held = nil
        record.askDelete = nil
        record.confirmed = nil
        index.put(record)
      }
    }
    return false
  }
  /// Periodická synchronizace počká do tohoto času (Retry-After a backoff).
  private(set) var retryAt = Date.distantPast
  private var failures = 0
  var onUnauthorized: ((String) -> Void)?
  var onDeviceForbidden: ((String) -> Void)?
  /// Kdy se naposledy kontroloval detail relace chybějící v seznamech (ID relace → čas).
  /// Nerozhodnuté relace jdou na konec fronty, aby jich 20 neblokovalo kontrolu ostatních.
  private var orphanChecks: [String: Date] = [:]
  @MainActor private func notes(_ topic: Topic, state: String?, endpoint: CloudEndpoint, token: String) async throws
    -> [RemoteNoteList.Note]
  {
    var page = 1
    var notes: [RemoteNoteList.Note] = []
    while page <= 10000 {
      guard currentConnection()?.token == token else { throw CloudFailure.invalid }
      // Týmová složka se zúží i na library týmu.
      let library =
        topic.cloudTeam == true ? topic.cloudOwnerID.map { "&library_id=" + $0.uuidString.lowercased() } ?? "" : ""
      let path =
        "/api/v1/sessions?folder_id=" + topic.cloudFolderID!.uuidString.lowercased() + library
        + (state.map { "&state=" + $0 } ?? "") + "&sort=oldest&page=\(page)"
      let list = try JSONDecoder().decode(
        RemoteNoteList.self, from: await request(endpoint, path, token, CloudTransport.jsonLimit))
      notes += list.data.filter { $0.deleting != true }
      if !list.pagination.has_more { break }
      page += 1
    }
    return notes
  }
  private func notice(_ record: SessionRecord) {
    guard record.noticed != true else { return }
    var next = record
    next.noticed = true
    SessionIndex.shared.put(next)
    say(LF("Relace „%@“ je na webu v koši, ale místní kopie je upravená, proto zůstává na místě.", record.title))
  }
  @MainActor private func reconcile(
    _ topic: Topic, active input: [RemoteNoteList.Note], trashed listed: [RemoteNoteList.Note]?,
    endpoint: CloudEndpoint, token: String
  ) async throws {
    guard isCurrent(topic, token: token), let folderID = topic.cloudFolderID else { throw CloudFailure.invalid }
    let base = try Topics.checkedDestination(topic.folder)
    let index = SessionIndex.shared
    var active = input
    var trashed = listed
    // Nedostupný kořen (smazaný, odpojený disk, práva) se nesynchronizuje, aby nevznikl prázdný adresář; uživatel dostane oznámení.
    let identity = itemIdentity(base)
    let readableRoot = identity != nil && (try? fm.contentsOfDirectory(atPath: base.path)) != nil
    if !readableRoot && !index.cloudRecords(base: base, folder: folderID).isEmpty {
      try markMissing(topic, true)
      return
    }
    // Nepřipojený disk: prázdná složka se nestahuje, jinak by vznikla na systémovém disku.
    if !readableRoot && Topics.volumeMissing(base.path) { return }
    localMoves.removeAll()
    // Nová složka s podsložkami: kořen vznikne hned, aby relace šly rovnou na své místo.
    if !readableRoot, topic.subfolders?.isEmpty == false {
      try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    }
    let orphans = fm.fileExists(atPath: base.path) ? applySubfolders(topic, base: base) : []
    // Adresáře smazaných podsložek se uklidí až po zpracování koše.
    defer { removeOrphans(orphans, base: base) }
    // Relace, která už na webu není aktivní (koš, smazání), na koš z tohoto Macu nečeká.
    // Koš potvrzený seznamem (odpověď na POST se ztratila) převezme kopii, kterou uživatel dal do .trash; druhá kopie nevznikne.
    let activeIDs = Set(active.map { $0.id.uuidString.lowercased() })
    let trashedIDs = Set((trashed ?? []).map { $0.id.uuidString.lowercased() })
    index.batch {
      for var record in index.cloudRecords(base: base, folder: folderID)
      where record.trashPending != nil && !activeIDs.contains(record.id) {
        if trashedIDs.contains(record.id), !topic.combined, let pending = record.trashPending,
          fm.fileExists(atPath: pending)
        {
          index.put(adoptLocalTrash(record, location: URL(fileURLWithPath: pending), topic: topic, base: base))
        }
        // Seznam koše se nenačetl (trashed == nil): čekání zůstane a rozhodne se v dalším průchodu.
        else if trashed != nil {
          record.trashPending = nil
          index.put(record)
        }
      }
    }
    if trashed != nil {
      // Relace vrácená uživatelem z .trash se obnoví i na serveru.
      for record in index.cloudRecords(base: base, folder: folderID) where record.trashed == true {
        guard let id = UUID(uuidString: record.id), let found = userRestored(record, base: base) else { continue }
        do {
          _ = try await send(endpoint, "/api/v1/sessions/" + record.id + "/restore", "POST", token, Data("{}".utf8))
        } catch let failure as CloudFailure where failure.notFoundReason != nil {
          // Záznam zahodí jen známý důvod 404; neznámý důvod i 404 bez obálky API (proxy, nasazení) se zkusí znovu příště.
          switch failure.notFoundReason {
          case .unknown?, nil: continue
          case .retention?:
            index.remove(record)
            say(
              LF(
                "Relaci „%@“ nelze obnovit: cloudová kopie byla smazána po konci předplatného. Místní soubory zůstávají.",
                record.title))
          case .deleted?, .blocked?: index.remove(record)
          }
          continue
        }  // Cizí relaci v týmu obnovit nelze; soubory zůstanou a znovu se to nezkouší.
        catch let failure as CloudFailure where failure.isRoleForbidden {
          index.remove(record)
          say(
            LF(
              "Relaci „%@“ nelze obnovit v cloudu: v týmové složce ji smí obnovit jen autor nebo správce. Místní soubory zůstávají.",
              record.title))
          continue
        } catch { continue }
        guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
        adoptUserRestore(record, found: found, base: base)
        if let item = trashed?.first(where: { $0.id == id }) {
          trashed = trashed?.filter { $0.id != id }
          if !active.contains(where: { $0.id == id }) { active.append(item) }
        }
      }
      // Relace, která není v žádném seznamu a detail vrací 404, byla smazána natrvalo.
      let known = Set((active + (trashed ?? [])).map { $0.id.uuidString.lowercased() })
      var checks = 0
      var member: Bool?
      var retained = 0
      var blocked = 0
      // Oznámení i při předčasném konci smyčky (chyba, ztráta týmu).
      // Víc dávek po 20 kontrolách dává jednu zprávu v okně; systémové oznámení se nahrazuje.
      defer {
        if retained > 0 {
          let text = LF(
            "Cloudová kopie byla smazána po konci předplatného, místní soubory jsou v koši složky %@ (.trash).",
            topic.displayName)
          if !messages.contains(text) { say(text) }
          onRetained?(topic)
        }
        if blocked > 0 {
          let text = LF(
            "Relace ve složce %@ není v cloudu dostupná, místní soubory jsou v koši složky (.trash).", topic.displayName
          )
          if !messages.contains(text) { say(text) }
        }
      }
      // Nejdřív dosud nekontrolované, pak nejdéle nekontrolované; pořadí indexu rozhoduje při shodě.
      // Relace, které z indexu zmizely, se z paměti kontrol zahodí.
      if orphanChecks.count > 1000 {
        let present = Set(index.all.map(\.id))
        orphanChecks = orphanChecks.filter { present.contains($0.key) }
      }
      let unlisted = index.cloudRecords(base: base, folder: folderID).enumerated().filter {
        !known.contains($0.element.id)
      }
      .sorted {
        (orphanChecks[$0.element.id] ?? .distantPast, $0.offset) < (
          orphanChecks[$1.element.id] ?? .distantPast, $1.offset
        )
      }.map(\.element)
      for record in unlisted {
        guard checks < 20 else { break }
        checks += 1
        orphanChecks[record.id] = now()
        do {
          _ = try await request(endpoint, "/api/v1/sessions/" + record.id, token, CloudTransport.jsonLimit)
          continue
        } catch let failure as CloudFailure where failure.status == 404 {
          switch failure.notFoundReason {
          // Smazání po konci předplatného: soubory jdou do .trash a nic se nemaže.
          case .retention?:
            guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
            if retain(record, base: base) { retained += 1 }
          // Blokace obsahu: soubory jen do .trash, nic se nemaže (ani to, co už v koši je).
          case .blocked?:
            guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
            if retain(record, base: base) { blocked += 1 }
          // Jen 404 not_found z API bez důvodu znamená smazání natrvalo.
          case .deleted?:
            if member == nil { member = try await stillMember(topic, endpoint: endpoint, token: token) }
            // Ztráta týmu není smazání: nic se nemaže ani nepřesouvá.
            guard member == true else { return }
            guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
            purge(record, base: base)
          // Neznámý důvod nebo 404 bez obálky API (proxy, nasazení): nic se nemaže ani nepřesouvá, příště se zkusí znovu.
          case .unknown?, nil: continue
          }
        } catch { continue }
      }
    }
    if readableRoot {
      flatten(topic, base: base)
      migrateImageLinks(in: base)
      migrateImageLinks(in: trashURL(base))
    }
    if trashed != nil, readableRoot, let identity {
      // Neznámý kořen je nový, jen když v něm není žádná známá relace; jinak běží běžné hledání přesunů.
      let saved = index.root(base)
      let fresh =
        saved == nil
        && index.cloudRecords(base: base, folder: folderID).filter { $0.trashed != true }.allSatisfy {
          !fm.fileExists(atPath: $0.file)
        }
      if (saved != nil && saved != identity) || fresh || isMissing(topic) {
        // Vyměněný, vrácený nebo nový kořen: tento průchod nic nemaže a chybějící relace se stáhnou znovu.
        index.batch {
          for var record in index.cloudRecords(base: base, folder: folderID)
          where record.keptLocal != true
            && (record.missingSince != nil || record.held != nil || record.askDelete != nil
              || record.trashPending != nil)
          {
            record.missingSince = nil
            record.held = nil
            record.askDelete = nil
            record.confirmed = nil
            record.trashPending = nil
            index.put(record)
          }
          index.setRoot(base, identity)
        }
        try markMissing(topic, false)
      } else {
        index.setRoot(base, identity)
        active = try await propagateLocalDeletions(topic, active: active, base: base, endpoint: endpoint, token: token)
      }
    }
    // Ruční změny štítků se zařadí dřív, než stažení soubor přepíše.
    if readableRoot { captureTagEdits(topic, base: base) }
    var failure: Error?
    if topic.combined {
      try await materializeCombined(
        active, trashed: trashed ?? [], topic: topic, base: base, endpoint: endpoint, token: token)
    } else {
      // Chyba jedné relace nezastaví stažení ostatních.
      // Nové relace od nejstarší, aby časy souborů odpovídaly pořadí snímků; datum se čte jen u nových.
      let baseKey = SessionIndex.key(base)
      let indexed = Set(index.all.filter { $0.isCloud && $0.base == baseKey }.map(\.id))
      let isNew = { (item: RemoteNoteList.Note) in !indexed.contains(item.id.uuidString.lowercased()) }
      let fresh = active.enumerated().filter { isNew($0.element) }
      let ordered =
        active.filter { !isNew($0) }
        + fresh.map { (serverSortTime($0.element.created_at) ?? .infinity, $0.offset, $0.element) }
        .sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
      for item in ordered {
        do { try await download(item, topic: topic, base: base, endpoint: endpoint, token: token) } catch {
          failure = failure ?? error
          guard isCurrent(topic, token: token) else { throw error }
        }
      }
      flatten(topic, base: base)
      for item in trashed ?? [] { trashSeparate(item.id, base: base) }
    }
    // Kořen vytvořený prvním stažením se hned zapamatuje, aby jeho výměnu šlo poznat.
    if index.root(base) == nil, let created = itemIdentity(base) { index.setRoot(base, created) }
    // Místní poznámky v cloudovém adresáři přijdou o staré značky až po přepsání cloudových souborů.
    migrateLegacyMarkers(
      in: base, skip: [topic.combinedFile, (topic.combinedFile as NSString).deletingPathExtension + "_cloud.md"])
    if let failure { throw failure }
  }
  private func say(_ message: String) {
    messages.append(message)
    if messages.count > 5 { messages.removeFirst() }
  }
  /// Adresáře zmapovaného stromu včetně .trash; obrázky a skryté položky se přeskakují.
  private func treeDirectories(_ base: URL) -> [URL] {
    guard let walker = fm.enumerator(at: base, includingPropertiesForKeys: [.isDirectoryKey], options: []) else {
      return []
    }
    var result: [URL] = []
    let nested = nestedRoots(base)
    for case let url as URL in walker {
      let name = url.lastPathComponent
      if name.hasPrefix("."), !(walker.level == 1 && name == ".trash") {
        walker.skipDescendants()
        continue
      }
      // Vnořená složka (starší konfigurace) se neprohledává.
      if !nested.isEmpty, nested.contains(SessionIndex.key(url)) {
        walker.skipDescendants()
        continue
      }
      guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
      if name == "assets" || walker.level >= 5 { walker.skipDescendants() }
      if name != "assets" && name != ".trash" { result.append(url) }
      if result.count > 20000 { break }
    }
    return result
  }
  private func sessionMarkdown(in directory: URL, _ record: SessionRecord) -> URL? {
    let expected = URL(fileURLWithPath: record.file).lastPathComponent
    let hash = record.files[expected]
    let direct = directory.appendingPathComponent(expected)
    if fm.fileExists(atPath: direct.path) { return direct }
    let files =
      ((try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
      .filter { $0.pathExtension.lowercased() == "md" }
    return files.first { readSessionTag($0) == record.id } ?? files.first { hash != nil && fileHash($0) == hash }
      ?? (files.count == 1 ? files[0] : nil)
  }
  /// Přesunutý či přejmenovaný adresář relace podle xattr, identity souboru nebo otisku.
  private func findSession(_ record: SessionRecord, among directories: [URL]) -> URL? {
    let expected = URL(fileURLWithPath: record.file).lastPathComponent
    let hash = record.files[expected]
    return directories.first { readSessionTag($0) == record.id }
      ?? directories.first { record.inode != nil && itemIdentity($0) == record.inode }
      ?? directories.first {
        hash != nil && fm.fileExists(atPath: $0.appendingPathComponent(expected).path)
          && fileHash($0.appendingPathComponent(expected)) == hash
      }
  }
  /// Místně smazané relace jdou do Koše na webu; přejmenování jen aktualizuje index.
  /// Odstup opakovaného koše podle ID relace (jen v paměti; po spuštění appky se koš zkusí hned).
  private var trashRetry: [String: (count: Int, next: Double)] = [:]
  @MainActor private func propagateLocalDeletions(
    _ topic: Topic, active: [RemoteNoteList.Note], base: URL, endpoint: CloudEndpoint, token: String
  ) async throws -> [RemoteNoteList.Note] {
    let index = SessionIndex.shared
    let folderID = topic.cloudFolderID!
    let stamp = now().timeIntervalSince1970
    let trash = SessionIndex.key(trashURL(base)) + "/"
    let activeIDs = Set(active.map { $0.id.uuidString.lowercased() })
    // Člen týmu posílá do Koše jen vlastní relace; cizí smazání zůstane jen na tomto Macu.
    let authors = Dictionary(
      active.map { ($0.id.uuidString.lowercased(), $0.author?.id) }, uniquingKeysWith: { a, _ in a })
    func mayTrash(_ record: SessionRecord) -> Bool {
      topic.canManageCloudFolder || (account != nil && authors[record.id].flatMap { $0 } == account?.0)
    }
    var kept = 0
    func keepLocal(_ record: SessionRecord) {
      var next = record
      next.keptLocal = true
      next.trashPending = nil
      next.missingSince = next.missingSince ?? stamp
      next.held = nil
      next.askDelete = nil
      next.confirmed = nil
      index.put(next)
      kept += 1
    }
    defer {
      if kept > 0 {
        say(
          LF(
            "Smazání ve složce %@ zůstává jen na tomto Macu: cizí relace v týmové složce smí do Koše přesunout jen autor nebo správce.",
            topic.displayName))
      }
    }
    let records = index.cloudRecords(base: base, folder: folderID).filter {
      $0.trashed != true && activeIDs.contains($0.id) && ($0.stem != nil) == topic.combined
    }
    guard !records.isEmpty else { return active }
    // Společné soubory kořene a podsložek; smazaný celý soubor se jen znovu vygeneruje.
    var texts: [String: NSString] = [:]
    if topic.combined {
      let name = validCombinedFile(topic.combinedFile) ? topic.combinedFile : defaultCombinedFile
      for dir in [base] + (resolvedSubfolders[SessionIndex.key(base)] ?? [:]).values {
        let main = dir.appendingPathComponent(name)
        if let data = try? boundedData(main, max: markdownReadLimit), let value = String(data: data, encoding: .utf8) {
          texts[SessionIndex.key(main)] = value as NSString
        }
      }
      if texts.isEmpty { return active }
    }
    var cached: [URL]?
    var tags: Set<String>?
    func tree() -> [URL] {
      if let cached { return cached }
      let value = treeDirectories(base)
      cached = value
      return value
    }
    // Značky relací v adresářích vnořených složek (do hloubky 3).
    func nestedTags() -> Set<String> {
      if let tags { return tags }
      var found = Set<String>()
      for root in nestedRoots(base) {
        guard
          let walker = fm.enumerator(
            at: URL(fileURLWithPath: root, isDirectory: true), includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])
        else { continue }
        for case let url as URL in walker {
          if walker.level >= 3 || url.lastPathComponent == "assets" { walker.skipDescendants() }
          if let tag = readSessionTag(url) { found.insert(tag) }
          if found.count > 20000 { break }
        }
      }
      tags = found
      return found
    }
    var gone: [(SessionRecord, URL?)] = []
    var moves: [(SessionRecord, URL)] = []
    for var record in records {
      var present = false
      var inTrash: URL?
      if topic.combined {
        // Blok přesunutý do jiné podsložky, který se ještě nezapsal, není smazání.
        if record.length == 0 && record.hash.isEmpty { continue }
        guard let text = texts[record.file] else { continue }
        let lines = Set((text as String).components(separatedBy: "\n"))
        present =
          locateSession(record, in: text, avoid: []) != nil
          || record.images.contains { containsImageLink(text as String, $0) }
          || (!record.heading.isEmpty && lines.contains(record.heading))
      } else if isRoot(record, base) {
        // Plochá relace: hledá se jen její Markdown v celém stromu, nikdy celý adresář.
        let expected = URL(fileURLWithPath: record.file).lastPathComponent
        let hash = record.files[expected]
        let candidates = ([base] + tree()).flatMap {
          ((try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.pathExtension.lowercased() == "md" }
        }
        let trashed =
          ((try? fm.contentsOfDirectory(
            at: trashURL(base), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []).filter {
            $0.pathExtension.lowercased() == "md"
          }
        if fm.fileExists(atPath: record.file) {
          present = true
        } else if let moved = candidates.first(where: { readSessionTag($0) == record.id })
          ?? candidates.first(where: { hash != nil && fileHash($0) == hash })
        {
          present = true
          if let hash = record.files.removeValue(forKey: expected) { record.files[moved.lastPathComponent] = hash }
          record.file = SessionIndex.key(moved)
          record.flat = true
          writeSessionTag(moved, record.id)
        }
        // Markdown přesunutý uživatelem do .trash.
        else if let moved = trashed.first(where: { readSessionTag($0) == record.id })
          ?? trashed.first(where: { hash != nil && fileHash($0) == hash })
        {
          inTrash = moved
        }
      } else if let directory = fm.fileExists(atPath: record.directory.path)
        ? record.directory : findSession(record, among: tree())
      {
        if SessionIndex.key(directory).hasPrefix(trash) {
          inTrash = directory
        } else {
          present = true
          // Přejmenování nebo přesun uvnitř složky jen přepíše cestu v indexu.
          if let markdown = sessionMarkdown(in: directory, record), SessionIndex.key(markdown) != record.file {
            let old = URL(fileURLWithPath: record.file).lastPathComponent
            if let hash = record.files.removeValue(forKey: old) { record.files[markdown.lastPathComponent] = hash }
            record.file = SessionIndex.key(markdown)
            record.inode = itemIdentity(directory)
            writeSessionTag(directory, record.id)
          }
        }
      }
      if present {
        record.missingSince = nil
        record.held = nil
        record.confirmed = nil
        record.askDelete = nil
        record.keptLocal = nil
        record.trashPending = nil
        index.put(record)
        // Relace v jiném adresáři, než ji má cloud: přesun z Finderu (jen se stromem ze serveru a známou podsložkou).
        if !topic.combined, topic.subfolders != nil, resolved(record.subfolder, base: base) {
          let actual = home(record, base: base)
          let expected = container(record.subfolder, base: base)
          if SessionIndex.key(actual) != SessionIndex.key(expected), !SessionIndex.key(actual).hasPrefix(trash) {
            moves.append((record, actual))
          }
        }
        continue
      }
      // Přesun do adresáře vnořené složky není smazání; relace zůstane jen místní.
      if record.keptLocal != true, nestedTags().contains(record.id) {
        record.keptLocal = true
        record.missingSince = record.missingSince ?? stamp
        record.held = nil
        record.askDelete = nil
        record.confirmed = nil
        index.put(record)
        continue
      }
      // Smazání, které zůstalo jen místní, se znovu neposílá.
      if record.keptLocal == true { continue }
      // Neodeslané změny relace mají přednost; smazání počká, ale relace se znovu nestáhne.
      let busy = UUID(uuidString: record.id).map(pending) ?? true
      if let inTrash {
        if !busy { if mayTrash(record) { gone.append((record, inTrash)) } else { keepLocal(record) } }
        continue
      }
      guard let since = record.missingSince else {
        record.missingSince = stamp
        index.put(record)
        continue
      }
      if stamp - since >= 10 && !busy { if mayTrash(record) { gone.append((record, nil)) } else { keepLocal(record) } }
    }
    // Hromadné zmizení se posílá až po potvrzení.
    let deleted = gone.filter { $0.1 == nil && $0.0.confirmed != true }
    if deleted.count > 5 || (deleted.count > 1 && deleted.count * 2 > records.count) {
      for (record, _) in deleted where record.held != true {
        var next = record
        next.held = true
        index.put(next)
      }
      let held = Set(deleted.map(\.0.id))
      gone.removeAll { held.contains($0.0.id) }
    }
    // Smazání z disku (ne přesun do .trash) se nejdřív potvrdí, pokud to složka nemá vypnuté.
    let ask = topic.confirmLocalDeletes != false
    if ask {
      for (record, location) in gone where location == nil && record.confirmed != true && record.askDelete != true {
        var next = record
        next.askDelete = true
        index.put(next)
      }
      gone.removeAll { $0.1 == nil && $0.0.confirmed != true }
    }
    var removed = Set<String>()
    var waiting = Set<String>()
    var stopBatch = false
    // Relace v .trash čeká na koš: stažení ji nevrátí do složky a koš se pošle v dalším průchodu.
    func keepPendingTrash(_ record: SessionRecord, _ location: URL?) {
      guard let location else { return }
      var next = record
      next.trashPending = location.path
      index.put(next)
      waiting.insert(record.id)
    }
    for (record, location) in gone {
      if stopBatch {
        keepPendingTrash(record, location)
        continue
      }
      // Čekající koš po přechodné chybě se opakuje s odstupem, ne v každém průchodu.
      if record.trashPending != nil, let retry = trashRetry[record.id], retry.next > stamp {
        keepPendingTrash(record, location)
        continue
      }
      do {
        _ = try await send(endpoint, "/api/v1/sessions/" + record.id + "/trash", "POST", token, Data("{}".utf8))
        trashRetry[record.id] = nil
      }  // Záznam zahodí jen ověřená 404 z API; holá 404 se zkusí v dalším průchodu.
      catch let failure as CloudFailure where failure.isConfirmedNotFound {
        trashRetry[record.id] = nil
        index.remove(record)
        removed.insert(record.id)
        continue
      } catch let failure as CloudFailure where failure.isRoleForbidden {
        trashRetry[record.id] = nil
        keepLocal(record)
        continue
      } catch {
        // Odmítnutý požadavek (400, 413) ani zařízení bez přístupu (401, 403) opakování nespraví: relace se stáhne zpět jako dřív.
        let kind = CloudLibrary.classify(error)
        let denied = [401, 403].contains((error as? CloudFailure)?.status ?? 0)
        if kind != .permanent && !denied {
          // Odstup 15 s, pak dvojnásobný až po hodinu, od chvíle, kdy chyba dorazila; Retry-After má přednost.
          let count = (trashRetry[record.id]?.count ?? 0) + 1
          trashRetry[record.id] = (
            count,
            now().timeIntervalSince1970
              + max((error as? CloudFailure)?.retryAfter ?? 0, min(3600, 15 * pow(2, Double(min(count, 9) - 1))))
          )
          keepPendingTrash(record, location)
        }
        // Dřív čekající koš se po trvalé chybě vzdá, jinak by relace v .trash uvízla.
        else if record.trashPending != nil {
          trashRetry[record.id] = nil
          var next = record
          next.trashPending = nil
          index.put(next)
        }
        // Rate limit nebo výpadek připojení: zbytek dávky počká na další průchod.
        if kind == .stop && !denied { stopBatch = true }
        continue
      }
      guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
      let next = adoptLocalTrash(record, location: location, topic: topic, base: base)
      index.put(next)
      removed.insert(record.id)
      // Bez dotazu jde zpráva do systémové notifikace s akcí Obnovit; jinak do stavu v okně Cloudu.
      if !ask && location == nil && record.confirmed != true, let post = onTrashedQuietly {
        post(next, topic)
      } else {
        say(LF("Relace „%@“ přesunuta do Koše na webu (lze obnovit 30 dní).", record.title))
      }
    }
    var remaining = active.filter {
      let id = $0.id.uuidString.lowercased()
      return !removed.contains(id) && !waiting.contains(id)
    }
    if !moves.isEmpty {
      try await applyLocalMoves(moves, topic: topic, base: base, active: &remaining, endpoint: endpoint, token: token)
    }
    return remaining
  }
  /// Relace potvrzená v koši na webu: index převezme umístění v .trash (u relace z kořene i s obrázky).
  private func adoptLocalTrash(_ record: SessionRecord, location: URL?, topic: Topic, base: URL) -> SessionRecord {
    var next = record
    next.missingSince = nil
    next.held = nil
    next.confirmed = nil
    next.trashPending = nil
    if !topic.combined, isRoot(record, base), let location {
      // Relace z kořene: s Markdownem do .trash putují i její obrázky.
      let images = trashImages(record, base: base)
      let name = URL(fileURLWithPath: record.file).lastPathComponent
      if let hash = next.files.removeValue(forKey: name) { next.files[location.lastPathComponent] = hash }
      next.trashed = true
      next.away = record.file
      next.file = SessionIndex.key(location)
      next.rootMoved = images.moved
      next.trashCopies = images.copied
    } else if !topic.combined {
      next.trashed = true
      next.away = SessionIndex.key(record.directory)
      if let location {
        next.file = SessionIndex.key(
          sessionMarkdown(in: location, record)
            ?? location.appendingPathComponent(URL(fileURLWithPath: record.file).lastPathComponent))
        next.inode = itemIdentity(location)
      }
    }
    next.askDelete = nil
    return next
  }
  var onTrashedQuietly: ((SessionRecord, Topic) -> Void)?
  /// Systémové oznámení o relacích smazaných po konci předplatného.
  var onRetained: ((Topic) -> Void)?
  func notify(_ message: String) { say(message) }
  /// Relace smazané z disku, které čekají na potvrzení, po složkách.
  var deletePrompts: [(Topic, [SessionRecord])] {
    let asking = SessionIndex.shared.all.filter { $0.askDelete == true && $0.held != true }
    return topics.compactMap { topic in
      let list = asking.filter { Self.inFolder($0, topic) }
      return list.isEmpty ? nil : (topic, list)
    }
  }
  /// Odpověď na dotaz: do Koše na webu, nebo znovu stáhnout; volitelně se příště neptat.
  func resolveDeletePrompt(_ topic: Topic, trash: Bool, suppress: Bool) {
    let index = SessionIndex.shared
    index.batch {
      for var record in index.all where Self.inFolder(record, topic) && record.askDelete == true {
        if trash {
          record.askDelete = nil
          record.confirmed = true
          index.put(record)
        } else {
          index.remove(record)
        }
      }
    }
    if suppress { try? setConfirmLocalDeletes(topic, false) }
  }
  func setConfirmLocalDeletes(_ topic: Topic, _ value: Bool) throws {
    guard let i = records.firstIndex(where: { matches($0, topic) }) else { throw CloudFailure.invalid }
    var updated = records
    updated[i].confirmLocalDeletes = value ? nil : false
    try persist(updated)
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  /// Obnovení z notifikace: POST /restore a nové stažení.
  @MainActor @discardableResult func restoreFromNotification(_ id: UUID) async -> Bool {
    guard let c = currentConnection(), let endpoint = CloudEndpoint(c.endpoint) else { return false }
    do {
      _ = try await send(
        endpoint, "/api/v1/sessions/" + id.uuidString.lowercased() + "/restore", "POST", c.token, Data("{}".utf8))
    } catch {
      say((error as? CloudFailure)?.message ?? error.localizedDescription)
      return false
    }
    await refresh(c)
    return true
  }
  /// Složky se zadrženým hromadným smazáním.
  var heldFolders: [(Topic, Int)] {
    let held = SessionIndex.shared.all.filter { $0.held == true }
    return topics.compactMap { topic in
      let count = held.filter { Self.inFolder($0, topic) }.count
      return count > 0 ? (topic, count) : nil
    }
  }
  /// Potvrdí přesun do Koše, nebo relace znovu stáhne.
  func resolveHeld(_ topic: Topic, trash: Bool) {
    let index = SessionIndex.shared
    index.batch {
      for var record in index.all where Self.inFolder(record, topic) && record.held == true {
        if trash {
          record.held = nil
          record.confirmed = true
          index.put(record)
        } else {
          index.remove(record)
        }
      }
    }
  }
  private func trashURL(_ base: URL) -> URL { base.appendingPathComponent(".trash", isDirectory: true) }
  /// Najde relaci, kterou uživatel vrátil z .trash zpět do složky.
  private func isRoot(_ record: SessionRecord, _ base: URL) -> Bool {
    record.stem == nil && (record.flat == true || SessionIndex.key(record.directory) == SessionIndex.key(base))
  }
  /// Soubor záznamu: u ploché relace Markdown podle cesty, obrázky ze společného assets/.
  private func fileURL(_ record: SessionRecord, _ key: String, base: URL) -> URL {
    isRoot(record, base)
      ? (key == URL(fileURLWithPath: record.file).lastPathComponent
        ? URL(fileURLWithPath: record.file) : imageHome(record, base: base).appendingPathComponent(key))
      : record.directory.appendingPathComponent(key)
  }
  private func flatStem(_ name: String, in home: URL? = nil, base: URL) -> String {
    let home = home ?? base
    return uniqueName(name) {
      fm.fileExists(atPath: home.appendingPathComponent($0 + ".md").path)
        || fm.fileExists(atPath: home.appendingPathComponent("assets/" + $0 + "-1.png").path)
        || fm.fileExists(atPath: self.trashURL(base).appendingPathComponent($0 + ".md").path)
    }
  }
  /// Starší podsložky relací se zploští do kořene, pokud je nikdo neupravil; upravené zůstávají.
  private func flatten(_ topic: Topic, base: URL) {
    guard !topic.combined, let folder = topic.cloudFolderID else { return }
    let index = SessionIndex.shared
    let assets = base.appendingPathComponent("assets")
    for var record in index.cloudRecords(base: base, folder: folder)
    where record.trashed != true && !isRoot(record, base)
      && SessionIndex.key(record.directory.deletingLastPathComponent()) == SessionIndex.key(base)
    {
      let directory = record.directory
      let source = URL(fileURLWithPath: record.file)
      guard fm.fileExists(atPath: directory.path), directoryUnmodified(directory, record.files),
        let text = (try? boundedData(source, max: markdownReadLimit)).flatMap({ String(data: $0, encoding: .utf8) })
      else { continue }
      let guid = directory.lastPathComponent.range(of: "^[0-9a-f]{8}-[0-9a-f]{4}-", options: .regularExpression) != nil
      let stem = flatStem(
        guid
          ? readableSessionName(record.title, created: parseServerDate(record.created) ?? Date())
          : directory.lastPathComponent, base: base)
      var output = text
      var names: [String: String] = [:]
      for (i, image) in record.images.enumerated() {
        // Volné jméno i pro kontext a video obrázku, které jdou s ním.
        let name =
          uniqueName(stem + "-\(i+1)") { candidate in
            assetStemTaken(assets, candidate)
              || ["context.json", "har"].contains {
                fm.fileExists(atPath: assets.appendingPathComponent(candidate + "." + $0).path)
              } || names.values.contains(candidate + ".png")
          } + ".png"
        names[image] = name
      }
      output = rewriteImageLinks(output, order: record.images, rename: names)
      let target = base.appendingPathComponent(stem + ".md")
      try? fm.createDirectory(at: assets, withIntermediateDirectories: true)
      // Nejdřív obrázky s kontextem a videem (vše, nebo nic), Markdown až nakonec: při chybě se vrátí jen přesuny a v kořeni nezůstane soubor bez tagu (M11).
      let local = directory.appendingPathComponent("assets")
      let pairs = names.flatMap { old, new in
        zip(
          [local.appendingPathComponent(old)] + assetContextFiles(local, old) + assetVideoFiles(local, old),
          [assets.appendingPathComponent(new)] + assetContextFiles(assets, new) + assetVideoFiles(assets, new))
      }
      guard !fm.fileExists(atPath: target.path), moveAll(pairs, "flatten image move") else { continue }
      guard
        bestEffort("flatten markdown write", { try Data(output.utf8).write(to: target, options: .withoutOverwriting) })
      else {
        moveBack(pairs.filter { fm.fileExists(atPath: $0.1.path) })
        continue
      }
      bestEffort("flatten source removal") { try fm.removeItem(at: source) }
      // Prázdná podsložka (jen skryté soubory) se odstraní.
      if ((fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])?
        .allObjects as? [URL]) ?? []).allSatisfy({
          (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile != true
        })
      {
        try? fm.removeItem(at: directory)
      }
      var files = [target.lastPathComponent: sessionFingerprint(Data(output.utf8))]
      for name in names.values { files["assets/" + name] = fileHash(assets.appendingPathComponent(name)) }
      // Otisky kontextu a videa se přenesou pod nový název (soubory se přesunuly beze změny).
      for (old, new) in names {
        let o = (old as NSString).deletingPathExtension
        let n = (new as NSString).deletingPathExtension
        for suffix in [".context.json", ".har", ".mp4"] {
          if let hash = record.files["assets/" + o + suffix] { files["assets/" + n + suffix] = hash }
        }
      }
      var notes: [String: String] = [:]
      for (old, name) in names { notes[name] = record.notes[old] }
      record.file = SessionIndex.key(target)
      record.images = record.images.map { names[$0] ?? $0 }
      record.notes = notes
      record.imageComments = record.imageComments.map {
        Dictionary($0.map { (names[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
      }
      record.files = files
      record.flat = true
      record.inode = nil
      record.length = (output as NSString).length
      record.hash = sessionFingerprint(Data(output.utf8))
      record.heading = firstLine(output)
      index.put(record)
      writeSessionTag(target, record.id)
    }
  }
  /// Obrázky ploché relace, které nepoužívá žádná jiná poznámka v jejím adresáři (kořen nebo podsložka).
  private func ownImages(_ record: SessionRecord, container: URL) -> [String] {
    let key = SessionIndex.key(container)
    let others = SessionIndex.shared.all.filter {
      $0.id != record.id && $0.trashed != true && SessionIndex.key($0.directory) == key
    }.flatMap(\.images)
    let texts =
      ((try? fm.contentsOfDirectory(at: container, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
      .filter { $0.pathExtension.lowercased() == "md" && SessionIndex.key($0) != record.file }.compactMap {
        (try? boundedData($0, max: markdownReadLimit)).flatMap { String(data: $0, encoding: .utf8) }
      }
    return record.images.filter { name in !others.contains(name) && !texts.contains { containsImageLink($0, name) } }
  }
  /// Obrázky relace jdou do .trash/assets: vlastní se přesunou, sdílené s živou relací zkopírují.
  private func trashImages(_ record: SessionRecord, base: URL) -> (moved: [String], copied: [String]) {
    let home = imageHome(record, base: base)
    let assets = home.appendingPathComponent("assets")
    let trash = trashURL(base).appendingPathComponent("assets")
    let own = Set(ownImages(record, container: home))
    var moved: [String] = []
    var copied: [String] = []
    for image in record.images
    where fm.fileExists(atPath: assets.appendingPathComponent(image).path)
      && !fm.fileExists(atPath: trash.appendingPathComponent(image).path)
    {
      let target = trash.appendingPathComponent(image)
      try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      if own.contains(image) {
        if (try? fm.moveItem(at: assets.appendingPathComponent(image), to: target)) != nil {
          moved.append(image)
          // Video jde s posterem, aby se po obnovení dalo přejmenovat spolu s ním.
          for (source, side) in zip(assetVideoFiles(assets, image), assetVideoFiles(trash, image))
          where fm.fileExists(atPath: source.path) && !fm.fileExists(atPath: side.path) {
            bestEffort("trashed video move") { try fm.moveItem(at: source, to: side) }
          }
        }
      } else if (try? fm.copyItem(at: assets.appendingPathComponent(image), to: target)) != nil {
        copied.append(image)
      }
    }
    return (moved, copied)
  }
  /// Kopie sdílených obrázků z .trash zmizí, jen pokud jsou netknuté.
  private func removeTrashCopies(_ record: SessionRecord, base: URL) {
    for image in record.trashCopies ?? [] {
      let url = trashURL(base).appendingPathComponent("assets/" + image)
      if fileHash(url) == record.files["assets/" + image] {
        bestEffort("trash copy removal") { try fm.removeItem(at: url) }
      }
    }
  }
  /// Web přesunul do koše relaci z kořene: do .trash jde jen její Markdown a vlastní obrázky.
  private func trashRoot(_ record: SessionRecord, base: URL) {
    var next = record
    let markdown = URL(fileURLWithPath: record.file)
    let name = markdown.lastPathComponent
    let assets = imageHome(record, base: base).appendingPathComponent("assets")
    guard fm.fileExists(atPath: markdown.path) else {
      next.trashed = true
      next.away = record.file
      next.rootMoved = []
      SessionIndex.shared.put(next)
      return
    }
    guard fileHash(markdown) == record.files[name],
      record.images.allSatisfy({ fileHash(assets.appendingPathComponent($0)) == record.files["assets/" + $0] })
    else {
      notice(record)
      return
    }
    let trash = trashURL(base)
    let target = trash.appendingPathComponent(
      uniqueName((name as NSString).deletingPathExtension) {
        fm.fileExists(atPath: trash.appendingPathComponent($0 + ".md").path)
      } + ".md")
    try? fm.createDirectory(at: trash.appendingPathComponent("assets"), withIntermediateDirectories: true)
    guard (try? fm.moveItem(at: markdown, to: target)) != nil else { return }
    let images = trashImages(record, base: base)
    if let hash = next.files.removeValue(forKey: name) { next.files[target.lastPathComponent] = hash }
    next.trashed = true
    next.away = record.file
    next.file = SessionIndex.key(target)
    next.rootMoved = images.moved
    next.trashCopies = images.copied
    SessionIndex.shared.put(next)
  }
  /// Vrátí Markdown a přesunuté obrázky na původní místa; obsazené názvy dostanou příponu.
  private func restoreRoot(_ record: SessionRecord, base: URL, markdown found: URL? = nil) -> SessionRecord {
    var next = record
    let trash = trashURL(base)
    next.trashed = false
    next.noticed = nil
    let original = URL(fileURLWithPath: record.away ?? record.file)
    let current = found ?? URL(fileURLWithPath: record.file)
    // Obrázky se vrací vedle Markdownu: do původního adresáře (podsložky), jinak do kořene.
    let restoredHome =
      found?.deletingLastPathComponent()
      ?? (fm.fileExists(atPath: original.deletingLastPathComponent().path)
        ? original.deletingLastPathComponent() : base)
    let assets = restoredHome.appendingPathComponent("assets")
    if found != nil {
      next.file = SessionIndex.key(current)
    } else if fm.fileExists(atPath: current.path) {
      let stem = (original.lastPathComponent as NSString).deletingPathExtension
      let parent =
        fm.fileExists(atPath: original.deletingLastPathComponent().path) ? original.deletingLastPathComponent() : base
      let target = parent.appendingPathComponent(
        uniqueName(stem) { fm.fileExists(atPath: parent.appendingPathComponent($0 + ".md").path) } + ".md")
      if bestEffort("restored session move", { try fm.moveItem(at: current, to: target) }) {
        next.file = SessionIndex.key(target)
      }
    }
    if let hash = next.files.removeValue(forKey: current.lastPathComponent) {
      next.files[URL(fileURLWithPath: next.file).lastPathComponent] = hash
    }
    var renamed: [String: String] = [:]
    for image in record.rootMoved ?? []
    where fm.fileExists(atPath: trash.appendingPathComponent("assets/" + image).path) {
      let stem = (image as NSString).deletingPathExtension
      let ext = (image as NSString).pathExtension
      let name =
        uniqueName(stem) { candidate in
          [ext, "mp4", "frames"].contains {
            fm.fileExists(atPath: assets.appendingPathComponent(candidate + "." + $0).path)
          }
        } + "." + ext
      if bestEffort(
        "restored image move",
        {
          try fm.createDirectory(at: assets, withIntermediateDirectories: true)
          try fm.moveItem(at: trash.appendingPathComponent("assets/" + image), to: assets.appendingPathComponent(name))
        })
      {
        for (source, side) in zip(
          assetVideoFiles(trash.appendingPathComponent("assets"), image), assetVideoFiles(assets, name))
        where fm.fileExists(atPath: source.path) && !fm.fileExists(atPath: side.path) {
          bestEffort("restored video move") { try fm.moveItem(at: source, to: side) }
        }
        if name != image { renamed[image] = name }
      }
    }
    if !renamed.isEmpty {
      // Obsazený název: záznam i odkazy v Markdownu ukazují na přejmenovaný obrázek.
      next.images = next.images.map { renamed[$0] ?? $0 }
      next.notes = Dictionary(next.notes.map { (renamed[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
      next.imageComments = next.imageComments.map {
        Dictionary($0.map { (renamed[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
      }
      for (old, new) in renamed {
        if let hash = next.files.removeValue(forKey: "assets/" + old) { next.files["assets/" + new] = hash }
        let video = { (name: String) -> String in "assets/" + (name as NSString).deletingPathExtension + ".mp4" }
        if let hash = next.files.removeValue(forKey: video(old)) { next.files[video(new)] = hash }
      }
      let markdown = URL(fileURLWithPath: next.file)
      let key = markdown.lastPathComponent
      if let text = (try? boundedData(markdown, max: markdownReadLimit)).flatMap({ String(data: $0, encoding: .utf8) })
      {
        let pristine = fileHash(markdown) == next.files[key]
        let output = rewriteImageLinks(text, order: record.images, rename: renamed)
        if output != text,
          bestEffort("restored image links write", { try Data(output.utf8).write(to: markdown, options: .atomic) })
        {
          writeSessionTag(markdown, record.id)
          if pristine {
            next.files[key] = sessionFingerprint(Data(output.utf8))
            next.length = (output as NSString).length
            next.hash = sessionFingerprint(Data(output.utf8))
            next.heading = firstLine(output)
          }
        }
      }
    }
    removeTrashCopies(record, base: base)
    next.away = nil
    next.rootMoved = nil
    next.trashCopies = nil
    SessionIndex.shared.put(next)
    return next
  }
  private func userRestored(_ record: SessionRecord, base: URL) -> URL? {
    if record.rootMoved != nil {
      // Markdown vrácený uživatelem z .trash do kořene.
      guard !fm.fileExists(atPath: record.file) else { return nil }
      let name = URL(fileURLWithPath: record.file).lastPathComponent
      let hash = record.files[name]
      // Kořen i původní podsložka.
      let places =
        [base]
        + [record.away.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }].compactMap { $0 }.filter {
          SessionIndex.key($0) != SessionIndex.key(base)
        }
      let files = places.flatMap {
        ((try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
          .filter { $0.pathExtension.lowercased() == "md" }
      }
      return files.first { readSessionTag($0) == record.id } ?? files.first { hash != nil && fileHash($0) == hash }
    }
    if record.stem != nil {
      guard let note = record.trashNote, !fm.fileExists(atPath: note) else { return nil }
      let direct = base.appendingPathComponent(URL(fileURLWithPath: note).lastPathComponent)
      if fm.fileExists(atPath: direct.path),
        sessionTagIDs(direct) == [record.id] || fileHash(direct) == record.trashHash
      {
        return direct
      }
      let files =
        (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
      return files.first { $0.pathExtension.lowercased() == "md" && sessionTagIDs($0) == [record.id] }
    }
    let directory = record.directory
    let markdown = URL(fileURLWithPath: record.file).lastPathComponent
    guard !fm.fileExists(atPath: directory.path) else { return nil }
    let children =
      (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
    let candidates =
      [base.appendingPathComponent(directory.lastPathComponent, isDirectory: true)]
      + children.filter { readSessionTag($0) == record.id }
    return candidates.first {
      fm.fileExists(atPath: $0.appendingPathComponent(markdown).path)
        && (readSessionTag($0) == record.id || fileHash($0.appendingPathComponent(markdown)) == record.files[markdown])
    }
  }
  private func adoptUserRestore(_ record: SessionRecord, found: URL, base: URL) {
    if record.rootMoved != nil {
      _ = restoreRoot(record, base: base, markdown: found)
      return
    }
    var next = record
    next.trashed = false
    next.noticed = nil
    next.away = nil
    if record.stem != nil {
      removeTrashCopies(record, base: base)
      moveImagesBack(record, base: base)
      if fileHash(found) == record.trashHash { try? fm.removeItem(at: found) }
      next.trashNote = nil
      next.trashHash = nil
      next.trashCopies = nil
    } else {
      next.file = SessionIndex.key(found.appendingPathComponent(URL(fileURLWithPath: record.file).lastPathComponent))
    }
    SessionIndex.shared.put(next)
  }
  private func moveImagesBack(_ record: SessionRecord, base: URL) {
    let home = home(record, base: base)
    for name in record.images {
      let from = trashURL(base).appendingPathComponent("assets/" + name)
      let to = home.appendingPathComponent("assets/" + name)
      guard fm.fileExists(atPath: from.path), !fm.fileExists(atPath: to.path) else { continue }
      guard
        bestEffort(
          "restored image move",
          {
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: from, to: to)
          })
      else { continue }
      for (source, side) in zip(
        assetVideoFiles(trashURL(base).appendingPathComponent("assets"), name),
        assetVideoFiles(home.appendingPathComponent("assets"), name))
      where fm.fileExists(atPath: source.path) && !fm.fileExists(atPath: side.path) {
        bestEffort("restored video move") { try fm.moveItem(at: source, to: side) }
      }
    }
  }
  /// Video posteru v .trash: MP4 jen netknuté (hash z indexu), složka snímků s ním.
  private func removeTrashedVideo(_ record: SessionRecord, image: String, base: URL) {
    let files = assetVideoFiles(trashURL(base).appendingPathComponent("assets"), image)
    guard let hash = record.files["assets/" + (image as NSString).deletingPathExtension + ".mp4"],
      fileHash(files[0]) == hash
    else { return }
    for url in files { try? fm.removeItem(at: url) }
  }
  /// Natrvalo smazaná relace zmizí z .trash, jen pokud ji nikdo neupravil.
  private func purge(_ record: SessionRecord, base: URL) {
    let index = SessionIndex.shared
    if let moved = record.rootMoved {
      // Smaže se jen to, co se do .trash přesunulo s relací, a jen netknuté.
      let markdown = URL(fileURLWithPath: record.file)
      if SessionIndex.key(markdown).hasPrefix(SessionIndex.key(trashURL(base)) + "/"),
        fileHash(markdown) == record.files[markdown.lastPathComponent]
      {
        try? fm.removeItem(at: markdown)
      }
      for image in moved {
        let url = trashURL(base).appendingPathComponent("assets/" + image)
        if fileHash(url) == record.files["assets/" + image] {
          try? fm.removeItem(at: url)
          removeTrashedVideo(record, image: image, base: base)
        }
      }
      removeTrashCopies(record, base: base)
      index.remove(record)
      return
    }
    if record.stem != nil {
      if record.trashed == true {
        if let note = record.trashNote, fileHash(URL(fileURLWithPath: note)) == record.trashHash {
          try? fm.removeItem(atPath: note)
        }
        for name in record.images {
          let url = trashURL(base).appendingPathComponent("assets/" + name)
          if fileHash(url) == record.files["assets/" + name] {
            try? fm.removeItem(at: url)
            removeTrashedVideo(record, image: name, base: base)
          }
        }
      } else {
        var copy = record
        _ = trashCombined(&copy, base: base)
      }
    } else {
      let directory = record.directory
      // Mazat se smí jen adresář uvnitř .trash, nikdy kořen složky.
      if record.trashed == true {
        if SessionIndex.key(directory).hasPrefix(SessionIndex.key(trashURL(base)) + "/"),
          directoryUnmodified(directory, record.files)
        {
          try? fm.removeItem(at: directory)
        }
      } else if isRoot(record, base) {
        trashRoot(record, base: base)
      } else if SessionIndex.key(directory).hasPrefix(SessionIndex.key(base) + "/"),
        !SessionIndex.key(directory).hasPrefix(SessionIndex.key(trashURL(base)) + "/"),
        directoryUnmodified(directory, record.files)
      {
        let trash = trashURL(base)
        try? fm.createDirectory(at: trash, withIntermediateDirectories: true)
        try? fm.moveItem(
          at: directory,
          to: trash.appendingPathComponent(
            uniqueName(directory.lastPathComponent) { fm.fileExists(atPath: trash.appendingPathComponent($0).path) }))
      }
    }
    index.remove(record)
  }
  /// Retenční smazání: soubory jdou do .trash i upravené a záznam z indexu zmizí.
  /// Úklid koše (purge) pracuje jen se záznamy indexu, takže tyto soubory už nikdy nesmaže.
  /// Při chybě přesunu záznam zůstává a další synchronizace to zkusí znovu.
  private func retain(_ record: SessionRecord, base: URL) -> Bool {
    let index = SessionIndex.shared
    let trash = trashURL(base)
    if record.trashed != true {
      if record.stem != nil {
        guard let note = record.note, let stem = record.stem, let renamed = retainImages(record, base: base) else {
          return false
        }
        let body = cloudSessionBody(
          note, images: record.images.map { renamed[$0] ?? $0 },
          fallbackTitle: record.fallback.flatMap { $0.isEmpty ? nil : $0 })
        let file = trash.appendingPathComponent(
          uniqueName(stem) { fm.fileExists(atPath: trash.appendingPathComponent($0 + ".md").path) } + ".md")
        guard
          bestEffort(
            "retained combined session write", { try Data(body.utf8).write(to: file, options: .withoutOverwriting) })
        else { return false }
        writeSessionTag(file, record.id)
      } else if isRoot(record, base) {
        // Obrázky dřív než Markdown, aby šlo přepsat odkazy na přejmenované.
        guard let renamed = retainImages(record, base: base) else { return false }
        let markdown = URL(fileURLWithPath: record.file)
        if fm.fileExists(atPath: markdown.path), !SessionIndex.key(markdown).hasPrefix(SessionIndex.key(trash) + "/") {
          let target = trash.appendingPathComponent(
            uniqueName(markdown.deletingPathExtension().lastPathComponent) {
              fm.fileExists(atPath: trash.appendingPathComponent($0 + ".md").path)
            } + ".md")
          guard bestEffort("retained session move", { try fm.moveItem(at: markdown, to: target) }) else { return false }
          if !renamed.isEmpty,
            let text = (try? boundedData(target, max: markdownReadLimit)).flatMap({ String(data: $0, encoding: .utf8) })
          {
            let output = rewriteImageLinks(text, order: record.images, rename: renamed)
            // Štítek relace se zapíše i po nepovedeném přepisu odkazů (jako dřív), aby soubor nepřišel o ID.
            if output != text {
              bestEffort("retained image links write") { try Data(output.utf8).write(to: target, options: .atomic) }
              writeSessionTag(target, record.id)
            }
          }
        }
      } else {
        let directory = record.directory
        if fm.fileExists(atPath: directory.path), SessionIndex.key(directory).hasPrefix(SessionIndex.key(base) + "/"),
          !SessionIndex.key(directory).hasPrefix(SessionIndex.key(trash) + "/")
        {
          guard
            bestEffort(
              "retained session directory move",
              {
                try fm.createDirectory(at: trash, withIntermediateDirectories: true)
                try fm.moveItem(
                  at: directory,
                  to: trash.appendingPathComponent(
                    uniqueName(directory.lastPathComponent) {
                      fm.fileExists(atPath: trash.appendingPathComponent($0).path)
                    }))
              })
          else { return false }
        }
      }
    }
    // Přesun mohl změnit cestu záznamu; maže se podle ID a kořene.
    index.remove(record)
    if let id = UUID(uuidString: record.id), let current = index.cloud(id, base: base) { index.remove(current) }
    return true
  }
  /// Obrázky relace s videem a kontextem jdou do .trash/assets; obsazený název dostane příponu.
  /// Vlastní se přesunou, sdílené s jinou relací zkopírují; nil = přesun selhal.
  private func retainImages(_ record: SessionRecord, base: URL) -> [String: String]? {
    let home = imageHome(record, base: base)
    let assets = home.appendingPathComponent("assets")
    let trash = trashURL(base).appendingPathComponent("assets")
    let own = Set(ownImages(record, container: home))
    var renamed: [String: String] = [:]
    for image in record.images where fm.fileExists(atPath: assets.appendingPathComponent(image).path) {
      let stem = (image as NSString).deletingPathExtension
      let ext = (image as NSString).pathExtension
      let name =
        uniqueName(stem) { candidate in
          [ext, "context.json", "har", "mp4", "frames"].contains {
            fm.fileExists(atPath: trash.appendingPathComponent(candidate + "." + $0).path)
          }
        } + "." + ext
      let sources =
        [assets.appendingPathComponent(image)] + assetContextFiles(assets, image) + assetVideoFiles(assets, image)
      let targets = [trash.appendingPathComponent(name)] + assetContextFiles(trash, name) + assetVideoFiles(trash, name)
      guard
        bestEffort(
          "retained image move",
          {
            try fm.createDirectory(at: trash, withIntermediateDirectories: true)
            for (source, target) in zip(sources, targets) where fm.fileExists(atPath: source.path) {
              if own.contains(image) {
                try fm.moveItem(at: source, to: target)
              } else {
                try fm.copyItem(at: source, to: target)
              }
            }
          })
      else { return nil }
      if name != image { renamed[image] = name }
    }
    return renamed
  }
  private func restoreSeparate(_ record: SessionRecord, base: URL) -> SessionRecord {
    if record.rootMoved != nil { return restoreRoot(record, base: base) }
    var next = record
    next.trashed = false
    next.noticed = nil
    let directory = record.directory
    let markdown = URL(fileURLWithPath: record.file).lastPathComponent
    if fm.fileExists(atPath: directory.path),
      SessionIndex.key(directory).hasPrefix(SessionIndex.key(trashURL(base)) + "/")
    {
      let original = record.away.map { URL(fileURLWithPath: $0).lastPathComponent } ?? directory.lastPathComponent
      let target = base.appendingPathComponent(
        uniqueName(original) { fm.fileExists(atPath: base.appendingPathComponent($0).path) }, isDirectory: true)
      if (try? fm.moveItem(at: directory, to: target)) != nil {
        next.file = SessionIndex.key(target.appendingPathComponent(markdown))
      }
    }
    next.away = nil
    SessionIndex.shared.put(next)
    return next
  }
  private func trashSeparate(_ id: UUID, base: URL) {
    let index = SessionIndex.shared
    guard var record = index.cloud(id, base: base), record.trashed != true, record.stem == nil else { return }
    if isRoot(record, base) {
      trashRoot(record, base: base)
      return
    }
    let directory = record.directory
    let markdown = URL(fileURLWithPath: record.file).lastPathComponent
    // Starší adresář relace může ležet i v podsložce, nikdy ale v .trash.
    guard SessionIndex.key(directory).hasPrefix(SessionIndex.key(base) + "/"),
      !SessionIndex.key(directory).hasPrefix(SessionIndex.key(trashURL(base)) + "/")
    else { return }
    if !fm.fileExists(atPath: directory.path) {
      record.trashed = true
      record.away = SessionIndex.key(directory)
      index.put(record)
      return
    }
    guard directoryUnmodified(directory, record.files) else {
      notice(record)
      return
    }
    let trash = trashURL(base)
    try? fm.createDirectory(at: trash, withIntermediateDirectories: true)
    let target = trash.appendingPathComponent(
      uniqueName(directory.lastPathComponent) { fm.fileExists(atPath: trash.appendingPathComponent($0).path) },
      isDirectory: true)
    guard (try? fm.moveItem(at: directory, to: target)) != nil else { return }
    record.away = SessionIndex.key(directory)
    record.trashed = true
    record.file = SessionIndex.key(target.appendingPathComponent(markdown))
    index.put(record)
  }
  /// Blok společného souboru se v koši uloží jako samostatná poznámka s obrázky.
  private func trashCombined(_ record: inout SessionRecord, base: URL) -> Bool {
    guard let note = record.note, let stem = record.stem else { return false }
    let assets = home(record, base: base).appendingPathComponent("assets")
    let trash = trashURL(base)
    for name in record.images {
      let url = assets.appendingPathComponent(name)
      if fm.fileExists(atPath: url.path),
        fileHash(url) != record.files["assets/" + name]
          || fm.fileExists(atPath: trash.appendingPathComponent("assets/" + name).path)
      {
        return false
      }
    }
    record.trashCopies = trashImages(record, base: base).copied
    let body = cloudSessionBody(
      note, images: record.images, fallbackTitle: record.fallback.flatMap { $0.isEmpty ? nil : $0 })
    let file = trash.appendingPathComponent(
      uniqueName(stem) { fm.fileExists(atPath: trash.appendingPathComponent($0 + ".md").path) } + ".md")
    guard (try? Data(body.utf8).write(to: file, options: .withoutOverwriting)) != nil else { return false }
    writeSessionTag(file, record.id)
    record.trashNote = SessionIndex.key(file)
    record.trashHash = sessionFingerprint(Data(body.utf8))
    record.trashed = true
    SessionIndex.shared.put(record)
    return true
  }
  private func restoreCombined(_ record: SessionRecord, base: URL) -> SessionRecord {
    removeTrashCopies(record, base: base)
    moveImagesBack(record, base: base)
    if let note = record.trashNote, fileHash(URL(fileURLWithPath: note)) == record.trashHash {
      try? fm.removeItem(atPath: note)
    }
    var next = record
    next.trashed = false
    next.trashNote = nil
    next.trashHash = nil
    next.noticed = nil
    next.trashCopies = nil
    SessionIndex.shared.put(next)
    return next
  }
  private func cloudRecord(_ id: UUID, topic: Topic, base: URL, body: String, images names: [String], note: RemoteNote)
    -> SessionRecord
  {
    SessionRecord(
      id: id.uuidString.lowercased(), file: "", start: 0, length: (body as NSString).length,
      hash: sessionFingerprint(Data(body.utf8)), heading: firstLine(body), title: note.title, comment: note.comment,
      template: note.template, images: names,
      notes: Dictionary(zip(names, note.captions), uniquingKeysWith: { a, _ in a }), combined: false, footer: "",
      files: [:], seen: 0, base: SessionIndex.key(base), folder: topic.cloudFolderID?.uuidString.lowercased(),
      owner: topic.cloudOwnerID?.uuidString.lowercased(), origin: topic.cloudOrigin, author: note.author?.name,
      authorID: note.author?.id?.uuidString.lowercased(), tags: note.markdownTags.isEmpty ? nil : note.markdownTags)
  }
  /// Starší stažení `<uuid>/Note.md` se přejmenuje, pokud ho nikdo neupravil; upravené zůstává na místě.
  private func migrateSeparate(
    _ id: UUID, note: RemoteNote, created: String?, topic: Topic, base: URL, endpoint: CloudEndpoint, owner: UUID
  ) -> SessionRecord? {
    let lower = id.uuidString.lowercased()
    let receipt = readReceipt(receiptFile(endpoint, owner: owner, base: base, id: id))
    let name = receipt?.name ?? lower
    guard name == lower || (name.hasPrefix(lower + "-") && name.count == lower.count + 13) else { return nil }
    let directory = base.appendingPathComponent(name, isDirectory: true)
    let markdown = directory.appendingPathComponent("Note.md")
    guard let data = try? boundedData(markdown, max: markdownReadLimit), let text = String(data: data, encoding: .utf8),
      let (body, metadata) = legacyCloudBody(text)
    else { return nil }
    var record = cloudRecord(id, topic: topic, base: base, body: body, images: metadata.images, note: note)
    record.title = metadata.title
    record.comment = metadata.comment
    record.template = metadata.template
    record.notes = metadata.imageNotes
    record.file = SessionIndex.key(markdown)
    record.files = receipt?.files ?? [:]
    record.updated = receipt?.updated
    record.created = created
    record.digest = receipt?.fingerprint
    record.shas = receipt?.shas
    if let files = receipt?.files, sessionFingerprint(Data(body.utf8)) == metadata.bodyHash,
      directoryUnmodified(directory, files)
    {
      let readable = uniqueName(
        readableSessionName(
          note.title, created: parseServerDate(created) ?? Date(), fallback: DefaultTitle.resolve(topic))
      ) { fm.fileExists(atPath: base.appendingPathComponent($0).path) }
      let target = base.appendingPathComponent(readable, isDirectory: true)
      let renamed = target.appendingPathComponent(readable + ".md")
      if (try? fm.moveItem(at: directory, to: target)) != nil {
        if (try? Data(body.utf8).write(to: renamed, options: .withoutOverwriting)) != nil {
          try? fm.removeItem(at: target.appendingPathComponent("Note.md"))
          var updated = files
          updated.removeValue(forKey: "Note.md")
          updated[readable + ".md"] = sessionFingerprint(Data(body.utf8))
          record.file = SessionIndex.key(renamed)
          record.files = updated
          record.inode = itemIdentity(target)
          writeSessionTag(target, lower)
          writeSessionTag(renamed, lower)
        } else {
          record.file = SessionIndex.key(target.appendingPathComponent("Note.md"))
          record.files = [:]
        }
      }
    }
    SessionIndex.shared.put(record)
    return record
  }
  @MainActor private func download(
    _ item: RemoteNoteList.Note, topic: Topic, base: URL, endpoint: CloudEndpoint, token: String
  ) async throws {
    let id = item.id
    let lower = id.uuidString.lowercased()
    let index = SessionIndex.shared
    guard isCurrent(topic, token: token), let owner = topic.cloudOwnerID else { throw CloudFailure.invalid }
    var record = index.cloud(id, base: base)
    if let saved = record, saved.stem != nil { record = nil }
    // Místně smazaná relace čeká na potvrzení a znovu se nestahuje.
    if let saved = record, saved.missingSince != nil || saved.held == true { return }
    // Relace přesunutá do .trash čeká na koš na webu; v kořeni se znovu neobjeví.
    // Vrácená z .trash (soubor tam už není) se stáhne jako dřív, i když seznam koše tento průchod chybí.
    if let saved = record, let pending = saved.trashPending, saved.trashed != true, fm.fileExists(atPath: pending) {
      return
    }
    // Na webu obnovená relace se vrací z koše.
    // Přesun z Finderu čeká na server: nic se nestahuje ani nepřesouvá, obrázky zatím leží na starém místě.
    if localMoves.contains(lower), record?.trashed != true { return }
    if let saved = record, saved.trashed == true { record = restoreSeparate(saved, base: base) }
    func exists(_ r: SessionRecord) -> Bool {
      isRoot(r, base) ? fm.fileExists(atPath: r.file) : fm.fileExists(atPath: r.directory.path)
    }
    // Umístění podle serveru: jiná podsložka znamená přesun souborů (server vyhrává), ne nové stažení.
    let want = container(item.subfolder, base: base)
    if var saved = record {
      if saved.subfolder != item.subfolder
        || (item.location_revision != nil && saved.location != item.location_revision?.value)
      {
        saved.subfolder = item.subfolder
        saved.location = item.location_revision?.value ?? saved.location
        index.put(saved)
        record = saved
      }
      // Starší server podsložky nezná: umístění na disku zůstává uživateli.
      if topic.subfolders != nil, !localMoves.contains(lower), resolved(item.subfolder, base: base), exists(saved),
        SessionIndex.key(home(saved, base: base)) != SessionIndex.key(want),
        let moved = relocate(saved, from: imageHome(saved, base: base), to: want, base: base)
      {
        record = moved
      }
    }
    func present(_ r: SessionRecord) -> Bool {
      !r.files.isEmpty && r.files.keys.allSatisfy { fm.fileExists(atPath: self.fileURL(r, $0, base: base).path) }
    }
    // Beze změny na serveru se nic nestahuje.
    // Změněná revize (úprava, komentář, šablona) znamená nové vykreslení i beze změny updated_at.
    // Relace bez názvu se vykreslí znovu i po změně výchozího názvu.
    // fallback: nil = starší záznam, "" = server má název, jinak použitý výchozí název.
    func fallbackCurrent(_ r: SessionRecord) -> Bool {
      guard let f = r.fallback else { return !r.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
      return f.isEmpty || f == DefaultTitle.resolve(topic)
    }
    if let saved = record, let updated = item.updated_at, saved.updated == updated,
      item.revision == nil || item.revision?.value == saved.revision,
      renderUpToDate(saved.render, title: saved.title, combined: false), fallbackCurrent(saved), present(saved)
    {
      return
    }
    let (note, stamp, digest) = try await fetchNote(id, endpoint: endpoint, token: token)
    let created = stamp?.created_at ?? item.created_at
    if record == nil {
      record = migrateSeparate(
        id, note: note, created: created, topic: topic, base: base, endpoint: endpoint, owner: owner)
    }
    if var saved = record, saved.digest == digest, Self.renderCurrent(saved, note, combined: false),
      fallbackCurrent(saved), present(saved)
    {
      saved.updated = stamp?.updated_at ?? item.updated_at
      saved.created = saved.created ?? created
      saved.revision = stamp?.revision?.value ?? saved.revision
      saved.render = cloudRenderVersion
      if saved != record { index.put(saved) }
      return
    }
    let data = try await images(note, topic: topic, endpoint: endpoint, token: token)
    let shas = data.map(sessionFingerprint)
    let contexts = try await contextAttachments(note, topic: topic, endpoint: endpoint, token: token)
    func sidecar(_ key: String) -> Bool {
      key.hasSuffix(".context.json") || key.hasSuffix(".har") || key.hasSuffix(".mp4")
    }
    guard try Topics.checkedDestination(topic.folder) == base, isCurrent(topic, token: token) else {
      throw CloudFailure.invalid
    }
    try Topics.validateDestination(topic, folder: base, among: otherTopics, nested: true)
    let assets = base.appendingPathComponent("assets")
    try fm.createDirectory(at: assets, withIntermediateDirectories: true)
    func finished(_ file: URL, _ body: String, _ names: [String], _ files: [String: String]) -> SessionRecord {
      var next = cloudRecord(id, topic: topic, base: base, body: body, images: names, note: note)
      next.updated = stamp?.updated_at ?? item.updated_at
      next.created = record?.created ?? created
      next.digest = digest
      next.shas = shas
      next.revision = stamp?.revision?.value
      next.file = SessionIndex.key(file)
      next.files = files
      next.flat = true
      next.render = cloudRenderVersion
      next.imageTemplate = note.image_template
      next.imageComments = cloudImageComments(note, images: names)
      next.fallback =
        note.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? DefaultTitle.resolve(topic) : ""
      next.subfolder = item.subfolder
      next.location = item.location_revision?.value ?? record?.location
      return next
    }
    if let saved = record, !isRoot(saved, base), fm.fileExists(atPath: saved.directory.path),
      directoryUnmodified(saved.directory, saved.files)
    {
      // Starší netknutá podsložka se aktualizuje na místě; při další synchronizaci se zploští.
      let directory = saved.directory
      let markdown = URL(fileURLWithPath: saved.file).lastPathComponent
      let names = note.images.map { "\($0.index).png" }
      let body = cloudSessionBody(
        note, images: names, contexts: contexts, assets: directory.appendingPathComponent("assets"),
        fallbackTitle: DefaultTitle.resolve(topic))
      var files: [String: Data] = [markdown: Data(body.utf8)]
      for (name, bytes) in zip(names, data) { files["assets/" + name] = bytes }
      try fm.createDirectory(at: directory.appendingPathComponent("assets"), withIntermediateDirectories: true)
      for (name, bytes) in files { try bytes.write(to: directory.appendingPathComponent(name), options: .atomic) }
      let sides = try writeContextAttachments(
        contexts, names: names, assets: directory.appendingPathComponent("assets"), previous: saved.files)
      for name in saved.files.keys where files[name] == nil && sides[name] == nil {
        try? fm.removeItem(at: directory.appendingPathComponent(name))
      }
      var next = finished(
        URL(fileURLWithPath: saved.file), body, names, files.mapValues(sessionFingerprint).merging(sides) { a, _ in a })
      next.flat = nil
      next.inode = itemIdentity(directory)
      index.put(next)
      writeSessionTag(directory, lower)
      writeSessionTag(directory.appendingPathComponent(markdown), lower)
      return
    }
    if let saved = record, exists(saved) {
      let flat = isRoot(saved, base)
      let markdown = URL(fileURLWithPath: saved.file)
      let stem = markdown.deletingPathExtension().lastPathComponent
      let folderAssets =
        flat
        ? imageHome(saved, base: base).appendingPathComponent("assets")
        : saved.directory.appendingPathComponent("assets")
      var names: [String] = []
      for i in data.indices {
        names.append(
          i < saved.images.count
            ? saved.images[i]
            : (flat
              ? uniqueName(stem + "-\(i+1)") { assetStemTaken(folderAssets, $0) || names.contains($0 + ".png") }
                + ".png" : "\(i+1).png"))
      }
      let unmodified =
        !saved.files.isEmpty && saved.files.allSatisfy { fileHash(fileURL(saved, $0.key, base: base)) == $0.value }
      if unmodified, saved.shas == shas,
        !flat
          || fileHash(markdown)
            == sessionFingerprint(
              Data(
                cloudSessionBody(
                  note, images: names, contexts: contexts, assets: folderAssets,
                  fallbackTitle: DefaultTitle.resolve(topic)
                ).utf8)),
        saved.title == note.title, saved.comment == note.comment,
        effectiveSessionTemplate(saved.template) == effectiveSessionTemplate(note.template),
        saved.images.map({ saved.notes[$0] ?? "" }) == note.captions,
        !note.template.contains("{author}") || saved.author == note.author?.name,
        (saved.tags ?? []) == note.markdownTags
      {
        // Netknutá kopie se shoduje s cloudem; jen se zapíše otisk serveru.
        var same = saved
        same.files = saved.files.filter { !sidecar($0.key) }.merging(
          try writeContextAttachments(contexts, names: names, assets: folderAssets, previous: saved.files)
        ) { a, _ in a }
        same.digest = digest
        same.author = note.author?.name
        same.authorID = note.author?.id?.uuidString.lowercased()
        same.revision = stamp?.revision?.value
        same.updated = stamp?.updated_at ?? item.updated_at
        same.created = saved.created ?? created
        same.render = cloudRenderVersion
        same.imageTemplate = note.image_template
        same.imageComments = cloudImageComments(note, images: names)
        index.put(same)
        return
      }
      if flat && unmodified {
        // Netknutá plochá relace se aktualizuje na místě; nové snímky dostanou další -N ve společném assets/.
        let body = cloudSessionBody(
          note, images: names, contexts: contexts, assets: folderAssets, fallbackTitle: DefaultTitle.resolve(topic))
        var files = [markdown.lastPathComponent: sessionFingerprint(Data(body.utf8))]
        try fm.createDirectory(at: folderAssets, withIntermediateDirectories: true)
        for (name, bytes) in zip(names, data) {
          let url = folderAssets.appendingPathComponent(name)
          if fileHash(url) != sessionFingerprint(bytes) { try bytes.write(to: url, options: .atomic) }
          files["assets/" + name] = sessionFingerprint(bytes)
        }
        try Data(body.utf8).write(to: markdown, options: .atomic)
        files.merge(try writeContextAttachments(contexts, names: names, assets: folderAssets, previous: saved.files)) {
          a, _ in a
        }
        index.put(finished(markdown, body, names, files))
        writeSessionTag(markdown, lower)
        return
      }
      // Upravená místní kopie zůstává; cloudová verze jde vedle jako <název>_cloud.md.
      var links: [String] = []
      var fresh: [Int: [String: Data]] = [:]
      for (position, (name, bytes)) in zip(names, data).enumerated() {
        let url = folderAssets.appendingPathComponent(name)
        let hash = fileHash(url)
        if hash == nil {
          try fm.createDirectory(at: folderAssets, withIntermediateDirectories: true)
          try bytes.write(to: url, options: .withoutOverwriting)
          links.append(name)
          fresh[position + 1] = contexts[position + 1]
        } else if hash == sessionFingerprint(bytes) {
          links.append(name)
        } else {
          links.append(
            try writeGeneratedCopy(
              bytes, to: folderAssets.appendingPathComponent((name as NSString).deletingPathExtension + "_cloud.png")
            ).lastPathComponent)
          fresh[position + 1] = contexts[position + 1]
        }
      }
      // Video a kontext jen k nově zapsaným obrázkům; místní soubory upravené relace se nemění ani nemažou.
      let videoFree = { (position: Int) -> Bool in
        !assetVideoFiles(folderAssets, links[position - 1]).contains { fm.fileExists(atPath: $0.path) }
          && !assetContextFiles(folderAssets, links[position - 1]).contains { fm.fileExists(atPath: $0.path) }
      }
      fresh = fresh.filter { videoFree($0.key) }
      let sides = try writeContextAttachments(fresh, names: links, assets: folderAssets)
      let copy = markdown.deletingLastPathComponent().appendingPathComponent(stem + "_cloud.md")
      let text = Data(
        cloudSessionBody(note, images: links, contexts: fresh, fallbackTitle: DefaultTitle.resolve(topic)).utf8)
      if !fm.fileExists(atPath: copy.path) || fileHash(copy) == saved.cloudCopy {
        try text.write(to: copy, options: .atomic)
      }
      var kept = saved
      kept.fallback =
        note.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? DefaultTitle.resolve(topic) : ""
      kept.digest = digest
      kept.revision = stamp?.revision?.value
      kept.updated = stamp?.updated_at ?? item.updated_at
      kept.shas = shas
      kept.cloudCopy = sessionFingerprint(text)
      kept.render = cloudRenderVersion
      kept.files.merge(sides) { _, b in b }
      index.put(kept)
      return
    }
    // Nová relace: „YYYY-MM-DD Název.md“ v kořeni nebo podsložce, obrázky „YYYY-MM-DD Název-N.png“ v jejím assets/.
    let home = want
    let homeAssets = home.appendingPathComponent("assets")
    try fm.createDirectory(at: homeAssets, withIntermediateDirectories: true)
    let stem = flatStem(
      readableSessionName(
        note.title, created: parseServerDate(record?.created ?? created) ?? Date(),
        fallback: DefaultTitle.resolve(topic)), in: home, base: base)
    var names: [String] = []
    for i in data.indices {
      names.append(
        uniqueName(stem + "-\(i+1)") { assetStemTaken(homeAssets, $0) || names.contains($0 + ".png") } + ".png")
    }
    let body = cloudSessionBody(
      note, images: names, contexts: contexts, assets: homeAssets, fallbackTitle: DefaultTitle.resolve(topic))
    let markdown = home.appendingPathComponent(stem + ".md")
    var files = [markdown.lastPathComponent: sessionFingerprint(Data(body.utf8))]
    for (name, bytes) in zip(names, data) {
      try bytes.write(to: homeAssets.appendingPathComponent(name), options: .withoutOverwriting)
      files["assets/" + name] = sessionFingerprint(bytes)
    }
    try Data(body.utf8).write(to: markdown, options: .withoutOverwriting)
    files.merge(try writeContextAttachments(contexts, names: names, assets: homeAssets)) { a, _ in a }
    index.put(finished(markdown, body, names, files))
    writeSessionTag(markdown, lower)
  }
  private func uniqueStem(_ name: String, base: URL, home: URL? = nil) -> String {
    let used = Set(SessionIndex.shared.all.filter { $0.base == SessionIndex.key(base) }.compactMap(\.stem))
    let home = home ?? base
    return uniqueName(name) {
      used.contains($0) || fm.fileExists(atPath: base.appendingPathComponent("assets/" + $0 + "-1.png").path)
        || fm.fileExists(atPath: home.appendingPathComponent("assets/" + $0 + "-1.png").path)
        || fm.fileExists(atPath: self.trashURL(base).appendingPathComponent($0 + ".md").path)
    }
  }
  /// Starší obrázky `assets/<uuid>/N.png` se přejmenují, pokud je nikdo neupravil.
  private func migrateCombined(
    _ id: UUID, created: String?, topic: Topic, base: URL, endpoint: CloudEndpoint, owner: UUID
  ) -> SessionRecord? {
    let lower = id.uuidString.lowercased()
    guard let receipt = readReceipt(receiptFile(endpoint, owner: owner, base: base, id: id, kind: "combined")),
      let note = receipt.note
    else { return nil }
    let assets = base.appendingPathComponent("assets")
    let legacy = assets.appendingPathComponent(lower)
    let stem = uniqueStem(
      readableSessionName(
        note.title, created: parseServerDate(created) ?? Date(), fallback: DefaultTitle.resolve(topic)), base: base)
    var names: [String] = []
    var files: [String: String] = [:]
    for image in note.images {
      let old = legacy.appendingPathComponent("\(image.index).png")
      let hash = fileHash(old)
      let recorded = receipt.files?["\(image.index).png"]
      let renamed = stem + "-\(image.index).png"
      let target = assets.appendingPathComponent(renamed)
      if hash == nil
        || (hash == recorded && !fm.fileExists(atPath: target.path) && (try? fm.moveItem(at: old, to: target)) != nil)
      {
        names.append(renamed)
        files["assets/" + renamed] = recorded ?? ""
      } else {
        names.append(lower + "/\(image.index).png")
        files["assets/" + lower + "/\(image.index).png"] = recorded ?? hash
      }
    }
    if (try? fm.contentsOfDirectory(atPath: legacy.path))?.filter({ !$0.hasPrefix(".") }).isEmpty == true {
      try? fm.removeItem(at: legacy)
    }
    var record = cloudRecord(id, topic: topic, base: base, body: "", images: names, note: note)
    record.combined = true
    record.files = files
    record.updated = receipt.updated
    record.created = created
    record.digest = receipt.fingerprint
    record.shas = receipt.shas
    record.note = note
    record.stem = stem
    SessionIndex.shared.put(record)
    return record
  }
  /// Společný soubor se skládá ze všech aktivních relací; ručně upravený soubor se nepřepíše.
  @MainActor private func materializeCombined(
    _ items: [RemoteNoteList.Note], trashed: [RemoteNoteList.Note], topic: Topic, base: URL, endpoint: CloudEndpoint,
    token: String
  ) async throws {
    guard isCurrent(topic, token: token), let owner = topic.cloudOwnerID, let folderID = topic.cloudFolderID else {
      throw CloudFailure.invalid
    }
    let index = SessionIndex.shared
    let name = validCombinedFile(topic.combinedFile) ? topic.combinedFile : defaultCombinedFile
    var sections: [(SessionRecord, Int)] = []
    var refreshed = Set<String>()
    var relocated = Set<String>()
    var failure: Error?
    // Štítky bloku, který v souboru zůstává; nové patří až novému bloku.
    var blockTags: [String: [String]?] = [:]
    // Obrázky relace leží v assets/ vedle jejího společného souboru (kořen nebo podsložka).
    func assetsOf(_ r: SessionRecord) -> URL { home(r, base: base).appendingPathComponent("assets", isDirectory: true) }
    func present(_ r: SessionRecord) -> Bool {
      r.note != nil && !r.images.isEmpty
        && r.images.allSatisfy { fm.fileExists(atPath: assetsOf(r).appendingPathComponent($0).path) }
    }
    // Relace bez názvu: změna výchozího názvu přegeneruje její blok.
    func markFallback(_ r: inout SessionRecord) {
      let want =
        (r.note?.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? false)
        ? DefaultTitle.resolve(topic) : ""
      // Starší záznam s názvem jen dostane značku, bez přegenerování.
      if r.fallback != want {
        let silent = r.fallback == nil && want == ""
        r.fallback = want
        index.put(r)
        if !silent { refreshed.insert(r.id) }
      }
    }
    for (order, item) in items.enumerated() {
      var record = index.cloud(item.id, base: base)
      if let saved = record, saved.stem == nil { record = nil }
      if let saved = record, saved.trashed == true { record = restoreCombined(saved, base: base) }
      // Jiná podsložka na serveru: obrázky jdou k jejímu souboru, blok se přesune při zápisu.
      let want = container(item.subfolder, base: base)
      if var saved = record {
        saved.subfolder = item.subfolder
        saved.location = item.location_revision?.value ?? saved.location
        if topic.subfolders != nil, resolved(item.subfolder, base: base), !saved.file.isEmpty,
          SessionIndex.key(home(saved, base: base)) != SessionIndex.key(want)
        {
          if let moved = moveCombinedImages(saved, to: want, file: want.appendingPathComponent(name), base: base) {
            saved = moved
            relocated.insert(saved.id)
          }
        }
        if saved != record {
          index.put(saved)
          record = saved
        }
      }
      if var saved = record, let updated = item.updated_at, saved.updated == updated,
        item.revision == nil || item.revision?.value == saved.revision,
        renderUpToDate(saved.render, title: saved.title, combined: true), present(saved)
      {
        markFallback(&saved)
        sections.append((saved, order))
        continue
      }
      let fetched: (RemoteNote, RemoteNoteStamp?, String)
      do { fetched = try await fetchNote(item.id, endpoint: endpoint, token: token) } catch {
        // Nedostupná relace: známý blok zůstává beze změny, nová se přidá při dalším průchodu.
        guard isCurrent(topic, token: token), record?.note != nil || record == nil else { throw error }
        failure = failure ?? error
        if let saved = record { sections.append((saved, order)) }
        continue
      }
      let (note, stamp, digest) = fetched
      let created = stamp?.created_at ?? item.created_at
      if record == nil {
        record = migrateCombined(item.id, created: created, topic: topic, base: base, endpoint: endpoint, owner: owner)
      }
      if var saved = record, saved.digest == digest, Self.renderCurrent(saved, note, combined: true), present(saved) {
        saved.updated = stamp?.updated_at ?? item.updated_at
        saved.created = saved.created ?? created
        saved.revision = stamp?.revision?.value ?? saved.revision
        saved.render = cloudRenderVersion
        index.put(saved)
        markFallback(&saved)
        sections.append((saved, order))
        continue
      }
      let data: [Data]
      let contexts: [Int: [String: Data]]
      do {
        data = try await images(note, topic: topic, endpoint: endpoint, token: token)
        contexts = try await contextAttachments(note, topic: topic, endpoint: endpoint, token: token)
      } catch {
        guard isCurrent(topic, token: token), record?.note != nil || record == nil else { throw error }
        failure = failure ?? error
        if let saved = record { sections.append((saved, order)) }
        continue
      }
      guard try Topics.checkedDestination(topic.folder) == base, isCurrent(topic, token: token) else {
        throw CloudFailure.invalid
      }
      let assets = record.map(assetsOf) ?? want.appendingPathComponent("assets", isDirectory: true)
      try fm.createDirectory(at: assets, withIntermediateDirectories: true)
      let stem =
        record?.stem
        ?? uniqueStem(
          readableSessionName(
            note.title, created: parseServerDate(created) ?? Date(), fallback: DefaultTitle.resolve(topic)), base: base,
          home: want)
      var names = Array((record?.images ?? []).prefix(data.count))
      var files = record?.files ?? [:]
      for (i, bytes) in data.enumerated() {
        if i >= names.count {
          names.append(
            uniqueName(stem + "-\(i+1)") { assetStemTaken(assets, $0) || names.contains($0 + ".png") } + ".png")
        }
        let url = assets.appendingPathComponent(names[i])
        let existing = try? boundedData(url, max: 52_428_800)
        // Místně upravený obrázek zůstává; převzatý originál, ze kterého server vznikl, se nepřepisuje.
        let source =
          existing != nil && record?.shas?.indices.contains(i) == true && record?.shas?[i] == sessionFingerprint(bytes)
          && existing.map(sessionFingerprint) == files["assets/" + names[i]]
        if source { continue }
        if existing == nil || (existing != bytes && existing.map(sessionFingerprint) == files["assets/" + names[i]]) {
          try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
          try bytes.write(to: url, options: .atomic)
        }
        files["assets/" + names[i]] = sessionFingerprint(bytes)
      }
      // Přílohy kontextu i ve společném souboru; index relace nese jejich hashe.
      let sides = try writeContextAttachments(contexts, names: names, assets: assets, previous: record?.files ?? [:])
      files = files.filter {
        !$0.key.hasSuffix(".context.json") && !$0.key.hasSuffix(".har") && !$0.key.hasSuffix(".mp4")
      }.merging(sides) { a, _ in a }
      var next = cloudRecord(item.id, topic: topic, base: base, body: "", images: names, note: note)
      next.combined = true
      next.files = files.filter { names.contains(String($0.key.dropFirst(7))) || sides[$0.key] != nil }
      next.updated = stamp?.updated_at ?? item.updated_at
      next.created = record?.created ?? created
      // Nová relace patří do souboru své podsložky.
      next.digest = digest
      next.shas = data.map(sessionFingerprint)
      next.note = note
      next.stem = stem
      next.file = record?.file ?? SessionIndex.key(want.appendingPathComponent(name))
      next.revision = stamp?.revision?.value
      next.subfolder = item.subfolder
      next.location = item.location_revision?.value ?? record?.location
      // Metadata čtení patří bloku v souboru; nová se zapíšou až s novým blokem.
      next.render = cloudRenderVersion
      next.imageTemplate = record?.imageTemplate ?? note.image_template
      next.imageComments = record.map { $0.imageComments } ?? cloudImageComments(note, images: names)
      if let saved = record {
        blockTags[saved.id] = saved.tags
        next.start = saved.start
        next.length = saved.length
        next.hash = saved.hash
        next.heading = saved.heading
        next.footer = saved.footer
      }
      // Obsahově shodná relace (jen nové porovnání) se nebere jako změna.
      let same =
        record.map {
          $0.note.map { old in
            old.title == note.title && old.comment == note.comment && old.captions == note.captions
              && effectiveSessionTemplate(old.template) == effectiveSessionTemplate(note.template)
              && (!note.template.contains("{author}") || old.author == note.author)
              && old.comments == note.comments && old.comment_template == note.comment_template
              && old.image_template == note.image_template && old.issues == note.issues && old.tags == note.tags
          } ?? false && $0.render == cloudRenderVersion && $0.shas == next.shas
        } ?? false
      next.fallback = record?.fallback
      index.put(next)
      markFallback(&next)
      sections.append((next, order))
      if !same { refreshed.insert(next.id) }
    }
    // Relace mimo oba seznamy, kterou kontrola nesmazala ani nepřesunula (neznámý důvod 404, 404 bez obálky, limit kontrol): blok zůstává.
    let listed = Set((items + trashed).map { $0.id.uuidString.lowercased() })
    for record in index.cloudRecords(base: base, folder: folderID)
    where !listed.contains(record.id) && record.stem != nil && record.trashed != true && present(record) {
      sections.append((record, items.count + sections.count))
    }
    for item in trashed {
      guard var record = index.cloud(item.id, base: base), record.stem != nil, record.trashed != true else { continue }
      // Upravené obrázky zůstávají a blok také.
      if !trashCombined(&record, base: base) {
        notice(record)
        if present(record) { sections.append((record, items.count + sections.count)) }
      }
    }
    let dated = sections.map { parseServerDate($0.0.created) }
    let ordered =
      dated.allSatisfy({ $0 != nil })
      ? zip(sections, dated).sorted { ($0.1!, $0.0.1) < ($1.1!, $1.0.1) }.map(\.0) : sections.sorted { $0.1 < $1.1 }
    let marker = "\u{0}sessions\u{0}"
    // Název a popis složky jsou data ze serveru.
    let folderText = combinedFolderText(topic)
    var skeleton = renderCombinedTemplate(
      topic.combinedTemplate ?? defaultCombinedTemplate, folderName: folderText.0, folderDescription: folderText.1,
      sessions: marker)
    if !skeleton.contains(marker) { skeleton += marker }
    let split = (skeleton as NSString).range(of: marker)
    let header = (skeleton as NSString).substring(to: split.location)
    let footer = (skeleton as NSString).substring(from: NSMaxRange(split))
    // Jeden společný soubor na adresář: kořen vždy, podsložka s relacemi nebo s dřív zapsaným souborem.
    var groups: [String: (URL, [SessionRecord])] = [SessionIndex.key(base): (base, [])]
    for (record, _) in ordered {
      let dir = home(record, base: base)
      groups[SessionIndex.key(dir), default: (dir, [])].1.append(record)
    }
    for dir in (resolvedSubfolders[SessionIndex.key(base)] ?? [:]).values
    where groups[SessionIndex.key(dir)] == nil && index.generated(dir.appendingPathComponent(name)) != nil {
      groups[SessionIndex.key(dir)] = (dir, [])
    }
    guard try Topics.checkedDestination(topic.folder) == base, isCurrent(topic, token: token) else {
      throw CloudFailure.invalid
    }
    for (_, (dir, list)) in groups.sorted(by: { $0.key < $1.key }) {
      let assets = dir.appendingPathComponent("assets", isDirectory: true)
      var text = header
      var placed: [(SessionRecord, Int, String)] = []
      for (i, record) in list.enumerated() {
        if i > 0 { text += "\n\n---\n\n" }
        let body = cloudSessionBody(
          record.note!, images: record.images, contexts: diskContexts(record.images, assets: assets),
          fallbackTitle: DefaultTitle.resolve(topic))
        placed.append((record, (text as NSString).length, body))
        text += body
      }
      text += footer
      var target = dir.appendingPathComponent(name)
      let generated = Data(text.utf8)
      let existing = try? boundedData(target, max: markdownReadLimit)
      // Účtenka starší verze patří jen souboru v kořeni.
      let root = SessionIndex.key(dir) == SessionIndex.key(base)
      let baseline =
        index.generated(target)
        ?? (root
          ? readReceipt(receiptFile(endpoint, owner: owner, base: base, id: folderID, kind: "combined-file:" + name))?
            .fingerprint : nil)
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
      let mainKey = SessionIndex.key(target)
      let current = existing.flatMap { String(data: $0, encoding: .utf8) }.map { $0 as NSString }
      // Ručně vedený soubor, který už obsahuje všechny relace beze změny, nepotřebuje kopii _cloud.
      let covered =
        existing != generated && existing.map(sessionFingerprint) != baseline && current != nil && !placed.isEmpty
        && placed.allSatisfy { entry in
          entry.0.file == mainKey && !refreshed.contains(entry.0.id)
            && locateSession(entry.0, in: current!, avoid: []).map {
              sessionFingerprint(Data(current!.substring(with: $0.0).utf8)) == entry.0.hash
            } == true
        }
      if existing == generated || covered {
      } else if existing == nil || existing.map(sessionFingerprint) == baseline {
        try generated.write(to: target, options: .atomic)
      } else {
        target = try writeGeneratedCopy(
          generated, to: dir.appendingPathComponent((name as NSString).deletingPathExtension + "_cloud.md"))
      }
      index.batch {
        if !covered { index.setGenerated(target, sessionFingerprint(generated)) }
        for (record, start, body) in placed {
          // Bloky z ručně upraveného hlavního souboru se dál hlídají v něm a drží svou pozici.
          var next = record
          next.combined = true
          // Přesunutá relace vždy ukazuje tam, kam se její blok zapsal.
          if record.file == mainKey && (covered || SessionIndex.key(target) != mainKey)
            && !relocated.contains(record.id)
          {
            if let kept = blockTags[record.id] { next.tags = kept }
            index.put(next)
            continue
          }
          if let note = next.note {
            next.imageTemplate = note.image_template
            next.imageComments = cloudImageComments(note, images: next.images)
          }
          next.file = SessionIndex.key(target)
          next.start = start
          next.length = (body as NSString).length
          next.hash = sessionFingerprint(Data(body.utf8))
          next.heading = firstLine(body)
          next.footer = footer
          index.put(next)
        }
      }
      tagCombinedFile(target)
    }
    if let failure { throw failure }
  }
  /// Obrázky relace společného souboru se přesunou do assets/ jiného adresáře; obsazené názvy dostanou příponu.
  /// nil = některý přesun selhal: vše se vrátilo a blok zůstává ve svém adresáři (zkusí se při dalším průchodu).
  private func moveCombinedImages(_ record: SessionRecord, to target: URL, file: URL, base: URL) -> SessionRecord? {
    let source = home(record, base: base).appendingPathComponent("assets")
    let assets = target.appendingPathComponent("assets")
    var next = record
    var renamed: [String: String] = [:]
    var moved: [(URL, URL)] = []
    try? fm.createDirectory(at: assets, withIntermediateDirectories: true)
    for image in record.images
    where !image.contains("/") && fm.fileExists(atPath: source.appendingPathComponent(image).path) {
      let stem = (image as NSString).deletingPathExtension
      let ext = (image as NSString).pathExtension
      let name =
        mergedName(stem) { candidate in
          [ext, "context.json", "har", "mp4", "frames"].contains {
            fm.fileExists(atPath: assets.appendingPathComponent(candidate + "." + $0).path)
          }
        } + "." + ext
      // Obrázek s kontextem a videem jde jako celek; selhání vrátí všechny přesuny relace a relace zůstane, kde byla (M11).
      let pairs = Array(
        zip(
          [source.appendingPathComponent(image)] + assetContextFiles(source, image) + assetVideoFiles(source, image),
          [assets.appendingPathComponent(name)] + assetContextFiles(assets, name) + assetVideoFiles(assets, name)))
      guard moveAll(pairs, "combined image move") else {
        moveBack(moved)
        return nil
      }
      moved += pairs.filter { fm.fileExists(atPath: $0.1.path) }
      if name != image { renamed[image] = name }
    }
    next.images = next.images.map { renamed[$0] ?? $0 }
    next.notes = Dictionary(next.notes.map { (renamed[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
    next.imageComments = next.imageComments.map {
      Dictionary($0.map { (renamed[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
    }
    for (old, new) in renamed {
      let o = (old as NSString).deletingPathExtension
      let n = (new as NSString).deletingPathExtension
      for (from, to) in [
        (old, new), (o + ".context.json", n + ".context.json"), (o + ".har", n + ".har"), (o + ".mp4", n + ".mp4"),
      ] { if let hash = next.files.removeValue(forKey: "assets/" + from) { next.files["assets/" + to] = hash } }
    }
    // Blok zatím v novém souboru není; zapíše se při skládání.
    next.file = SessionIndex.key(file)
    next.start = 0
    next.length = 0
    next.hash = ""
    return next
  }
  /// Otisky obrázků, které server u stažené relace má.
  func serverImages(for target: PreviousSessionTarget, topic: Topic) -> (UUID, [String])? {
    guard let id = target.session.flatMap({ UUID(uuidString: $0) }) ?? cloudSessionID(target.original),
      let owner = topic.cloudOwnerID, let origin = topic.cloudOrigin, let endpoint = CloudEndpoint(origin),
      !topic.folder.isEmpty, let base = try? Topics.checkedDestination(topic.folder)
    else { return nil }
    // Relace známá indexu se nikdy nedoplňuje, pokud je v koši nebo smazaná z disku; stará účtenka to nepřebije.
    if let record = SessionIndex.shared.cloud(id, base: base) {
      return record.trashed != true && record.askDelete != true && record.missingSince == nil
        ? record.shas.map { (id, $0) } : nil
    }
    let parent = URL(fileURLWithPath: target.path).deletingLastPathComponent()
    if let separate = readReceipt(receiptFile(endpoint, owner: owner, base: base, id: id)),
      separate.name == parent.lastPathComponent, let shas = separate.shas
    {
      return (id, shas)
    }
    if let combined = readReceipt(receiptFile(endpoint, owner: owner, base: base, id: id, kind: "combined")),
      let shas = combined.shas
    {
      return (id, shas)
    }
    return nil
  }
  private func receiptFile(_ endpoint: CloudEndpoint, owner: UUID, base: URL, id: UUID, kind: String = "") -> URL {
    file.deletingLastPathComponent().appendingPathComponent("Cloud Downloads").appendingPathComponent(
      sessionFingerprint(Data((endpoint.url.absoluteString + owner.uuidString + base.path + id.uuidString + kind).utf8))
    )
  }
  private func readReceipt(_ url: URL) -> DownloadReceipt? {
    guard let data = try? boundedData(url, max: markdownReadLimit) else { return nil }
    if let receipt = try? JSONDecoder().decode(DownloadReceipt.self, from: data) { return receipt }
    guard let text = String(data: data, encoding: .utf8), let split = text.firstIndex(of: "\n") else { return nil }
    return DownloadReceipt(fingerprint: String(text[..<split]), name: String(text[text.index(after: split)...]))
  }
  /// Vykreslení je aktuální; relace bez štítků z verze 4 vypadá stejně a obrázky se znovu nestahují.
  static func renderCurrent(_ record: SessionRecord, _ note: RemoteNote, combined: Bool) -> Bool {
    // Issue s [ ] \ v názvu nebo štítku se vykreslí znovu (verze 6); bez nich zůstane starší vykreslení.
    let plainIssues =
      combined || (note.issues ?? []).allSatisfy { issueLabelSameAsV5($0.label) && titleSameAsV5($0.title ?? "") }
    guard plainIssues else { return record.render == cloudRenderVersion }
    return renderUpToDate(record.render, title: record.title, combined: combined)
      || (record.render == 4 && note.tags == nil && (combined || titleSameAsV5(record.title)))
  }
  private func fetchNote(_ id: UUID, endpoint: CloudEndpoint, token: String) async throws -> (
    RemoteNote, RemoteNoteStamp?, String
  ) {
    let path = "/api/v1/sessions/" + id.uuidString.lowercased()
    let data = try await request(endpoint, path, token, CloudTransport.jsonLimit)
    var note = try JSONDecoder().decode(FolderEnvelope<RemoteNote>.self, from: data).data
    if note.comments?.isEmpty == true { note.comments = nil }
    if note.issues?.isEmpty == true { note.issues = nil }
    if note.tags?.isEmpty == true { note.tags = nil }
    note = Self.normalizedAttachments(note, path: path)
    let stamp = (try? JSONDecoder().decode(FolderEnvelope<RemoteNoteStamp>.self, from: data))?.data
    guard note.id == id, (1...30).contains(note.images.count), note.captions.count == note.images.count,
      note.images.enumerated().allSatisfy({
        $0.element.index == $0.offset + 1 && $0.element.path == path + "/images/\($0.offset+1)"
      })
    else { throw CloudFailure.invalid }
    return (
      note, stamp, SHA256.hash(data: try JSONEncoder.sorted.encode(note)).map { String(format: "%02x", $0) }.joined()
    )
  }
  private func isCurrent(_ topic: Topic, token: String) -> Bool {
    currentConnection()?.token == token && account?.0 == currentConnection()?.ownerID && account?.1 == topic.cloudOrigin
      && records.contains(where: {
        matches($0, topic) && $0.folder == topic.folder && $0.unavailable != true && $0.remoteDeleted != true
      })
  }
  /// Platné přílohy kontextu a videa; neznámé nebo nesedící záznamy se zahodí, prázdný seznam je nil.
  static func normalizedAttachments(_ source: RemoteNote, path: String) -> RemoteNote {
    var note = source
    note.images = note.images.map { image in
      var copy = image
      let valid = (image.attachments ?? []).filter {
        CloudAttachment.validKind($0.kind)
          && (1...CloudAttachment(index: 1, kind: $0.kind, bytes: 0, sha256: "").sizeLimit).contains($0.bytes)
          && $0.sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
          && $0.path == path + "/attachments/\(image.index)/\($0.kind)"
      }
      copy.attachments =
        valid.isEmpty
        ? nil
        : Array(Dictionary(valid.map { ($0.kind, $0) }, uniquingKeysWith: { a, _ in a }).values).sorted {
          $0.kind < $1.kind
        }
      return copy
    }
    return note
  }
  /// Stáhne přílohy kontextu a ověří velikost a hash; výsledek je index snímku → druh → data.
  @MainActor private func contextAttachments(_ note: RemoteNote, topic: Topic, endpoint: CloudEndpoint, token: String)
    async throws -> [Int: [String: Data]]
  {
    var result: [Int: [String: Data]] = [:]
    for image in note.images {
      for item in image.attachments ?? [] {
        guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
        // Chybějící nebo poškozená příloha neblokuje stažení relace; dočasná chyba ho zopakuje později.
        let data: Data
        do {
          data = try await request(
            endpoint, item.path, token, CloudAttachment(index: 1, kind: item.kind, bytes: 0, sha256: "").sizeLimit + 1)
        }  // Přílohu bez náhrady přeskočí jen ověřená 404 z API; holá 404 je přechodná a stažení relace se zopakuje.
        catch let failure as CloudFailure where failure.isConfirmedNotFound { continue }
        guard data.count == item.bytes, sessionFingerprint(data) == item.sha256 else { continue }
        result[image.index, default: [:]][item.kind] = data
      }
      // Metadata videa jako video.json do složky snímků (časy z media).
      if result[image.index]?["video"] != nil,
        let json = remoteVideoInfo(image.attachments ?? [], downloaded: Set(result[image.index]?.keys.map { $0 } ?? []))
          .flatMap({ try? JSONEncoder().encode($0) })
      {
        result[image.index]?["video.json"] = json
      } else {
        result[image.index]?["video"] = nil
      }
      // Video na serveru je, jen se teď nestáhlo: místní kopie zůstane a Markdown na ni dál odkazuje.
      if result[image.index]?["video"] == nil, (image.attachments ?? []).contains(where: { $0.kind == "video" }) {
        result[image.index, default: [:]]["video.keep"] = Data()
        if let json = remoteVideoInfo(image.attachments ?? [], downloaded: []).flatMap({ try? JSONEncoder().encode($0) }
        ) {
          result[image.index]?["video.json"] = json
        }
      }
    }
    return result
  }
  /// Zapíše přílohy vedle obrázků v assets/ (`<název>.context.json`, `<název>.har`) a vrátí jejich hashe pro index relace.
  func writeContextAttachments(
    _ contexts: [Int: [String: Data]], names: [String], assets: URL, prefix: String = "assets/",
    previous: [String: String] = [:]
  ) throws -> [String: String] {
    var files: [String: String] = [:]
    for (position, name) in names.enumerated() {
      for (kind, target) in zip(["context", "har"], assetContextFiles(assets, name)) {
        let key = prefix + target.lastPathComponent
        if let data = contexts[position + 1]?[kind] {
          if fileHash(target) != sessionFingerprint(data) {
            // Soubor vzniká rovnou jako 0600 a přejmenuje se na místo.
            let temporary = assets.appendingPathComponent(".\(UUID().uuidString).tmp")
            guard fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
              throw CloudFailure.invalid
            }
            guard rename(temporary.path, target.path) == 0 else {
              try? fm.removeItem(at: temporary)
              throw CloudFailure.invalid
            }
          } else {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
          }
          files[key] = sessionFingerprint(data)
          // Smazat jen přílohu staženou dřív z cloudu; místní soubor zůstává.
        } else if previous[key] != nil, fm.fileExists(atPath: target.path) {
          try fm.removeItem(at: target)
        }
      }
      // Video: `<název>.mp4` a `<název>.frames/` (N.png + video.json) vedle posteru.
      let video = assetVideoFiles(assets, name)
      let key = prefix + video[0].lastPathComponent
      // Místně změněné MP4 (jiný hash než při posledním stažení) se nepřepíše ani nesmaže.
      let edited = fm.fileExists(atPath: video[0].path) && fileHash(video[0]) != previous[key]
      // Cizí MP4 bez záznamu v indexu se nepřebírá (sync ho nikdy nepřepíše ani nesmaže).
      if edited {
        if let hash = previous[key] { files[key] = hash }
      } else if let mp4 = contexts[position + 1]?["video"], let json = contexts[position + 1]?["video.json"],
        let info = try? JSONDecoder().decode(VideoInfo.self, from: json)
      {
        if fileHash(video[0]) != sessionFingerprint(mp4) { try replaceFile(video[0], with: mp4, in: assets) }
        // Snímky se porovnají i obsahem; stejný čas a název neznamená stejný obrázek.
        let current = info.frames.allSatisfy { frame in
          (try? Data(contentsOf: video[1].appendingPathComponent(frame.file)))
            == contexts[position + 1]?["frame-" + frame.file.replacingOccurrences(of: ".png", with: "")]
        }
        if (try? Data(contentsOf: video[1].appendingPathComponent("video.json"))) != json || !current {
          let staging = assets.appendingPathComponent(".\(UUID().uuidString).frames", isDirectory: true)
          try fm.createDirectory(
            at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
          do {
            for frame in info.frames {
              guard let data = contexts[position + 1]?["frame-" + frame.file.replacingOccurrences(of: ".png", with: "")]
              else { continue }
              guard
                fm.createFile(
                  atPath: staging.appendingPathComponent(frame.file).path, contents: data,
                  attributes: [.posixPermissions: 0o600])
              else { throw CloudFailure.invalid }
            }
            guard
              fm.createFile(
                atPath: staging.appendingPathComponent("video.json").path, contents: json,
                attributes: [.posixPermissions: 0o600])
            else { throw CloudFailure.invalid }
            try? fm.removeItem(at: video[1])
            try fm.moveItem(at: staging, to: video[1])
          } catch {
            try? fm.removeItem(at: staging)
            throw error
          }
        }
        files[key] = sessionFingerprint(mp4)
      } else if let hash = previous[key] {
        if contexts[position + 1]?["video.keep"] != nil {
          if fm.fileExists(atPath: video[0].path) { files[key] = hash }
        } else {
          for url in video { try? fm.removeItem(at: url) }
        }
      }
    }
    return files
  }
  /// Soubor vzniká rovnou jako 0600 a přejmenuje se na místo.
  private func replaceFile(_ target: URL, with data: Data, in assets: URL) throws {
    let temporary = assets.appendingPathComponent(".\(UUID().uuidString).tmp")
    guard fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
      throw CloudFailure.invalid
    }
    guard rename(temporary.path, target.path) == 0 else {
      try? fm.removeItem(at: temporary)
      throw CloudFailure.invalid
    }
  }
  @MainActor private func images(_ note: RemoteNote, topic: Topic, endpoint: CloudEndpoint, token: String) async throws
    -> [Data]
  {
    var total = 0
    var result: [Data] = []
    for image in note.images {
      guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
      let data = try await request(endpoint, image.path, token, CloudTransport.imageLimit)
      total += data.count
      guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
      guard total <= 100_000_000, data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
        throw CloudFailure.invalid
      }
      result.append(data)
    }
    return result
  }
}

// MARK: - Podsložky
private struct SubfolderEnvelope: Decodable {
  let data: Created
  struct Created: Decodable {
    let id: UUID
    let parent_id: UUID?
    let name: String
    let revision: FlexibleString
    let subfolders_revision: FlexibleString?
  }
}
private struct MoveResult: Decodable { let data: Location }
private struct Location: Decodable {
  let subfolder_id: UUID?
  let location_revision: FlexibleString
}
private struct LocationConflict: Decodable { let current: Location }

extension CloudFolders {
  /// Adresář relací podsložky z posledního průchodu; neznámá podsložka je kořen složky.
  func container(_ subfolder: String?, base: URL) -> URL {
    guard let subfolder, let id = UUID(uuidString: subfolder) else { return base }
    return resolvedSubfolders[SessionIndex.key(base)]?[id] ?? base
  }
  /// Kořen nebo podsložka, která má v tomto průchodu adresář; jinak se umístění nemění.
  private func resolved(_ subfolder: String?, base: URL) -> Bool {
    subfolder.flatMap(UUID.init(uuidString:)).map { resolvedSubfolders[SessionIndex.key(base)]?[$0] != nil } ?? true
  }
  /// Podsložka podle adresáře: nil = kořen, .some(nil) neexistuje; neznámý adresář je nil.
  private func subfolder(at directory: URL, base: URL) -> String?? {
    let key = SessionIndex.key(directory)
    if key == SessionIndex.key(base) { return .some(nil) }
    // Podle identity adresáře; cesta se může lišit velikostí písmen.
    let identity = itemIdentity(directory)
    return (resolvedSubfolders[SessionIndex.key(base)] ?? [:]).first {
      SessionIndex.key($0.value) == key || (identity != nil && itemIdentity($0.value) == identity)
    }.map { .some($0.key.uuidString.lowercased()) }
  }
  /// Skutečný název položky na disku (výchozí svazek nerozlišuje velikost písmen v cestě).
  private func diskName(_ url: URL) -> String {
    let identity = itemIdentity(url)
    return ((try? fm.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []).first {
      itemIdentity(url.deletingLastPathComponent().appendingPathComponent($0)) == identity
    } ?? url.lastPathComponent
  }
  /// Adresář, ve kterém relace leží: Markdown ploché relace, jinak nadřazený adresář starší podsložky.
  private func home(_ record: SessionRecord, base: URL) -> URL {
    record.file.isEmpty
      ? base
      : isRoot(record, base) || record.stem != nil
        ? URL(fileURLWithPath: record.file).deletingLastPathComponent() : record.directory.deletingLastPathComponent()
  }
  /// Adresář s assets/ ploché relace: vedle Markdownu; Markdown přesunutý dřív bez obrázků je má v kořeni.
  private func imageHome(_ record: SessionRecord, base: URL) -> URL {
    let home = home(record, base: base)
    guard record.stem == nil, let first = record.images.first, !first.contains("/"),
      !fm.fileExists(atPath: home.appendingPathComponent("assets/" + first).path),
      fm.fileExists(atPath: base.appendingPathComponent("assets/" + first).path)
    else { return home }
    return base
  }
  /// Adresáře podsložek do hloubky 2 podle identity.
  private func subfolderDirectories(_ base: URL) -> [String: URL] {
    var result: [String: URL] = [:]
    func children(_ url: URL) -> [URL] {
      ((try? fm.contentsOfDirectory(
        at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? [])
        .filter {
          let v = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
          return v?.isDirectory == true && v?.isSymbolicLink != true && $0.lastPathComponent != "assets"
        }
    }
    for top in children(base).prefix(5000) {
      if let id = itemIdentity(top) { result[id] = top }
      for child in children(top).prefix(5000) { if let id = itemIdentity(child) { result[id] = child } }
    }
    return result
  }
  /// Strom ze serveru na disku: adresář podle ID a identity, přejmenování a přesun atomicky, nové se vytvoří.
  /// Cizí adresář se stejným názvem se nikdy neslučuje, podsložka dostane příponu. Vrací adresáře smazaných podsložek.
  @discardableResult func applySubfolders(_ topic: Topic, base: URL) -> [(UUID, URL)] {
    let index = SessionIndex.shared
    let links = index.subfolderLinks(base: base)
    let key = SessionIndex.key(base)
    // Starší server strom neposílá: zůstává poslední známé mapování.
    guard let list = topic.subfolders else {
      resolvedSubfolders[key] = links.compactMapValues {
        fm.fileExists(atPath: $0.path) ? URL(fileURLWithPath: $0.path, isDirectory: true) : nil
      }
      return []
    }
    var resolved: [UUID: URL] = [:]
    var claimed = Set<String>()
    var scanned: [String: URL]?
    func locate(_ link: SubfolderLink) -> URL? {
      guard let inode = link.inode else { return nil }
      let url = URL(fileURLWithPath: link.path, isDirectory: true)
      if itemIdentity(url) == inode { return url }
      if scanned == nil { scanned = subfolderDirectories(base) }
      return scanned?[inode].flatMap { itemIdentity($0) == inode ? $0 : nil }
    }
    for (item, _) in orderedSubfolders(list) {
      guard let parent = item.parent.map({ resolved[$0] }) ?? base else { continue }
      // Mapování se čte znovu: přejmenování rodiče posunulo cesty dětí.
      let current = index.subfolderLinks(base: base)[item.id].flatMap(locate).flatMap {
        claimed.contains(itemIdentity($0) ?? "") ? nil : $0
      }
      let identity = current.flatMap(itemIdentity)
      // Volný název v rodiči; obsazený jiným adresářem dostane příponu.
      let name = uniqueName(item.name) { candidate in
        let url = parent.appendingPathComponent(candidate)
        guard fm.fileExists(atPath: url.path) else { return false }
        return identity == nil || itemIdentity(url) != identity
      }
      var target = parent.appendingPathComponent(name, isDirectory: true)
      if let current {
        let old = SessionIndex.key(current)
        if old != SessionIndex.key(target) || diskName(current) != name {
          if rename(current.path, target.path) == 0 {
            index.movePaths(from: old, to: SessionIndex.key(target))
            scanned = nil
          } else {
            target = current
          }
        }
      } else {
        guard (try? fm.createDirectory(at: target, withIntermediateDirectories: false)) != nil else { continue }
      }
      resolved[item.id] = target
      if let id = itemIdentity(target) { claimed.insert(id) }
      index.setSubfolderLink(
        base: base, item.id, SubfolderLink(path: SessionIndex.key(target), inode: itemIdentity(target)))
    }
    // Na serveru smazané podsložky: mapování zmizí, prázdný adresář se uklidí po zpracování koše.
    var orphans: [(UUID, URL)] = []
    let alive = Set(list.map(\.id))
    for (id, link) in links where !alive.contains(id) {
      if let url = locate(link), !claimed.contains(itemIdentity(url) ?? "") {
        orphans.append((id, url))
      } else {
        index.setSubfolderLink(base: base, id, nil)
      }
    }
    resolvedSubfolders[key] = resolved
    return orphans.sorted { $0.1.path.count > $1.1.path.count }
  }
  /// Adresář smazané podsložky zmizí, jen když v něm nic nezůstalo; jinak zůstane jako obyčejný adresář.
  private func removeOrphans(_ orphans: [(UUID, URL)], base: URL) {
    for (id, url) in orphans {
      SessionIndex.shared.setSubfolderLink(base: base, id, nil)
      guard fm.fileExists(atPath: url.path) else { continue }
      let files =
        (fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])?
        .allObjects as? [URL] ?? []).filter {
          (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        }
      // Vygenerovaný společný soubor beze změny se počítá jako prázdno.
      if files.allSatisfy({
        SessionIndex.shared.generated($0) != nil && SessionIndex.shared.generated($0) == fileHash($0)
      }) {
        try? recycle(url)
      } else {
        let text = LF("Podsložka %@ už v cloudu není. Místní soubory v ní zůstaly.", url.lastPathComponent)
        if !messages.contains(text) { say(text) }
      }
    }
  }
  /// Přesune relaci do jiného adresáře: Markdown, obrázky s videem a kontextem; obsazené názvy dostanou příponu.
  /// `from` je adresář, kde leží její obrázky (u přesunu z Finderu se Markdown už přesunul sám).
  private func relocate(_ record: SessionRecord, from: URL, to target: URL, base: URL) -> SessionRecord? {
    guard record.trashed != true, record.stem == nil else { return nil }
    let index = SessionIndex.shared
    guard bestEffort("relocate directory", { try fm.createDirectory(at: target, withIntermediateDirectories: true) })
    else { return nil }
    if !isRoot(record, base) {
      // Starší adresář relace se přesune celý.
      let directory = record.directory
      let markdown = URL(fileURLWithPath: record.file).lastPathComponent
      guard fm.fileExists(atPath: directory.path) else { return nil }
      if SessionIndex.key(directory.deletingLastPathComponent()) == SessionIndex.key(target) { return record }
      let destination = target.appendingPathComponent(
        mergedName(directory.lastPathComponent) { fm.fileExists(atPath: target.appendingPathComponent($0).path) },
        isDirectory: true)
      guard bestEffort("relocate session directory move", { try fm.moveItem(at: directory, to: destination) }) else {
        return nil
      }
      var next = record
      next.file = SessionIndex.key(destination.appendingPathComponent(markdown))
      next.inode = itemIdentity(destination)
      index.put(next)
      return next
    }
    var next = record
    var markdown = URL(fileURLWithPath: record.file)
    guard fm.fileExists(atPath: markdown.path) else { return nil }
    if SessionIndex.key(markdown.deletingLastPathComponent()) != SessionIndex.key(target) {
      let stem = markdown.deletingPathExtension().lastPathComponent
      let destination = target.appendingPathComponent(
        mergedName(stem) { fm.fileExists(atPath: target.appendingPathComponent($0 + ".md").path) } + ".md")
      guard bestEffort("relocate session move", { try fm.moveItem(at: markdown, to: destination) }) else { return nil }
      if let hash = next.files.removeValue(forKey: markdown.lastPathComponent) {
        next.files[destination.lastPathComponent] = hash
      }
      markdown = destination
      next.file = SessionIndex.key(destination)
    }
    var renamed: [String: String] = [:]
    if SessionIndex.key(from) != SessionIndex.key(target) {
      let sourceAssets = from.appendingPathComponent("assets")
      let targetAssets = target.appendingPathComponent("assets")
      let own = Set(ownImages(record, container: from))
      for image in record.images where fm.fileExists(atPath: sourceAssets.appendingPathComponent(image).path) {
        let stem = (image as NSString).deletingPathExtension
        let ext = (image as NSString).pathExtension
        let name =
          mergedName(stem) { candidate in
            [ext, "context.json", "har", "mp4", "frames"].contains {
              fm.fileExists(atPath: targetAssets.appendingPathComponent(candidate + "." + $0).path)
            }
          } + "." + ext
        let sources =
          [sourceAssets.appendingPathComponent(image)] + assetContextFiles(sourceAssets, image)
          + assetVideoFiles(sourceAssets, image)
        let targets =
          [targetAssets.appendingPathComponent(name)] + assetContextFiles(targetAssets, name)
          + assetVideoFiles(targetAssets, name)
        // Nepřesunutý obrázek zůstane pod svým názvem; nový název dostane jen ten, který na cíl opravdu došel.
        bestEffort("relocate assets directory") {
          try fm.createDirectory(at: targetAssets, withIntermediateDirectories: true)
        }
        // Každý soubor zvlášť jako dřív; o názvu rozhoduje obrázek (první zdroj).
        var placed = false
        for (n, (source, destination)) in zip(sources, targets).enumerated() where fm.fileExists(atPath: source.path) {
          let ok = bestEffort(
            "relocate image move",
            {
              if own.contains(image) {
                try fm.moveItem(at: source, to: destination)
              } else {
                try fm.copyItem(at: source, to: destination)
              }
            })
          // Nepřesunutý obrázek: soubory vedle něj zůstanou u něj (pod novým názvem by zůstaly bez vazby).
          if n == 0 {
            placed = ok
            if !ok { break }
          }
        }
        if placed && name != image { renamed[image] = name }
      }
    }
    if !renamed.isEmpty {
      // Obsazený název: záznam i odkazy v Markdownu ukazují na přejmenovaný obrázek.
      next.images = next.images.map { renamed[$0] ?? $0 }
      next.notes = Dictionary(next.notes.map { (renamed[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
      next.imageComments = next.imageComments.map {
        Dictionary($0.map { (renamed[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
      }
      for (old, new) in renamed {
        let o = (old as NSString).deletingPathExtension
        let n = (new as NSString).deletingPathExtension
        for (from, to) in [
          (old, new), (o + ".context.json", n + ".context.json"), (o + ".har", n + ".har"), (o + ".mp4", n + ".mp4"),
        ] { if let hash = next.files.removeValue(forKey: "assets/" + from) { next.files["assets/" + to] = hash } }
      }
      if let text = (try? boundedData(markdown, max: markdownReadLimit)).flatMap({ String(data: $0, encoding: .utf8) })
      {
        let key = markdown.lastPathComponent
        let pristine = fileHash(markdown) == next.files[key]
        let output = rewriteImageLinks(text, order: record.images, rename: renamed)
        if output != text,
          bestEffort("relocated image links write", { try Data(output.utf8).write(to: markdown, options: .atomic) })
        {
          if pristine {
            next.files[key] = sessionFingerprint(Data(output.utf8))
            next.length = (output as NSString).length
            next.hash = sessionFingerprint(Data(output.utf8))
            next.heading = firstLine(output)
          }
        }
      }
    }
    index.put(next)
    writeSessionTag(markdown, record.id)
    return next
  }
  /// Relace přesunutá ve Finderu: známá podsložka jde na server, jinak se vrátí na místo podle cloudu.
  @MainActor private func applyLocalMoves(
    _ moves: [(SessionRecord, URL)], topic: Topic, base: URL, active: inout [RemoteNoteList.Note],
    endpoint: CloudEndpoint, token: String
  ) async throws {
    let index = SessionIndex.shared
    func back(_ record: SessionRecord, _ message: String?) {
      let expected = container(record.subfolder, base: base)
      _ = relocate(record, from: expected, to: expected, base: base)
      if let message, !messages.contains(message) { say(message) }
    }
    func patch(_ id: String, _ subfolder: UUID?, _ revision: String) {
      if let i = active.firstIndex(where: { $0.id.uuidString.lowercased() == id }) {
        active[i].subfolder_id = subfolder
        active[i].location_revision = FlexibleString(revision)
      }
    }
    for (record, actual) in moves {
      let expected = container(record.subfolder, base: base)
      let root = SessionIndex.key(base)
      let inside = SessionIndex.key(actual)
      let relative = inside.hasPrefix(root + "/") ? String(inside.dropFirst(root.count + 1)) : actual.lastPathComponent
      guard let target = subfolder(at: actual, base: base) else {
        back(record, LF("Adresář %@ není podsložka v cloudu. Vytvoř ji v aplikaci nebo na webu.", relative))
        continue
      }
      // Cizí relaci v týmové složce přesouvá jen autor nebo správce.
      let listed = active.first { $0.id.uuidString.lowercased() == record.id }
      let author = listed?.author?.id?.uuidString.lowercased() ?? record.authorID
      // Bez známé revize umístění (první průchod po upgradu serveru) vyhrává server, když relaci mezitím přesunul.
      if record.location == nil, let listed, listed.subfolder != record.subfolder {
        var moved = record
        moved.subfolder = listed.subfolder
        moved.location = listed.location_revision?.value
        index.put(moved)
        _ = relocate(moved, from: expected, to: container(moved.subfolder, base: base), base: base)
        continue
      }
      guard topic.canManageCloudFolder || (account != nil && author == account?.0.uuidString.lowercased()) else {
        back(
          record,
          LF("Relaci „%@“ v týmové složce smí přesunout jen autor nebo správce. Vrátil jsem ji na místo.", record.title)
        )
        continue
      }
      let revision =
        record.location ?? active.first { $0.id.uuidString.lowercased() == record.id }?.location_revision?.value ?? "0"
      let body = try JSONSerialization.data(withJSONObject: [
        "subfolder_id": target.map { $0 as Any } ?? NSNull(), "location_revision": revision,
      ])
      do {
        let data = try await send(endpoint, "/api/v1/sessions/" + record.id + "/move", "POST", token, body)
        guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
        let result = try JSONDecoder().decode(MoveResult.self, from: data).data
        guard var next = relocate(record, from: expected, to: actual, base: base) else { continue }
        next.subfolder = result.subfolder_id?.uuidString.lowercased()
        next.location = result.location_revision.value
        index.put(next)
        patch(record.id, result.subfolder_id, result.location_revision.value)
      } catch let failure as CloudFailure where failure.status == 409 && failure.code == .locationConflict {
        guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
        // Server vyhrává: relace jde tam, kde ji má cloud.
        guard
          let current = failure.details.flatMap({ try? JSONDecoder().decode(LocationConflict.self, from: $0) })?.current
        else {
          back(record, nil)
          continue
        }
        var moved = record
        moved.subfolder = current.subfolder_id?.uuidString.lowercased()
        moved.location = current.location_revision.value
        index.put(moved)
        _ = relocate(moved, from: expected, to: container(moved.subfolder, base: base), base: base)
        patch(record.id, current.subfolder_id, current.location_revision.value)
        let text = LF("Relaci „%@“ mezitím přesunul někdo jiný. Je tam, kde ji má cloud.", record.title)
        if !messages.contains(text) { say(text) }
      } catch let failure as CloudFailure where failure.status == 409 && failure.code == .sessionTrashed {
        continue
      } catch let failure as CloudFailure where failure.isRoleForbidden {
        back(
          record,
          LF("Relaci „%@“ v týmové složce smí přesunout jen autor nebo správce. Vrátil jsem ji na místo.", record.title)
        )
      }  // Holá 404 (proxy, nasazení) spadne do přechodné chyby níž.
      catch let failure as CloudFailure where [400, 409].contains(failure.status) || failure.isConfirmedNotFound {
        back(record, LF("Relaci „%@“ nešlo v cloudu přesunout. Vrátil jsem ji na místo.", record.title))
      } catch {
        guard isCurrent(topic, token: token) else { throw error }
        // Přechodná chyba: soubory zůstávají, přesun se zkusí v dalším průchodu.
        localMoves.insert(record.id)
      }
    }
  }
  /// Nová podsložka cloudové složky: nejdřív server (vlastní ID kvůli opakování), pak adresář na disku.
  @MainActor func createSubfolder(_ topic: Topic, name raw: String, parent: UUID?, id: UUID = UUID()) async throws
    -> CloudSubfolder
  {
    let name = cleanSubfolderName(raw)
    guard validSubfolderName(name) else { throw Self.invalidSubfolderName }
    guard let c = currentConnection(), let endpoint = CloudEndpoint(c.endpoint), let folder = topic.cloudFolderID,
      topic.cloudOrigin == c.endpoint
    else { throw CloudFailure.invalid }
    activate(c)
    guard let record = records.first(where: { matches($0, topic) && $0.unavailable != true }) else {
      throw CloudFailure.invalid
    }
    guard record.topic.canManageCloudFolder else { throw Self.subfolderForbidden }
    var body: [String: Any] = ["id": id.uuidString.lowercased(), "name": name]
    if let parent { body["parent_id"] = parent.uuidString.lowercased() }
    let data: Data
    do {
      data = try await send(
        endpoint, "/api/v1/folders/" + folder.uuidString.lowercased() + "/subfolders", "POST", c.token,
        try JSONSerialization.data(withJSONObject: body))
    } catch let failure as CloudFailure {
      if failure.has(.parentNotFound, .subfolderConflict) { await refresh(c) }
      throw Self.friendlySubfolder(failure)
    }
    let created = try JSONDecoder().decode(SubfolderEnvelope.self, from: data).data
    guard currentConnection()?.token == c.token, created.id == id, created.parent_id == parent,
      let i = records.firstIndex(where: { matches($0, topic) })
    else { throw CloudFailure.invalid }
    let value = CloudSubfolder(id: id, parent: parent, name: created.name, revision: created.revision.value)
    var updated = records
    var tree = updated[i].subfolders ?? []
    tree.removeAll { $0.id == id }
    tree.append(value)
    updated[i].subfolders = validSubfolderTree(tree)
    updated[i].subfoldersRevision = created.subfolders_revision?.value ?? updated[i].subfoldersRevision
    try persist(updated)
    // Adresář vzniká až po potvrzení serveru a mapuje se podle identity.
    if !updated[i].folder.isEmpty, let base = try? Topics.checkedDestination(updated[i].folder),
      fm.fileExists(atPath: base.path)
    {
      applySubfolders(updated[i].topic, base: base)
    }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    return value
  }
  /// Adresář podsložky na tomto Macu (mapování podle identity), nebo nil.
  func subfolderDirectory(_ topic: Topic, _ id: UUID) -> URL? {
    guard !topic.folder.isEmpty, let base = try? Topics.checkedDestination(topic.folder) else { return nil }
    if let url = resolvedSubfolders[SessionIndex.key(base)]?[id], fm.fileExists(atPath: url.path) { return url }
    return SessionIndex.shared.subfolderLinks(base: base)[id].flatMap {
      fm.fileExists(atPath: $0.path) ? URL(fileURLWithPath: $0.path, isDirectory: true) : nil
    }
  }
  static var invalidSubfolderName: CloudFailure {
    CloudFailure(
      L(
        "Název podsložky může mít 1–100 znaků bez / \\ : * ? \" < > |, nesmí začínat tečkou a „assets“ je vyhrazený pro složku obrázků."
      ), status: 400, code: .invalidSubfolderName)
  }
  static var subfolderForbidden: CloudFailure {
    CloudFailure(
      L("Podsložky týmové složky spravuje jen vlastník nebo správce týmu."), status: 403, code: .roleForbidden)
  }
  static func friendlySubfolder(_ failure: CloudFailure) -> CloudFailure {
    switch failure.code {
    case .subfolderNameTaken?: return failure.withMessage(L("Podsložka s tímto názvem už existuje."))
    case .subfolderDepthLimit?: return failure.withMessage(L("Podsložky mohou mít nejvýš dvě úrovně."))
    case .subfolderLimit?: return failure.withMessage(L("Složka může mít nejvýš 500 podsložek."))
    case .parentNotFound?, .subfolderConflict?:
      return failure.withMessage(L("Podsložky se mezitím změnily. Načetl jsem aktuální stav, zkus to znovu."))
    case .invalidSubfolderName?: return failure.withMessage(invalidSubfolderName.message)
    case .roleForbidden?: return failure.withMessage(subfolderForbidden.message)
    case nil where failure.status == 404: return failure.withMessage(L("Server zatím podsložky nepodporuje."))
    default: return friendly(failure)
    }
  }
}

// MARK: - Odkaz z webu na relaci mimo stažené složky
private struct LinkedNote: Decodable {
  let id: UUID
  let title: String
  let folder_id: UUID?
  let deleting: Bool?
  let trashed_at: String?
}
/// Kde je relace z odkazu podle serveru: ve stažené složce (zatím nedorazila), ve složce bez místního adresáře,
/// ve složce s vypnutou synchronizací (místní kopie), nebo mimo složky, které tento Mac zná.
enum LinkedFolder {
  case synced(Topic)
  case unmapped(Topic, title: String)
  case stopped(Topic, local: Topic, title: String)
  case unknown
}
extension CloudFolders {
  /// Složka relace z detailu na serveru; jen složky aktivního účtu, které aplikace zná.
  @MainActor func linkedFolder(of id: UUID) async throws -> LinkedFolder {
    guard let c = currentConnection(), let endpoint = CloudEndpoint(c.endpoint), let account, account.0 == c.ownerID
    else { throw CloudFailure.invalid }
    let data = try await request(
      endpoint, "/api/v1/sessions/" + id.uuidString.lowercased(), c.token, CloudTransport.jsonLimit)
    let note = try JSONDecoder().decode(FolderEnvelope<LinkedNote>.self, from: data).data
    guard note.id == id, note.deleting != true, note.trashed_at == nil, let folder = note.folder_id,
      let record = records.first(where: {
        mine($0) && $0.id == folder && $0.remoteDeleted != true && $0.unavailable != true
      })
    else { return .unknown }
    // API vrací surový text, server nic neescapuje (CLOUD-REST.md).
    let title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
    if record.stopped == true {
      guard
        let local = Topics.local.first(where: {
          $0.formerCloudFolderID == folder && $0.formerCloudOwnerID == record.owner
            && $0.formerCloudOrigin == record.origin
        })
      else { return .unknown }
      return .stopped(record.topic, local: local, title: title)
    }
    return record.folder.isEmpty ? .unmapped(record.topic, title: title) : .synced(record.topic)
  }
  /// Jen tahle relace do dočasné složky root: snímky bajtově jako na serveru (otisky pro doplnění), texty a revize.
  /// Nic se nezapíše do indexu ani do adresáře složky; uložení jde frontou do cloudu.
  @MainActor func temporaryCopy(
    _ id: UUID, topic: Topic, root: URL,
    queuedEdit: (UUID) -> CloudLibrary.CloudEdit.Fields? = { CloudLibrary.shared.queuedEdit($0) }
  ) async throws -> Draft {
    guard let c = currentConnection(), let endpoint = CloudEndpoint(c.endpoint), let account, account.0 == c.ownerID,
      isCurrent(topic, token: c.token)
    else { throw CloudFailure.invalid }
    let (note, stamp, _) = try await fetchNote(id, endpoint: endpoint, token: c.token)
    let data = try await images(note, topic: topic, endpoint: endpoint, token: c.token)
    var names: [String] = []
    var notes: [String: String] = [:]
    do {
      for (index, bytes) in data.enumerated() {
        let name = UUID().uuidString + ".png"
        try bytes.write(to: root.appendingPathComponent(name), options: .atomic)
        names.append(name)
        let caption = note.captions[index]
        if !caption.isEmpty { notes[name] = caption }
      }
    } catch {
      for name in names { try? fm.removeItem(at: root.appendingPathComponent(name)) }
      throw error
    }
    // Týmová relace: doplnit smí autor nebo správce, jako u stažené relace.
    let mayChange = topic.canManageCloudFolder || note.author?.id == account.0
    let original = CloudLibrary.CloudEdit.Fields(title: note.title, comment: note.comment, captions: note.captions)
    let title = note.title
    // Cíl bez souboru: okno ho bere jako uloženou relaci (jen přidávat snímky a měnit text), uložení použije remote.
    let target = PreviousSessionTarget(
      path: root.appendingPathComponent("cloud-session.md").path, start: 0, length: 0, original: "",
      fingerprint: "remote:" + id.uuidString.lowercased(), session: id.uuidString.lowercased())
    var draft = Draft(
      images: names, comment: note.comment, title: title, topic: topic, previous: target, imageNotes: notes)
    draft.remote = RemoteBase(
      title: title.isEmpty ? DefaultTitle.resolve(topic) : title, shas: data.map(sessionFingerprint),
      original: original, revision: stamp?.revision?.value, mayChange: mayChange)
    // Čekající úprava textu z fronty se zobrazí místo serverové verze, aby se druhou úpravou neztratila.
    if let queued = queuedEdit(id), queued.captions.count == names.count {
      draft.title = queued.title
      draft.comment = queued.comment
      draft.cloudBase = queued
      for (name, caption) in zip(names, queued.captions) { draft.imageNotes?[name] = caption.isEmpty ? nil : caption }
    }
    return draft
  }
}
