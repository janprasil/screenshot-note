import Foundation

extension CloudFolders {
  /// Directories of the mapped tree including .trash; images and hidden items are skipped.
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
      // A nested folder (older configuration) is not searched.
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
  /// A moved or renamed session directory by xattr, file identity or fingerprint.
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
  /// Locally deleted sessions go to the web Trash; a rename only updates the index.
  @MainActor func propagateLocalDeletions(
    _ topic: Topic, active: [RemoteNoteList.Note], base: URL, endpoint: CloudEndpoint, token: String
  ) async throws -> [RemoteNoteList.Note] {
    let index = SessionIndex.shared
    let folderID = topic.cloudFolderID!
    let stamp = now().timeIntervalSince1970
    let trash = SessionIndex.key(trashURL(base)) + "/"
    let activeIDs = Set(active.map { $0.id.uuidString.lowercased() })
    // A team member sends only their own sessions to the Trash; deleting someone else's stays on this Mac only.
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
        notify(
          LF(
            "cloud.folders.deletionsFolderStayMac",
            topic.displayName))
      }
    }
    let records = index.cloudRecords(base: base, folder: folderID).filter {
      $0.trashed != true && activeIDs.contains($0.id) && ($0.stem != nil) == topic.combined
    }
    guard !records.isEmpty else { return active }
    // Combined files of the root and subfolders; a whole deleted file is only generated again.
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
    // Session markers in directories of nested folders (up to depth 3).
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
        // A block moved to another subfolder that is not written yet is not a deletion.
        if record.length == 0 && record.hash.isEmpty { continue }
        guard let text = texts[record.file] else { continue }
        let lines = Set((text as String).components(separatedBy: "\n"))
        present =
          locateSession(record, in: text, avoid: []) != nil
          || record.images.contains { containsImageLink(text as String, $0) }
          || (!record.heading.isEmpty && lines.contains(record.heading))
      } else if isRoot(record, base) {
        // Flat session: only its Markdown is searched in the whole tree, never the whole directory.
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
        // Markdown the user moved to .trash.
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
          // A rename or move inside the folder only rewrites the path in the index.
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
        // A session in another directory than the cloud has it: a move from Finder (only with the server tree and a known subfolder).
        if !topic.combined, topic.subfolders != nil, resolved(record.subfolder, base: base) {
          let actual = home(record, base: base)
          let expected = container(record.subfolder, base: base)
          if SessionIndex.key(actual) != SessionIndex.key(expected), !SessionIndex.key(actual).hasPrefix(trash) {
            moves.append((record, actual))
          }
        }
        continue
      }
      // A move into a nested folder's directory is not a deletion; the session stays local only.
      if record.keptLocal != true, nestedTags().contains(record.id) {
        record.keptLocal = true
        record.missingSince = record.missingSince ?? stamp
        record.held = nil
        record.askDelete = nil
        record.confirmed = nil
        index.put(record)
        continue
      }
      // A deletion that stayed local only is not sent again.
      if record.keptLocal == true { continue }
      // Unsent session changes take precedence; the deletion waits, but the session is not downloaded again.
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
    // A bulk disappearance is sent only after confirmation.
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
    // A deletion from disk (not a move to .trash) is confirmed first, unless the folder turned that off.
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
    // A session in .trash waits to be trashed on the web: download does not bring it back to the folder;
    // the trash request is sent in the next pass.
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
      // A pending trash after a transient error retries with a back-off, not on every pass.
      if record.trashPending != nil, let retry = trashRetry[record.id], retry.next > stamp {
        keepPendingTrash(record, location)
        continue
      }
      do {
        _ = try await send(endpoint, "/api/v1/sessions/" + record.id + "/trash", "POST", token, Data("{}".utf8))
        trashRetry[record.id] = nil
      }  // Only a verified API 404 drops the record; a bare 404 is retried in the next pass.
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
        // A rejected request (400, 413) or a device without access (401, 403) will not succeed on retry: the session is downloaded back as before.
        let kind = CloudLibrary.classify(error)
        let denied = [401, 403].contains((error as? CloudFailure)?.status ?? 0)
        if kind != .permanent && !denied {
          // Back-off 15 s, then doubling up to an hour, from when the error arrived; Retry-After takes precedence.
          let count = (trashRetry[record.id]?.count ?? 0) + 1
          trashRetry[record.id] = (
            count,
            now().timeIntervalSince1970
              + max((error as? CloudFailure)?.retryAfter ?? 0, min(3600, 15 * pow(2, Double(min(count, 9) - 1))))
          )
          keepPendingTrash(record, location)
        }
        // A previously pending trash gives up after a permanent error, otherwise the session would be stuck in .trash.
        else if record.trashPending != nil {
          trashRetry[record.id] = nil
          var next = record
          next.trashPending = nil
          index.put(next)
        }
        // Rate limit or lost connection: the rest of the batch waits for the next pass.
        if kind == .stop && !denied { stopBatch = true }
        continue
      }
      guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
      let next = adoptLocalTrash(record, location: location, topic: topic, base: base)
      index.put(next)
      removed.insert(record.id)
      // Without a prompt the message goes to a system notification with a Restore action; otherwise to the state in the Cloud window.
      if !ask && location == nil && record.confirmed != true, let post = onTrashedQuietly {
        post(next, topic)
      } else {
        notify(LF("cloud.sessionMovedWebTrash", record.title))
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
  /// Session confirmed in the web trash: the index takes over its location in .trash (for a root session with its images).
  func adoptLocalTrash(_ record: SessionRecord, location: URL?, topic: Topic, base: URL) -> SessionRecord {
    var next = record
    next.missingSince = nil
    next.held = nil
    next.confirmed = nil
    next.trashPending = nil
    if !topic.combined, isRoot(record, base), let location {
      // Root session: its images go to .trash with the Markdown.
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
  /// Sessions deleted from disk waiting for confirmation, by folder.
  var deletePrompts: [(Topic, [SessionRecord])] {
    let asking = SessionIndex.shared.all.filter { $0.askDelete == true && $0.held != true }
    return topics.compactMap { topic in
      let list = asking.filter { Self.inFolder($0, topic) }
      return list.isEmpty ? nil : (topic, list)
    }
  }
  /// Answer to the prompt: to the web Trash, or download again; optionally do not ask next time.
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
  /// Delete from the session window. The server allows only the author or a team owner or admin (role_forbidden);
  /// the download that follows moves the local copy to .trash, and the web Trash can restore it.
  @MainActor func trashSession(_ id: UUID, folder: UUID?) async throws {
    guard let c = currentConnection(), let endpoint = CloudEndpoint(c.endpoint) else {
      throw CloudFailure(L("session.deleteNeedsSignIn"))
    }
    do {
      _ = try await send(
        endpoint, "/api/v1/sessions/" + id.uuidString.lowercased() + "/trash", "POST", c.token, Data("{}".utf8))
    } catch let failure as CloudFailure where failure.isConfirmedNotFound {
      // Already gone from the cloud: the download below removes the local copy.
    } catch let failure as CloudFailure where failure.isRoleForbidden {
      throw failure.withMessage(L("session.deleteOnlyAuthorAdmin"))
    }
    await refresh(c, folders: folder.map { [$0] })
  }
  /// Restore from a notification: POST /restore and a new download.
  @MainActor @discardableResult func restoreFromNotification(_ id: UUID) async -> Bool {
    guard let c = currentConnection(), let endpoint = CloudEndpoint(c.endpoint) else { return false }
    do {
      _ = try await send(
        endpoint, "/api/v1/sessions/" + id.uuidString.lowercased() + "/restore", "POST", c.token, Data("{}".utf8))
    } catch {
      notify((error as? CloudFailure)?.message ?? error.localizedDescription)
      return false
    }
    await refresh(c)
    return true
  }
  /// Folders with a held bulk deletion.
  var heldFolders: [(Topic, Int)] {
    let held = SessionIndex.shared.all.filter { $0.held == true }
    return topics.compactMap { topic in
      let count = held.filter { Self.inFolder($0, topic) }.count
      return count > 0 ? (topic, count) : nil
    }
  }
  /// Confirms the move to the Trash, or downloads the sessions again.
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
}
