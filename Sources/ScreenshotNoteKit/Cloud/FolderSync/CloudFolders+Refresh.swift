import Foundation

extension CloudFolders {
  /// folders: only these cloud folders (after saving a screenshot); nil = all.
  @MainActor func refresh(_ connection: CloudConnection?, folders: Set<UUID>? = nil) async {
    if syncing {
      if let folders { againFolders.formUnion(folders) } else { againAll = true }
      return
    }
    var scope = folders
    var next = connection
    while true {
      // A full pass covers earlier deferred requests too.
      if scope == nil {
        againAll = false
        againFolders = []
      }
      await refreshPass(next, folders: scope)
      guard againAll || !againFolders.isEmpty else { return }
      // After an error with a back-off the deferred request waits for the next pass.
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
    // An error of one folder in a limited pass does not delay other folders; a global back-off only on 401/429 or an error outside folders.
    var folderOnly = false
    // Only originals from before this pass: a session uploaded during it is in the next lists.
    let waiting = folders == nil ? outbox?.videoJobs().map(\.0) ?? [] : []
    do {
      // Teams from /me; a team that disappeared hides its folders before anything is downloaded.
      var libraries = try await self.libraries(endpoint: endpoint, token: c.token, owner: owner)
      // Up to 200 folders with templates and descriptions; limit with headroom.
      let data = try await request(endpoint, "/api/v1/folders", c.token, 33_554_432)
      guard currentConnection()?.token == c.token else { throw CloudFailure.invalid }
      let remote = try APIEnvelope<[RemoteFolder]>.decode(data)
      // A vanished team folder can mean leaving the team right after /me; /me is checked again.
      let teamIDs: Set<UUID> = Set((libraries ?? []).filter(\.isTeam).map(\.id))
      let listed: Set<[UUID]> = Set(remote.map { [$0.id, $0.owner_id ?? owner] })
      if records.contains(where: { record in
        mine(record) && record.isTeam && record.unavailable != true && record.remoteDeleted != true
          && teamIDs.contains(record.owner) && !listed.contains([record.id, record.owner])
      }) {
        libraries = try await self.libraries(endpoint: endpoint, token: c.token, owner: owner)
      }
      let allowed = Set([owner] + (libraries ?? []).filter(\.isTeam).map(\.id))
      // A folder of a team no longer accessible (race with /me) is skipped in this pass.
      try accept(
        remote.map { $0.record(owner: owner, origin: c.endpoint) }.filter { allowed.contains($0.owner) },
        libraries: libraries)
      // Only a pass of all folders clears another folder's error; a folder waiting for its back-off brings it back.
      let previousError = lastError
      if folders == nil { lastError = nil }
      // Global default title (app setting) only in the shared instance, before downloading because of file names.
      if self === CloudFolders.shared { await syncDefaultTitle(c) }
      // An error of one folder does not stop the others; the first one is reported.
      var failure: Error?
      var complete = folders == nil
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
          // An older server does not know the trash; without a trash list the trash is not synced.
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
          if let cloud = error as? CloudFailure, [401, 429].contains(cloud.status) {
            complete = false
            break
          }
        }
      }
      if complete {
        outbox?.sweepVideoJobs(
          waiting,
          waits: { id in
            self.topics.contains { topic in
              topic.cloudFolderID == id && topic.savesLocally
                && (id.map(self.failedFolders.contains) == true || self.isMissing(topic)
                  || Topics.volumeMissing(topic.folder))
            }
          }, known: { id in SessionIndex.shared.all.contains { $0.isCloud && $0.id == id.uuidString.lowercased() } })
      }
      if let failure {
        folderOnly = folders != nil
        throw failure
      }
      // A folder still waiting for its back-off stays among the failed ones.
      if folders == nil { failedFolders = failedFolders.filter { (folderRetryAt[$0] ?? .distantPast) > now() } }
      // Success of all previously failed folders clears the error and back-off.
      if failedFolders.isEmpty {
        lastError = nil
        failures = 0
        retryAt = .distantPast
      }
    } catch {
      lastError =
        (error as? CloudFailure)?.message
        ?? L("cloud.folders.notSyncCloudFolders")
      // Server or network trouble extends the back-off (Retry-After takes precedence); a single bad session does not.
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
      // A removed device returns 403 device_forbidden; the pairing endpoint checks the state.
      if cloud?.isDeviceForbidden == true { onDeviceForbidden?(c.token) }
    }
  }
  /// Uploading to the personal cloud works with a plan or trial; an unknown state blocks nothing.
  var personalCloudAllowed: Bool {
    guard let access, access.owner == currentConnection()?.ownerID, let cloud = access.cloud else { return true }
    return cloud.upload_allowed
  }
  /// Personal library plan from /me for the active account; nil = unknown, older server or billing off.
  var personalCloudAccess: CloudAccess? {
    guard let access, access.owner == currentConnection()?.ownerID else { return nil }
    return access.cloud
  }
  /// Plan state from /me obtained elsewhere (upload queue); teams stay from the last response.
  func noteAccess(owner: UUID, cloud: CloudAccess?, requestedAt: Date) {
    access = (owner, cloud, access?.owner == owner ? access!.teams : [])
    onAccess?(cloud, requestedAt)
  }
  /// Moving to the cloud makes sense with a personal plan or a managed team.
  var canMoveToCloud: Bool {
    personalCloudAllowed || (access.map { $0.owner == currentConnection()?.ownerID && !$0.teams.isEmpty } ?? false)
  }
  /// Teams from /me where the user may create folders (owner/admin).
  @MainActor func manageableTeams() async throws -> [CloudLibraryRef] {
    guard let c = currentConnection(), let account = c.ownerID, let endpoint = CloudEndpoint(c.endpoint) else {
      return []
    }
    return (try await libraries(endpoint: endpoint, token: c.token, owner: account) ?? []).filter {
      $0.isTeam && LibraryRole.manages($0.role)
    }
  }
  /// Libraries from /me; a missing field (older server) is nil = personal only.
  @MainActor private func libraries(endpoint: CloudEndpoint, token: String, owner: UUID) async throws
    -> [CloudLibraryRef]?
  {
    let requestedAt = Date()
    let me = try APIEnvelope<CloudOwner>.decode(await request(endpoint, "/api/v1/me", token, 524288))
    guard currentConnection()?.token == token, me.id == owner else { throw CloudFailure.invalid }
    access = (owner, me.cloud, me.libraries?.filter { $0.isTeam && LibraryRole.manages($0.role) } ?? [])
    onAccess?(me.cloud, requestedAt)
    outbox?.readWeb(me)
    guard let list = me.libraries else { return nil }
    guard list.count <= 100, Set(list.map(\.id)).count == list.count,
      list.allSatisfy({
        LibraryKind(rawValue: $0.kind) != nil && ($0.isTeam || $0.id == owner)
          && ($0.name?.unicodeScalars.count ?? 0) <= 100
      })
    else { throw CloudFailure.invalid }
    return list
  }
  /// Before deleting on a 404 in a team folder, checks that the team is still in /me; otherwise the folder is hidden.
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
  @MainActor private func notes(_ topic: Topic, state: String?, endpoint: CloudEndpoint, token: String) async throws
    -> [RemoteNoteList.Note]
  {
    var page = 1
    var notes: [RemoteNoteList.Note] = []
    while page <= 10000 {
      guard currentConnection()?.token == token else { throw CloudFailure.invalid }
      // A team folder is also narrowed to the team library.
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
  @MainActor private func reconcile(
    _ topic: Topic, active input: [RemoteNoteList.Note], trashed listed: [RemoteNoteList.Note]?,
    endpoint: CloudEndpoint, token: String
  ) async throws {
    guard isCurrent(topic, token: token), let folderID = topic.cloudFolderID else { throw CloudFailure.invalid }
    let base = try Topics.checkedDestination(topic.folder)
    let index = SessionIndex.shared
    var active = input
    var trashed = listed
    // An unavailable root (deleted, unmounted disk, permissions) is not synced so no empty directory appears; the user gets a notice.
    let identity = itemIdentity(base)
    let readableRoot = identity != nil && (try? fm.contentsOfDirectory(atPath: base.path)) != nil
    if !readableRoot && !index.cloudRecords(base: base, folder: folderID).isEmpty {
      try markMissing(topic, true)
      return
    }
    // Unmounted disk: an empty folder is not downloaded, otherwise it would be created on the system disk.
    if !readableRoot && Topics.volumeMissing(base.path) { return }
    localMoves.removeAll()
    // New folder with subfolders: the root is created right away so sessions go straight to their place.
    if !readableRoot, topic.subfolders?.isEmpty == false {
      try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    }
    let orphans = fm.fileExists(atPath: base.path) ? applySubfolders(topic, base: base) : []
    // Directories of deleted subfolders are cleaned up only after the trash is processed.
    defer { removeOrphans(orphans, base: base) }
    // A session no longer active on the web (trash, deletion) does not wait for a trash from this Mac.
    // A trash confirmed by the list (the POST response was lost) takes over the copy the user put in .trash; no second copy is made.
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
        // The trash list did not load (trashed == nil): the wait stays and is decided in the next pass.
        else if trashed != nil {
          record.trashPending = nil
          index.put(record)
        }
      }
    }
    if trashed != nil {
      // A session the user moved back from .trash is restored on the server too.
      for record in index.cloudRecords(base: base, folder: folderID) where record.trashed == true {
        guard let id = UUID(uuidString: record.id), let found = userRestored(record, base: base) else { continue }
        do {
          _ = try await send(endpoint, "/api/v1/sessions/" + record.id + "/restore", "POST", token, Data("{}".utf8))
        } catch let failure as CloudFailure where failure.notFoundReason != nil {
          // Only a known 404 reason drops the record; an unknown reason and a 404 without the API envelope (proxy, deploy) are retried next time.
          switch failure.notFoundReason {
          case .unknown?, nil: continue
          case .retention?:
            index.remove(record)
            notify(
              LF(
                "cloud.folders.sessionCantRestoredCloudCopy",
                record.title))
          case .deleted?, .blocked?: index.remove(record)
          }
          continue
        }  // Someone else's team session cannot be restored; the files stay and it is not retried.
        catch let failure as CloudFailure where failure.isRoleForbidden {
          index.remove(record)
          notify(
            LF(
              "cloud.folders.sessionCantRestoredCloudTeam",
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
      // A session in no list whose detail returns 404 was deleted permanently.
      let known = Set((active + (trashed ?? [])).map { $0.id.uuidString.lowercased() })
      var checks = 0
      var member: Bool?
      var retained = 0
      var blocked = 0
      // Notify even when the loop ends early (error, team loss).
      // Several batches of 20 checks give one message in the window; the system notification is replaced.
      defer {
        if retained > 0 {
          let text = LF(
            "cloud.cloudCopyDeletedAfter",
            topic.displayName)
          if !messages.contains(text) { notify(text) }
          onRetained?(topic)
        }
        if blocked > 0 {
          let text = LF(
            "cloud.folders.sessionNotAvailableCloud", topic.displayName
          )
          if !messages.contains(text) { notify(text) }
        }
      }
      // Never-checked ones first, then the longest unchecked; index order decides ties.
      // Sessions that left the index are dropped from the check memory.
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
          // Deleted after the subscription ended: local files stay where they are, nothing is moved or deleted.
          case .retention?:
            guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
            if keepAfterRetention(record, base: base) { retained += 1 }
          // Content blocked: files only go to .trash, nothing is deleted (not even what is already in the trash).
          case .blocked?:
            guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
            if retain(record, base: base) { blocked += 1 }
          // Only a 404 not_found from the API without a reason means permanent deletion.
          case .deleted?:
            if member == nil { member = try await stillMember(topic, endpoint: endpoint, token: token) }
            // Losing the team is not a deletion: nothing is deleted or moved.
            guard member == true else { return }
            guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
            purge(record, base: base)
          // Unknown reason or a 404 without the API envelope (proxy, deploy): nothing is deleted or moved; retried next time.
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
      // An unknown root is new only when no known session is in it; otherwise the usual move detection runs.
      let saved = index.root(base)
      let fresh =
        saved == nil
        && index.cloudRecords(base: base, folder: folderID).filter { $0.trashed != true }.allSatisfy {
          !fm.fileExists(atPath: $0.file)
        }
      if (saved != nil && saved != identity) || fresh || isMissing(topic) {
        // Replaced, returned or new root: this pass deletes nothing and missing sessions are downloaded again.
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
    // Hand-edited tags are queued before downloading overwrites the file.
    if readableRoot { captureTagEdits(topic, base: base) }
    var failure: Error?
    if topic.combined {
      func materialize() async throws {
        try await materializeCombined(
          active, trashed: trashed ?? [], topic: topic, base: base, endpoint: endpoint, token: token)
      }
      try await materialize()
      var placed = false
      for item in active where try await placeOriginals(item.id, base: base) { placed = true }
      if placed { try await materialize() }
    } else {
      // An error of one session does not stop downloading the others.
      // New sessions oldest first, so file times match the screenshot order; the date is read only for new ones.
      let baseKey = SessionIndex.key(base)
      let indexed = Set(index.all.filter { $0.isCloud && $0.base == baseKey }.map(\.id))
      let isNew = { (item: RemoteNoteList.Note) in !indexed.contains(item.id.uuidString.lowercased()) }
      let fresh = active.enumerated().filter { isNew($0.element) }
      let ordered =
        active.filter { !isNew($0) }
        + fresh.map { (serverSortTime($0.element.created_at) ?? .infinity, $0.offset, $0.element) }
        .sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
      for item in ordered {
        do {
          try await download(item, topic: topic, base: base, endpoint: endpoint, token: token)
          if try await placeOriginals(item.id, base: base) {
            try await download(item, topic: topic, base: base, endpoint: endpoint, token: token)
          }
        } catch {
          failure = failure ?? error
          guard isCurrent(topic, token: token) else { throw error }
        }
      }
      flatten(topic, base: base)
      for item in trashed ?? [] { trashSeparate(item.id, base: base) }
    }
    // A root created by the first download is remembered right away so its replacement can be detected.
    if index.root(base) == nil, let created = itemIdentity(base) { index.setRoot(base, created) }
    // Local notes in a cloud directory lose the old markers only after the cloud files are rewritten.
    migrateLegacyMarkers(
      in: base, skip: [topic.combinedFile, (topic.combinedFile as NSString).deletingPathExtension + "_cloud.md"])
    if let failure { throw failure }
  }
}
