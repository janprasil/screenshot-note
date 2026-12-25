import AppKit

private struct FolderTransfer: Codable {
  // local is the session ID in the index; it also identifies a session edited during the move.
  struct Entry: Codable {
    var key: String
    let id: UUID
    var local: String? = nil
    // Cloud subfolder the session was sent to; nil = the root.
    var subfolder: UUID? = nil
    // The block as it is in the file, its values without the template, and its place in the folder;
    // missing in a plan of an older version.
    var text: String? = nil
    var content: String? = nil
    var place: String? = nil
  }
  /// Cloud subfolder of a local directory; the ID is saved before the request, so a repeated one creates nothing twice.
  struct Folder: Codable {
    let path: String
    var id: UUID
    let inode: String?
  }
  // As it was at the last attempt; the user may edit the folder while its move waits.
  var source: Topic
  let target: Topic
  let owner: UUID
  let origin: String
  var entries: [Entry] = []
  // Missing in a plan of an older version.
  var folders: [Folder]? = nil
  // Problems the user agreed to leave out.
  var accepted: [String]? = nil
  // The folder at the start of the move, once its settings changed.
  var original: Topic? = nil
  // The move created its cloud folder. Missing in a plan of an older version: the folder may have existed.
  var created: Bool? = nil
  // The move is done; the plan stays only for `start(of:)`. Missing in a plan of an older version.
  var finished: Bool? = nil
  /// The same local folder, also with settings edited since. A folder that has been in the cloud meanwhile is another one.
  func continues(_ topic: Topic) -> Bool {
    source.id == topic.id && source.formerCloudFolderID == topic.formerCloudFolderID
      && source.detachedCopy == topic.detachedCopy
  }
}
/// What tells a note apart from the others and from its changed version.
private struct NotePrint {
  let key: String
  let text: String
  let content: String
  let place: String
}
/// The transfer cannot go on without the user: something would be left out that they have not agreed to.
struct TransferNeedsDecision: LocalizedError {
  let folder: String
  let problems: [TransferProblem]
  var errorDescription: String? { LF("cloud.transfers.waitingForDecision", folder) }
}
final class FolderTransfers {
  static let shared = FolderTransfers()
  private let directory: URL
  private(set) var busy = false
  init(directory: URL = draftRoot.deletingLastPathComponent().appendingPathComponent("Folder Transfers")) {
    self.directory = directory
  }
  private func location(_ source: Topic, _ c: CloudConnection) -> URL {
    directory.appendingPathComponent(
      sessionFingerprint(Data((c.endpoint + (c.ownerID?.uuidString ?? "") + source.id).utf8)) + ".json")
  }
  private func save(_ plan: FolderTransfer, to file: URL) throws {
    try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let data = try JSONEncoder().encode(plan)
    guard data.count <= 10_000_000 else { throw CloudFailure.invalid }
    try data.write(to: file, options: .atomic)
  }
  private func fingerprint(_ session: PreviousSession, source: Topic) throws -> NotePrint {
    var images = ""
    let assets = URL(fileURLWithPath: session.target.path).deletingLastPathComponent().appendingPathComponent("assets")
    for image in session.images {
      let url = assets.appendingPathComponent(image)
      let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      guard size <= 100_000_000 else { throw CloudFailure.invalid }
      images += "\0" + sessionFingerprint(try Data(contentsOf: url, options: .mappedIfSafe))
    }
    let section = String(session.section)
    let key = source.id + "\0" + session.target.path + "\0" + section + "\0" + session.target.original + images
    let captions = session.images.map { session.imageNotes[$0] ?? "" }
    let content = ([session.title, session.comment] + captions + session.tags).joined(separator: "\0") + images
    return NotePrint(
      key: sessionFingerprint(Data(key.utf8)),
      text: sessionFingerprint(Data((session.target.original + images).utf8)),
      content: sessionFingerprint(Data(content.utf8)),
      place: SessionIndex.key(URL(fileURLWithPath: session.target.path))
        .dropFirst(SessionIndex.key(source.destination).count) + "\0" + section)
  }
  /// The waiting move goes on with the folder as the user changed it.
  @MainActor private func takeOver(
    _ source: Topic, plan: inout FolderTransfer, file: URL, target: UUID, folders: CloudFolders
  ) throws {
    let old = plan.source
    if old.folder != source.folder {
      try Topics.ensureVolume(source.folder)
      try fm.createDirectory(at: source.destination, withIntermediateDirectories: true)
      if fm.fileExists(atPath: old.folder) {
        folders.notify(LF("cloud.transfers.directoryChanged", source.displayName, old.folder))
      }
    }
    let wanted = source.contextPolicy ?? ContextPolicy()
    if (old.contextPolicy ?? ContextPolicy()) != wanted {
      // Only what limits the context; sending more needs the user's consent for the cloud.
      let limited = CloudContextPolicies.policy(target).narrowed(to: wanted)
      CloudContextPolicies.set(limited, for: target)
      if limited != wanted { folders.notify(LF("cloud.transfers.contextChanged", source.displayName)) }
    }
    plan.original = plan.original ?? old
    plan.source = source
    try save(plan, to: file)
  }
  /// Session IDs already in the cloud folder the source used to belong to.
  private func cloudSessions(_ folder: UUID?) -> Set<String> {
    guard let id = folder?.uuidString.lowercased() else { return [] }
    return Set(SessionIndex.shared.all.filter { $0.isCloud && $0.folder == id }.map(\.id))
  }
  /// What a transfer of the folder would leave out, before a target is chosen.
  @MainActor func problems(_ source: Topic, folders: CloudFolders = .shared) throws -> [TransferProblem] {
    try TransferScope(
      source, former: cloudSessions(source.formerCloudFolderID), nested: folders.nestedRoots(source.destination)
    ).problems
  }
  /// The folder's content without what the target does not accept, and the cloud subfolders the directories already have.
  @MainActor private func scope(_ source: Topic, target: Topic, plan: FolderTransfer, folders: CloudFolders) throws
    -> (TransferScope, [String: UUID])
  {
    // All sessions are uploaded to another cloud folder.
    let former = source.formerCloudFolderID == target.cloudFolderID ? source.formerCloudFolderID : nil
    var scope = try TransferScope(
      source, former: cloudSessions(former), nested: folders.nestedRoots(source.destination))
    let tree = target.subfolders ?? []
    let links = SessionIndex.shared.subfolderLinks(base: try Topics.checkedDestination(source.folder))
    var known: [String: UUID] = [:]
    var used = Set<UUID>()
    var free = maxSubfolders - tree.count
    /// The directory the subfolder was created for or linked to; it may have been renamed since.
    func linked(_ item: CloudSubfolder, _ inode: String?) -> Bool {
      guard let inode else { return false }
      return plan.folders?.contains { $0.id == item.id && $0.inode == inode } == true || links[item.id]?.inode == inode
    }
    let inodes = Set(scope.directories.compactMap { itemIdentity($0.url) })
    for directory in scope.directories {
      // Its parent was left out together with it.
      guard scope.directories.contains(where: { $0 === directory }) else { continue }
      let above = directory.depth == 1 ? nil : (directory.path as NSString).deletingLastPathComponent
      let parent = above.flatMap { known[$0] }
      let inode = itemIdentity(directory.url)
      // By directory identity first (it may have been renamed), then by name.
      let siblings =
        above != nil && parent == nil ? [] : tree.filter { $0.parent == parent && !used.contains($0.id) }
      // By name only if the subfolder does not belong to another directory of the folder.
      let named = siblings.first { subfolderNameKey($0.name) == subfolderNameKey(directory.name) }
      let taken = named.map { item in inodes.contains { linked(item, $0) } } ?? false
      let found = siblings.first { linked($0, inode) } ?? (taken ? nil : named)
      // A directory with uploaded notes only is needed again for a new one inside when its subfolder is gone.
      if found == nil, scope.directories.contains(where: { $0.wanted && $0.path.hasPrefix(directory.path + "/") }) {
        directory.wanted = true
      }
      if let found {
        known[directory.path] = found.id
        used.insert(found.id)
      } else if directory.wanted {
        if !target.canManageCloudFolder {
          scope.leaveOut(directory, .role)
        } else if taken {
          scope.leaveOut(directory, .duplicate)
        } else if free <= 0 {
          scope.leaveOut(directory, .limit)
        } else {
          free -= 1
        }
      }
    }
    return (scope, known)
  }
  /// Creates the missing cloud subfolders, parents first. The IDs are in the plan before the first request.
  @MainActor private func createSubfolders(
    _ scope: TransferScope, known: [String: UUID], plan: inout FolderTransfer, file: URL, target: Topic,
    library: CloudLibrary, folders: CloudFolders
  ) async throws -> [String: UUID] {
    var ids = known
    let missing = scope.directories.filter { $0.wanted && known[$0.path] == nil }
    var planned = (plan.folders ?? []).filter { item in !missing.contains { $0.path == item.path } }
    planned += missing.map { directory in
      plan.folders?.first { $0.path == directory.path }
        ?? .init(path: directory.path, id: UUID(), inode: itemIdentity(directory.url))
    }
    plan.folders = planned
    try save(plan, to: file)
    for directory in missing {
      let parent = directory.depth == 1 ? nil : ids[(directory.path as NSString).deletingLastPathComponent]
      guard directory.depth == 1 || parent != nil,
        let i = plan.folders?.firstIndex(where: { $0.path == directory.path })
      else { throw CloudFailure.invalid }
      func create() async throws -> UUID {
        try await folders.createSubfolder(target, name: directory.name, parent: parent, id: plan.folders![i].id).id
      }
      func existing() -> UUID? {
        live(target, folders)?.subfolders?.first {
          $0.parent == parent && subfolderNameKey($0.name) == subfolderNameKey(directory.name)
            && !ids.values.contains($0.id)
        }?.id
      }
      do { ids[directory.path] = try await create() } catch let failure as CloudFailure
        where failure.has(.subfolderConflict, .subfolderNameTaken)
      {
        // Somebody created or deleted the subfolder meanwhile: the existing one is used, a deleted one gets a new ID.
        await folders.refresh(library.connection)
        if let id = existing() {
          ids[directory.path] = id
        } else {
          guard failure.has(.subfolderConflict) else { throw failure }
          plan.folders![i].id = UUID()
          try save(plan, to: file)
          ids[directory.path] = try await create()
        }
      }
    }
    // Uploads silently fall back to the root for an unknown subfolder; that must not happen here.
    let tree = Set((live(target, folders)?.subfolders ?? []).map(\.id))
    guard ids.values.allSatisfy(tree.contains) else { throw CloudFailure.invalid }
    return ids
  }
  private func live(_ target: Topic, _ folders: CloudFolders) -> Topic? {
    folders.topics.first { $0.cloudFolderID == target.cloudFolderID && $0.cloudOwnerID == target.cloudOwnerID }
  }
  /// `ask`: may these items stay on this Mac only? Without it (in the background) such a transfer waits for the user.
  /// `created`: the cloud folder was created for this move; a waiting move keeps what its plan says.
  @MainActor @discardableResult func move(
    _ source: Topic, to requested: Topic, created: Bool = false, library: CloudLibrary = .shared,
    folders: CloudFolders = .shared, ask: (([TransferProblem]) async -> Bool)? = nil
  ) async throws -> Bool {
    guard !busy else {
      throw CloudFailure(L("cloud.transfers.folderMoveRunning"))
    }
    // The current role and subfolders, not the state saved in the plan.
    guard let c = library.connection, let owner = c.ownerID, source.cloudFolderID == nil,
      requested.cloudOrigin == c.endpoint, let target = live(requested, folders)
    else { throw CloudFailure.invalid }
    busy = true
    defer {
      busy = false
      NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    }
    let file = location(source, c)
    var saved: FolderTransfer?
    if fm.fileExists(atPath: file.path) {
      let data = try Data(contentsOf: file)
      guard data.count <= 10_000_000 else { throw CloudFailure.invalid }
      saved = try JSONDecoder().decode(FolderTransfer.self, from: data)
    }
    var plan: FolderTransfer
    // A folder that is local again after a finished move starts a new one.
    if let saved, saved.finished != true {
      plan = saved
      guard plan.owner == owner, plan.origin == c.endpoint, plan.continues(source),
        plan.target.cloudFolderID == target.cloudFolderID, let id = target.cloudFolderID
      else { throw CloudFailure(L("cloud.transfers.anotherMoveAlreadyProgress")) }
      if plan.source != source { try takeOver(source, plan: &plan, file: file, target: id, folders: folders) }
    } else {
      plan = FolderTransfer(source: source, target: target, owner: owner, origin: c.endpoint, created: created)
    }
    /// true = the user was asked, the folder may have changed meanwhile.
    func agree(_ problems: [TransferProblem]) async throws -> Bool {
      let new = problems.filter { plan.accepted?.contains($0.key) != true }
      guard !new.isEmpty else { return false }
      guard let ask else { throw TransferNeedsDecision(folder: source.displayName, problems: new) }
      guard await ask(new) else { throw CancellationError() }
      plan.accepted = (plan.accepted ?? []) + new.map(\.key)
      return true
    }
    // Notes from the plan were there; without the directory nothing can be said about them.
    guard plan.entries.isEmpty || fm.fileExists(atPath: source.destination.path) else {
      throw CloudFailure(L("common.folderNoLongerExists"))
    }
    var (scope, known) = try scope(source, target: target, plan: plan, folders: folders)
    while try await agree(scope.problems) {
      (scope, known) = try self.scope(source, target: live(target, folders) ?? target, plan: plan, folders: folders)
    }
    // Copies of one file share the session ID, so only the content tells them apart.
    func entry(_ index: Int, _ notes: [TransferScope.Note], _ prints: [NotePrint]) -> Int? {
      let id = notes[index].session.target.session
      let shared = notes.filter { $0.session.target.session == id }.count > 1
      if !shared, let i = plan.entries.firstIndex(where: { $0.local != nil && $0.local == id }) { return i }
      if let i = plan.entries.firstIndex(where: { $0.key == prints[index].key }) { return i }
      // A changed copy stayed in its place; a note without a session ID stayed there also when the whole directory moved.
      // No other note may have that entry.
      return plan.entries.firstIndex { item in
        item.local == id && item.place == prints[index].place && (id != nil || item.content == prints[index].content)
          && !prints.contains { $0.key == item.key }
      }
    }
    let prints = try scope.notes.map { try fingerprint($0.session, source: source) }
    for (index, note) in scope.notes.enumerated() where entry(index, scope.notes, prints) == nil {
      plan.entries.append(
        .init(
          key: prints[index].key, id: UUID(), local: note.session.target.session, text: prints[index].text,
          content: prints[index].content,
          place: prints[index].place))
    }
    let ids = try await createSubfolders(
      scope, known: known, plan: &plan, file: file, target: target, library: library, folders: folders)
    func waiting(_ id: UUID) -> Bool { !library.isCommitted(id, folder: target.cloudFolderID) }
    // A queued upload goes out as it was queued; what changed since is settled after the move like any later change.
    let queued = Dictionary(
      library.jobs().map { ($0.1.sessionID, $0.1.manifest.subfolder_id) }, uniquingKeysWith: { a, _ in a })
    for (index, note) in scope.notes.enumerated() {
      let i = entry(index, scope.notes, prints)!
      if !waiting(plan.entries[i].id) { continue }
      if let sent = queued[plan.entries[i].id] {
        plan.entries[i].subfolder = sent
      } else {
        plan.entries[i].key = prints[index].key
        plan.entries[i].text = prints[index].text
        plan.entries[i].content = prints[index].content
        plan.entries[i].place = prints[index].place
        plan.entries[i].subfolder = note.directory.flatMap { ids[$0.path] }
      }
    }
    try save(plan, to: file)
    for (index, note) in scope.notes.enumerated() {
      let session = note.session
      guard library.connection?.ownerID == owner, library.connection?.endpoint == c.endpoint else {
        throw CloudFailure.invalid
      }
      let entry = plan.entries[entry(index, scope.notes, prints)!]
      if !waiting(entry.id) || queued.keys.contains(entry.id) { continue }
      let root = fm.temporaryDirectory.appendingPathComponent("sn-folder-transfer-" + UUID().uuidString)
      try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      defer { try? fm.removeItem(at: root) }
      var draft = try workingDraft(from: session, topic: source, root: root)
      var frozen = plan.target
      frozen.markdownTemplate = source.markdownTemplate
      frozen.commentTemplate = source.commentTemplate
      frozen.imageTemplate = source.imageTemplate
      frozen.defaultTitle = frozen.defaultTitle ?? source.defaultTitle
      draft.topic = frozen
      draft.previous = nil
      draft.subfolder = entry.subfolder?.uuidString.lowercased()
      // Awaited here so that enqueue does not block the app for every note.
      await withCheckedContinuation { done in
        draft.prepareImageText(root: root, limit: 30) { done.resume() }
      }
      try library.enqueue(draft, root: root, sessionID: entry.id, folders: folders.topics, filesStay: true)
      await Task.yield()
    }
    await library.sync()
    guard library.connection?.ownerID == owner, library.connection?.endpoint == c.endpoint else {
      throw CloudFailure.invalid
    }
    // Edited in Settings during the upload: the next pass takes the change over first.
    func settingsChanged() -> Bool { folders.otherTopics.first { $0.id == source.id }.map { $0 != source } ?? false }
    guard !settingsChanged() else { return false }
    // A new session or subfolder added during the move must be uploaded first.
    var (current, paired) = try self.scope(
      source, target: live(target, folders) ?? target, plan: plan, folders: folders)
    while try await agree(current.problems) {
      // The answer stays in the plan, the next pass has nobody to ask.
      try save(plan, to: file)
      guard !settingsChanged() else { return false }
      (current, paired) = try self.scope(
        source, target: live(target, folders) ?? target, plan: plan, folders: folders)
    }
    guard current.directories.allSatisfy({ !$0.wanted || paired[$0.path] != nil }) else {
      throw CloudFailure(L("cloud.transfers.localFolderChangedDuring"))
    }
    let now = try current.notes.map { try fingerprint($0.session, source: source) }
    let matched = try current.notes.enumerated().map {
      index, note -> (TransferScope.Note, FolderTransfer.Entry, Bool) in
      guard let i = entry(index, current.notes, now) else {
        throw CloudFailure(L("cloud.transfers.localFolderChangedDuring"))
      }
      let item = plan.entries[i]
      // The same note in a moved directory, or rewritten by the app itself with a new template.
      let same =
        item.text == now[index].text && item.place == now[index].place
        || note.session.textFromIndex && item.content == now[index].content
      return (note, item, item.key != now[index].key && !same)
    }
    // Entries of notes deleted or left out meanwhile hold nothing up.
    guard matched.allSatisfy({ !waiting($0.1.id) }) else { return false }
    // Uploaded local files are taken over as a cloud session so they are not downloaded twice.
    for (note, found, changed) in matched {
      folders.adoptUpload(
        note.session, id: found.id, source: source, target: target, changed: changed, subfolder: found.subfolder,
        ownDirectory: note.ownDirectory)
    }
    // The same for directories: sync finds them by identity and creates no second ones.
    let base = try Topics.checkedDestination(source.folder)
    let index = SessionIndex.shared
    let directories = current.directories.compactMap { directory in paired[directory.path].map { ($0, directory.url) } }
    index.batch {
      for id in index.subfolderLinks(base: base).keys where !directories.contains(where: { $0.0 == id }) {
        index.setSubfolderLink(base: base, id, nil)
      }
      for (id, url) in directories {
        index.setSubfolderLink(base: base, id, SubfolderLink(path: SessionIndex.key(url), inode: itemIdentity(url)))
      }
    }
    // The consent was for this transfer only.
    plan.accepted = nil
    try save(plan, to: file)
    try folders.finishTransfer(source, to: target)
    plan.finished = true
    bestEffort("finished move mark") { try save(plan, to: file) }
    let edited = matched.filter(\.2).map(\.0.session.title)
    if !edited.isEmpty { folders.notify(LF("cloud.transfers.editedDuringMove", edited.joined(separator: ", "))) }
    return true
  }
  /// Cloud folder a local folder is still moving to: `resume` continues the move, also after a restart of the app.
  func target(of source: Topic, folders: CloudFolders = .shared) -> Topic? {
    // The plan of a finished move stays on the disk.
    guard !folders.migratedLocalIDs.contains(source.id), let plan = plan(of: source, folders: folders),
      plan.finished != true
    else { return nil }
    return live(plan.target, folders)
  }
  private func plan(of source: Topic, folders: CloudFolders) -> FolderTransfer? {
    guard source.cloudFolderID == nil, let c = folders.currentConnection(), let owner = c.ownerID,
      let data = try? Data(contentsOf: location(source, c)), data.count <= 10_000_000,
      let plan = try? JSONDecoder().decode(FolderTransfer.self, from: data), plan.continues(source),
      plan.owner == owner, plan.origin == c.endpoint
    else { return nil }
    return plan
  }
  /// The start of a move, also after it finished: the local folder's name, the cloud folder as it was then and whether the
  /// move created it.
  func start(of source: Topic, folders: CloudFolders) -> (name: String, target: Topic, created: Bool)? {
    plan(of: source, folders: folders).map { (($0.original ?? $0.source).name, $0.target, $0.created == true) }
  }
  /// Targets of all unfinished moves. They get the directory of their local folder at the end and must not get another one.
  func targets(_ folders: CloudFolders = .shared) -> Set<UUID> {
    Set(folders.otherTopics.compactMap { target(of: $0, folders: folders)?.cloudFolderID })
  }
  /// Drops pending moves to a cloud folder; local source folders stay local.
  func dropPlans(target: UUID) { dropPlans { $0.target.cloudFolderID == target } }
  /// Drops plans of folders that were in the cloud and are local again. An older version left a finished plan without a mark.
  func dropPlans(sources: Set<String>) { dropPlans { sources.contains($0.source.id) } }
  private func dropPlans(_ matches: (FolderTransfer) -> Bool) {
    for file in ((try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
    where file.pathExtension == "json" {
      guard let data = try? Data(contentsOf: file), data.count <= 10_000_000,
        let plan = try? JSONDecoder().decode(FolderTransfer.self, from: data), matches(plan)
      else { continue }
      try? fm.removeItem(at: file)
    }
  }
  @MainActor func resume(
    library: CloudLibrary = .shared, folders: CloudFolders = .shared, local: [Topic] = Topics.local
  ) async {
    guard !busy, let c = library.connection, let owner = c.ownerID else { return }
    let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    for file in files where file.pathExtension == "json" {
      guard let data = try? Data(contentsOf: file), data.count <= 10_000_000,
        let plan = try? JSONDecoder().decode(FolderTransfer.self, from: data), plan.owner == owner,
        plan.origin == c.endpoint, plan.finished != true,
        let source = local.first(where: plan.continues)
      else { continue }
      do {
        if try await move(source, to: plan.target, library: library, folders: folders) {
          await FolderDialogs.adoptSettings(source, target: plan.target, folders: folders, transfers: self)
        }
      } catch let error as TransferNeedsDecision {
        // The next sync clears lastError; this message stays until the user decides.
        let text = error.localizedDescription
        if !folders.messages.contains(text) { folders.notify(text) }
      } catch {
        folders.lastError = error.localizedDescription
      }
    }
  }
}

extension Notification.Name {
  static let folderSyncWorkChanged = Notification.Name("ScreenshotNoteFolderSyncWorkChanged")
}
/// Default and last folder follow the folder after a cloud ↔ local change.
func rememberMoved(_ mapping: [String: String]) {
  for key in ["defaultTopic", "lastTopic"] {
    if let id = UserDefaults.standard.string(forKey: key), let next = mapping[id] {
      UserDefaults.standard.set(next, forKey: key)
    }
  }
}
