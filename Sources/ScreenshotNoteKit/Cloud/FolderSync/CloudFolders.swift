import AppKit
import CryptoKit

struct RemoteFolder: Decodable {
  let id: UUID
  let name: String
  let revision: String
  let description: String?
  let combined: Bool?
  let combined_file: String?
  let markdown_template: String?
  let combined_template: String?
  // Teams: an older server does not send the fields and the folder is personal.
  var owner_id: UUID? = nil
  var owner_kind: String? = nil
  var owner_name: String? = nil
  var role: String? = nil
  // Item templates; items says the server knows them (an older server does not send the keys and rejects unknown ones).
  var comment_template: String? = nil
  var image_template: String? = nil
  var items = false
  // AI title; an older server does not send the field.
  var ai_title: Bool? = nil
  // Default session title; null = inherited from the account.
  var default_title: String? = nil
  // Subfolder tree; an older server does not send it.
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
    // A broken tree does not block the catalog; invalid entries are dropped.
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
struct RemoteNoteList: Decodable {
  struct Note: Decodable {
    let id: UUID
    let deleting: Bool?
    let updated_at: String?
    let created_at: String?
    let trashed_at: String?
    var revision: FlexibleString? = nil
    var author: CloudAuthor? = nil
    // Location in a subfolder; an older server does not send it.
    var subfolder_id: UUID? = nil
    var location_revision: FlexibleString? = nil
    var subfolder: String? { subfolder_id?.uuidString.lowercased() }
  }
  struct Pagination: Decodable { let has_more: Bool }
  let data: [Note]
  let pagination: Pagination
}
struct RemoteNoteStamp: Decodable {
  let updated_at: String?
  let created_at: String?
  let trashed_at: String?
  let revision: FlexibleString?
}
final class CloudFolders {
  static let shared = CloudFolders()
  let file: URL
  let currentConnection: () -> CloudConnection?
  private let localTopics: () -> [Topic]
  let request: (CloudEndpoint, String, String, Int) async throws -> Data
  let send: (CloudEndpoint, String, String, String, Data) async throws -> Data
  let now: () -> Date
  let storedLocal: () -> [Topic]
  let saveLocal: ([Topic]) throws -> Void
  let recycle: (URL) throws -> Void
  let pending: (UUID) -> Bool
  private(set) var records: [CloudFolderRecord] = []
  private(set) var account: (UUID, String)?
  private(set) var readable = true
  var syncing = false
  // Subfolder directories by root from the last pass.
  var resolvedSubfolders: [String: [UUID: URL]] = [:]
  // A move from Finder waits for the server; downloading does not bring the session back in this pass.
  var localMoves = Set<String>()
  /// Outbox with originals waiting for their session (`placeOriginals`); set by AppDelegate.
  weak var outbox: CloudLibrary?
  var lastError: String?
  // Notices from trash sync, each only once per session.
  private(set) var messages: [String] = []
  var foreignTagNotices = Set<String>()
  // Last read of the global title for the given account and server.
  var defaultTitleChecked: (account: String, at: Date)?
  // A request during a running pass is not dropped; another pass (all or selected folders) runs right after it.
  var againAll = false, againFolders = Set<UUID>()
  // Folders whose last pass failed; only their success clears the error and back-off.
  var failedFolders = Set<UUID>()
  // Back-off of one folder after a server error (Retry-After, otherwise a minute); other folders keep downloading.
  var folderRetryAt = [UUID: Date]()
  // Fresh plan state from /me (paused sync).
  var onAccess: ((CloudAccess?, Date) -> Void)?
  // Last plan state and managed teams from /me for the active account.
  var access: (owner: UUID, cloud: CloudAccess?, teams: [CloudLibraryRef])?
  /// Periodic sync waits until this time (Retry-After and back-off).
  var retryAt = Date.distantPast
  var failures = 0
  var onUnauthorized: ((String) -> Void)?
  var onDeviceForbidden: ((String) -> Void)?
  /// When the detail of a session missing from the lists was last checked (session ID → time).
  /// Undecided sessions go to the end of the queue so 20 of them do not block checking the others.
  var orphanChecks: [String: Date] = [:]
  /// Back-off of a repeated trash by session ID (in memory only; after app launch the trash is tried right away).
  var trashRetry: [String: (count: Int, next: Double)] = [:]
  var onTrashedQuietly: ((SessionRecord, Topic) -> Void)?
  /// System notification about sessions deleted after the subscription ended.
  var onRetained: ((Topic) -> Void)?
  /// Notices: one-time messages and the live state of held deletions (gone once resolved).
  var notices: [String] {
    messages + missingRoots.map { LF("common.localDirectoryFolderMissing", $0.displayName) }
      + unmountedRoots.map { LF("cloud.folders.diskFolderNotConnected", $0.displayName) }
      + heldFolders.map {
        LF(
          "cloud.folders.sessionsDisappearedFolderWaiting", $0.0.displayName,
          $0.1)
      }
  }
  /// Identity of the held batch; a new batch asks again.
  func heldBatch(_ topic: Topic) -> String {
    SessionIndex.shared.all.filter { $0.held == true && Self.inFolder($0, topic) }.map(\.id).sorted().joined(
      separator: ",")
  }
  /// The index record belongs to the folder (and to its directory; two accounts can have the same team folder).
  static func inFolder(_ record: SessionRecord, _ topic: Topic) -> Bool {
    record.folder == topic.cloudFolderID?.uuidString.lowercased()
      && (topic.folder.isEmpty || record.base == nil || record.base == SessionIndex.key(topic.destination))
  }
  func mine(_ record: CloudFolderRecord) -> Bool {
    account.map { record.account == $0.0 && record.origin == $0.1 } ?? false
  }
  func matches(_ record: CloudFolderRecord, _ topic: Topic) -> Bool {
    mine(record) && record.id == topic.cloudFolderID && record.owner == topic.cloudOwnerID
      && record.origin == topic.cloudOrigin
  }
  /// Personal and team folders of the active account; personal first, otherwise catalog order.
  var topics: [Topic] {
    let list = records.filter { mine($0) && $0.remoteDeleted != true && $0.unavailable != true && $0.stopped != true }
    return (list.filter { !$0.isTeam } + list.filter(\.isTeam)).map(\.topic)
  }
  /// Folders deleted on the web that have a local directory.
  var deletedRemotely: [CloudFolderRecord] {
    records.filter { mine($0) && $0.remoteDeleted == true && $0.unavailable != true }
  }
  /// Folder of the active account hidden after losing access to the team.
  func isUnavailable(_ topic: Topic) -> Bool { records.contains { matches($0, topic) && $0.unavailable == true } }
  /// Folder name and kind by ID for queue messages.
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
        lastError = L("cloud.folders.notReadSavedCloud")
      }
    }
  }
  func activate(_ connection: CloudConnection?) {
    account = connection.flatMap { c in c.ownerID.map { ($0, c.endpoint) } }
  }
  func persist(_ updated: [CloudFolderRecord]) throws {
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
  /// Other folders for the directory check; local folders moved to the cloud do not count.
  var otherTopics: [Topic] { localTopics().filter { !migratedLocalIDs.contains($0.id) } + allTopics }
  /// `namedAfter`: the app named the directory after the folder (a rename on the web then renames it); otherwise the user chose it.
  func setFolder(_ topic: Topic, path: String, namedAfter: String? = nil, transfers: FolderTransfers = .shared) throws {
    guard let i = records.firstIndex(where: { matches($0, topic) && $0.unavailable != true }) else {
      throw CloudFailure.invalid
    }
    if records[i].folder.isEmpty, !path.isEmpty, transfers.targets(self).contains(records[i].id) {
      throw CloudFailure(L("cloud.transfers.folderMoveRunning"))
    }
    // The new directory must not lie inside another folder or contain one.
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
  /// Catalog of the active account. `libraries` from /me; nil (older server) means the personal library only.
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
      // Directory named after the old name (also a deferred rename from an earlier sync).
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
      // Team folder: a missing name and role are filled in from /me.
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
      // The team disappeared from /me: the record stays hidden with its mapping; nothing is deleted or moved.
      if previous.owner != account.0 && teams[previous.owner] == nil {
        if previous.unavailable != true { lost.append(previous) }
        previous.accountID = account.0
        previous.unavailable = true
        updated.append(previous)
        continue
      }
      // A folder deleted on the web with a local directory waits for a decision; nothing is deleted.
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
    // A folder deleted on the web that this Mac stopped syncing: the local copy is no longer its copy.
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
    // Pending deletion detections are dropped so nothing is derived from the old state after returning to the team.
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
  func localCopy(_ record: CloudFolderRecord) -> Topic {
    // Two accounts can have a team folder; its local copy has the account in its ID too.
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
  // Local folders moved to the cloud earlier with the same directory are replaced by the new local copy.
  func superseded(_ record: CloudFolderRecord, _ list: [Topic]) -> Set<String> {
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
  func without(_ chosen: [CloudFolderRecord]) -> [CloudFolderRecord] {
    records.filter { record in
      !chosen.contains {
        $0.id == record.id && $0.owner == record.owner && $0.origin == record.origin && $0.account == record.account
      }
    }
  }
  /// After signing out, the account's cloud folders become local; directories, files and the index stay.
  /// Hidden team folders stay as a record so they continue after returning to the team.
  @discardableResult func convertToLocal(
    owner: UUID, origin: String, only: Set<UUID>? = nil, transfers: FolderTransfers = .shared
  ) throws -> [String: String] {
    guard readable else { throw CloudFailure.invalid }
    // On sign-out team folders stay as a hidden record with the mapping; after signing in they continue without a reconnect.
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
    // Local folders again: their finished moves must not go on after the next sign-in.
    transfers.dropPlans(sources: Set(mapping.values).union(chosen.flatMap { $0.migratedLocalIDs ?? [] }))
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    return mapping
  }
  /// A folder deleted on the web stays as local.
  @discardableResult func keepDeleted(_ id: UUID) throws -> [String: String] {
    guard let record = deletedRemotely.first(where: { $0.id == id }) else { return [:] }
    return try convertToLocal(owner: record.account, origin: record.origin, only: [id])
  }
  /// A folder deleted on the web is moved to the macOS Trash.
  func discardDeleted(_ id: UUID) throws {
    guard let record = deletedRemotely.first(where: { $0.id == id }) else { return }
    try recycleFolder(record.folder)
    let old = superseded(record, storedLocal())
    if !old.isEmpty { try saveLocal(storedLocal().filter { !old.contains($0.id) }) }
    try persist(without([record]))
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  /// Cloud folders whose local directory vanished; the notice applies while the directory is missing.
  var missingRoots: [Topic] { missingRecords.filter { !Topics.volumeMissing($0.folder) }.map(\.topic) }
  /// Folders on an unmounted disk: only a notice, the directory is neither created nor forgotten.
  var unmountedRoots: [Topic] { missingRecords.filter { Topics.volumeMissing($0.folder) }.map(\.topic) }
  private var missingRecords: [CloudFolderRecord] {
    records.filter {
      mine($0) && $0.missingRoot == true && $0.remoteDeleted != true && $0.unavailable != true && !$0.folder.isEmpty
        && !fm.fileExists(atPath: $0.folder)
    }
  }
  func isMissing(_ topic: Topic) -> Bool { records.contains { matches($0, topic) && $0.missingRoot == true } }
  /// A folder detached on this Mac is not offered for mapping again.
  func isDetached(_ topic: Topic) -> Bool { records.contains { matches($0, topic) && $0.detached == true } }
  func markMissing(_ topic: Topic, _ value: Bool) throws {
    guard let i = records.firstIndex(where: { matches($0, topic) }), (records[i].missingRoot == true) != value else {
      return
    }
    var updated = records
    updated[i].missingRoot = value ? true : nil
    try persist(updated)
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  /// Forgets the local state of a vanished directory; data on the server stays.
  private func forget(_ topic: Topic) {
    guard let id = topic.cloudFolderID, !topic.folder.isEmpty, let base = try? Topics.checkedDestination(topic.folder)
    else { return }
    let index = SessionIndex.shared
    index.batch {
      for record in index.cloudRecords(base: base, folder: id) { index.remove(record) }
      index.clearRoot(base)
    }
  }
  /// Download Again: an empty directory and a new download of all sessions.
  func redownload(_ topic: Topic) throws {
    guard isMissing(topic), !topic.folder.isEmpty else { throw CloudFailure.invalid }
    // The directory came back meanwhile: only the state is cleared; the next sync compares it.
    if !fm.fileExists(atPath: topic.folder) {
      try Topics.ensureVolume(topic.folder)
      forget(topic)
      try fm.createDirectory(at: topic.destination, withIntermediateDirectories: true)
    }
    try markMissing(topic, false)
  }
  /// Another directory for a folder with a vanished directory; the old state is forgotten.
  func relocate(_ topic: Topic, path: String) throws {
    let old = try? Topics.checkedDestination(topic.folder)
    let new = try Topics.checkedDestination(path)
    try setFolder(topic, path: path)
    // A moved directory (same identity or known sessions inside) keeps the index; otherwise a new download.
    if let old, !Topics.sameDestination(old, new) { if !rebase(topic, from: old, to: new) { forget(topic) } }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  /// Name the app named the folder directory after. Mappings from before `namedAfter`:
  /// a directory directly in the default cloud parent folder named after the folder.
  static func namedAfter(_ record: CloudFolderRecord) -> String? {
    if let named = record.namedAfter { return named }
    guard let root = FolderDialogs.cloudRoot, !record.folder.isEmpty else { return nil }
    let dir = URL(fileURLWithPath: record.folder, isDirectory: true)
    return SessionIndex.key(dir.deletingLastPathComponent()) == SessionIndex.key(root)
      && dir.lastPathComponent == FolderDialogs.folderName(record.name) ? record.name : nil
  }
  /// Folder renamed on the web: a directory the app named after the folder is renamed with its content
  /// (files the app does not upload go with it). A directory the user chose stays; only the folder name changes.
  /// With an open session, a missing disk or an error the directory stays unchanged and is retried on the next sync.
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
    // Only a name the app gave (possibly with a " 2" suffix on a collision); otherwise the user renamed the directory.
    let current = old.lastPathComponent
    guard current == was || (current.hasPrefix(was + " ") && Int(current.dropFirst(was.count + 1)) != nil) else {
      if let r = record() { try? setFolder(r.topic, path: r.folder) }
      return
    }
    // Same directory name (differs only outside allowed characters): only the new name is remembered.
    if current == fresh {
      if let r = record() { try? setFolder(r.topic, path: r.folder, namedAfter: name) }
      return
    }
    guard !sessionIsOpen(), !Topics.volumeMissing(old.path) else { return }
    var directory: ObjCBool = false
    guard fm.fileExists(atPath: old.path, isDirectory: &directory), directory.boolValue else { return }
    let parent = old.deletingLastPathComponent()
    // Case-only change: on case-insensitive APFS the target is the same directory, a suffix would make no sense.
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
      // relocate does not rewrite the same directory (only a different case), and the old path key is treated as new
      // after the rename; the record root is rewritten by the keys captured before the rename.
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
      // The new directory cannot be used (collision with another folder): everything goes back.
      if rename(target.path, old.path) == 0, from != to { index.movePaths(from: to, to: from) }
      NSLog("Cloud folder directory rename reverted: %@", error.localizedDescription)
    }
  }
  /// Rewrites the index records to the new root if it is the same moved directory.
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
  func notify(_ message: String) {
    messages.append(message)
    if messages.count > 5 { messages.removeFirst() }
  }
}
