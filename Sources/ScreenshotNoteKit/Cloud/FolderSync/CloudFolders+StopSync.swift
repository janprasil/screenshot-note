import Foundation

extension CloudFolders {
  /// Disconnect on this Mac: the folder stays in the cloud, the local copy is not downloaded.
  /// The index stays so a new mapping to the same directory does not create duplicates.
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
  /// Session IDs of the folder from the index (for the queue).
  func sessionIDs(_ topic: Topic) -> Set<UUID> {
    Set(SessionIndex.shared.all.filter { Self.inFolder($0, topic) }.compactMap { UUID(uuidString: $0.id) })
  }
  /// Record of a folder whose sync this Mac ended, by the local copy.
  private func stoppedRecord(_ local: Topic) -> Int? {
    records.firstIndex {
      mine($0) && $0.stopped == true && $0.id == local.formerCloudFolderID && $0.owner == local.formerCloudOwnerID
        && $0.origin == local.formerCloudOrigin
    }
  }
  /// Local copy of a folder whose sync this Mac ended; the cloud folder still exists.
  func isStopped(_ local: Topic) -> Bool { local.cloudFolderID == nil && stoppedRecord(local) != nil }
  /// Stop syncing on this Mac: a local folder takes over the local files, the cloud stays unchanged.
  /// The session index stays so turning sync back on matches sessions by ID. Returns the local folder (nil without a directory).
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
      // A team folder stays as a detached copy with the team name.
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
    // Pending deletions from disk are dropped; none of them should go to the cloud anymore.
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
  /// Deletes from the cloud a personal folder whose sync this Mac ended (30 days in the web Trash); local files stay.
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
  /// The cloud folder disappeared: the local copy stops being its copy, so it is uploaded whole next time.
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
  /// Puts the folder back into the stopped state after a failed reconnect.
  func restopStopped(_ local: Topic) {
    guard
      let i = records.firstIndex(where: {
        mine($0) && $0.id == local.formerCloudFolderID && $0.owner == local.formerCloudOwnerID
          && $0.origin == local.formerCloudOrigin && $0.folder.isEmpty
      })
    else { return }
    // A failure is logged; the folder then stays on as after a successful reconnect.
    var updated = records
    updated[i].stopped = true
    bestEffort("stopped folder restore") { try persist(updated) }
  }
  /// The queue job belongs to a folder whose sync this Mac ended (by folder, otherwise by session in the index).
  func isStopped(folder: UUID?, session: UUID) -> Bool {
    let ids = Set(records.filter { mine($0) && $0.stopped == true }.map(\.id))
    guard !ids.isEmpty else { return false }
    if let folder { return ids.contains(folder) }
    let lower = session.uuidString.lowercased()
    return SessionIndex.shared.all.contains {
      $0.id == lower && $0.isCloud && ($0.folder.flatMap(UUID.init(uuidString:)).map(ids.contains) ?? false)
    }
  }
  /// Turns sync back on for a local copy: the cloud folder returns and is matched through reconnecting.
  func resumeStopped(_ local: Topic) throws {
    guard let i = stoppedRecord(local) else { throw CloudFailure.invalid }
    var updated = records
    updated[i].stopped = nil
    try persist(updated)
  }
  /// Directories of other folders inside the root (earlier nesting); sync and deletion do not go into them.
  func nestedRoots(_ base: URL) -> Set<String> {
    Set(
      otherTopics.filter(\.savesLocally).compactMap { try? Topics.checkedDestination($0.folder) }.filter {
        Topics.inside($0, base)
      }.map { SessionIndex.key($0) })
  }
  /// Files the app wrote: session Markdown, its images (in the root and subfolders) and generated copies.
  func knownFiles(_ directory: URL) -> Set<String> {
    let key = SessionIndex.key(directory)
    let nested = nestedRoots(directory)
    var known = Set<String>()
    func add(_ url: URL) { if fm.fileExists(atPath: url.path) { known.insert(SessionIndex.key(url)) } }
    // Files of a nested folder belong to it, not to this folder.
    func foreign(_ path: String) -> Bool { nested.contains { path.hasPrefix($0 + "/") } }
    for record in SessionIndex.shared.all
    where record.file.hasPrefix(key + "/") && !record.file.hasPrefix(key + "/.trash/") && !foreign(record.file) {
      let markdown = URL(fileURLWithPath: record.file)
      let parent = markdown.deletingLastPathComponent()
      add(markdown)
      // A flat session has images in the shared assets/, an older subfolder in its own.
      let flat = record.flat == true || SessionIndex.key(parent) == key
      // Images are in assets/ next to the Markdown (root and subfolder).
      for image in record.images {
        let directory = parent.appendingPathComponent("assets")
        add(directory.appendingPathComponent(image))
        for file in assetContextFiles(directory, image) { add(file) }
        // Video: the MP4 and files in the frames folder belong to the session.
        let video = assetVideoFiles(directory, image)
        add(video[0])
        add(assetElementsFile(directory, image))
        for file in assetVideoLayer(directory, image).all + [assetClicksFile(directory, image)] { add(file) }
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
  /// Regular files of the tree without hidden items (including .trash).
  private func regularFiles(_ url: URL) -> [URL] {
    guard
      let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
    else { return [] }
    return walker.compactMap { $0 as? URL }.filter {
      (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
    }
  }
  /// What goes to the Trash: a subfolder with only app files as a whole, otherwise individual known files.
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
        inside.allSatisfy({ known.contains(SessionIndex.key($0)) }), !hasForeignHiddenItems(child)
      {
        items.append(child)
      } else {
        items += inside.filter { known.contains(SessionIndex.key($0)) }
      }
    }
    return items
  }
  /// The directory (recursively, also assets/ and subfolders) contains files the app does not know, or hidden items like .git.
  func hasUnknownFiles(_ path: String) -> Bool {
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    let known = knownFiles(directory)
    return regularFiles(directory).contains { !known.contains(SessionIndex.key($0)) }
      || hasForeignHiddenItems(directory, trash: true)
  }
  /// The whole directory goes to the Trash only without foreign files; otherwise only the app files are moved.
  func recycleFolder(_ path: String) throws {
    guard !path.isEmpty, fm.fileExists(atPath: path) else { return }
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    // Never the whole directory with a nested folder inside.
    if !hasUnknownFiles(path), nestedRoots(directory).isEmpty {
      try recycle(directory)
      return
    }
    for item in knownItems(directory) { try recycle(item) }
    let assets = directory.appendingPathComponent("assets")
    if let left = try? fm.contentsOfDirectory(atPath: assets.path), left.allSatisfy({ $0 == ".DS_Store" }) {
      try recycle(assets)
    }
  }
  /// Local folders that used to belong to this account's cloud and whose folder is still on the web.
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
  /// Reconnecting: local sessions are uploaded through the existing move path, cloud ones are downloaded.
  @MainActor func repair(
    _ source: Topic, library: CloudLibrary = .shared, transfers: FolderTransfers = .shared,
    ask: (([TransferProblem]) async -> Bool)? = nil
  ) async throws -> Bool {
    guard
      let target = topics.first(where: { $0.cloudFolderID != nil && $0.cloudFolderID == source.formerCloudFolderID })
    else { throw CloudFailure.invalid }
    // After reconnecting each session is compared with the cloud again, so differing versions get _cloud.md.
    let former = source.formerCloudFolderID!.uuidString.lowercased()
    let index = SessionIndex.shared
    index.batch {
      for var record in index.all where record.isCloud && record.folder == former && record.digest != nil {
        record.digest = nil
        record.updated = nil
        index.put(record)
      }
    }
    let done = try await transfers.move(source, to: target, library: library, folders: self, ask: ask)
    if done { await FolderDialogs.adoptSettings(source, target: target, folders: self, transfers: transfers) }
    return done
  }
  /// Deletes the cloud folder (30 days in the web Trash) and moves the local directory to the macOS Trash.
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
      throw CloudFailure(L("cloud.folders.serverDoesntSupportDeleting"), status: 404)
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
  /// The local folder disappears from the app and its directory goes to the macOS Trash.
  func deleteLocalFolder(_ topic: Topic) throws {
    guard topic.cloudFolderID == nil else { throw CloudFailure.invalid }
    try recycleFolder(topic.folder)
    try saveLocal(storedLocal().filter { $0.id != topic.id })
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
}
