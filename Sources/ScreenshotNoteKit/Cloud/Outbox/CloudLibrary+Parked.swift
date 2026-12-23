import Foundation

extension CloudLibrary {
  private var conflictsDirectory: URL { queue.appendingPathComponent(".conflicts", isDirectory: true) }
  func parkedLocation(_ name: String) throws -> URL {
    try fm.createDirectory(
      at: conflictsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return conflictsDirectory.appendingPathComponent(
      uniqueName(name + "-" + String(Int(now().timeIntervalSince1970))) {
        fm.fileExists(atPath: self.conflictsDirectory.appendingPathComponent($0).path)
      }, isDirectory: true)
  }
  // Parked and orphaned queue items: always visible with Try Again / Save Locally / Discard.
  struct ParkedItem {
    enum Kind { case upload, addition, edit, removal }
    let url: URL
    let kind: Kind
    let sessionID: UUID
    let title: String
    let reason: String?
    // An item of another account or without a connection stayed in the queue.
    let stranded: Bool
    let retryable: Bool
  }
  func belongs(_ endpoint: String, _ owner: UUID) -> Bool {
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
    // The queue of another account (or after disconnecting) is not uploaded, but must not disappear from view.
    let videos = videoJobs().filter(\.1.holdsOriginals).map(\.0)
    for directory in entries() + videos {
      if let job = readJob(directory, strict: false), !belongs(job.endpoint, job.ownerID) {
        result.append(
          ParkedItem(
            url: directory, kind: job.manifest.base_images == nil ? .upload : .addition, sessionID: job.sessionID,
            title: job.manifest.title, reason: nil, stranded: true, retryable: false))
      }
    }
    for file in [editsDirectory, tagsDirectory].flatMap({
      (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
    }) {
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
  /// Moves an item that could not be saved locally to Parked (Parked…).
  func parkStopped(_ item: ParkedItem) throws {
    if item.kind == .edit {
      guard let edit = readEdit(editFile(item)) else { throw CloudFailure.invalid }
      guard parkEdit(editFile(item), edit, reason: Self.stoppedFailure.message) else {
        throw CloudFailure(L("cloud.library.editNotSetAside"))
      }
      return
    }
    guard let job = readJob(item.url, strict: false) else { throw CloudFailure.invalid }
    try park(item.url, job, reason: Self.stoppedFailure.message)
  }
  /// Waiting uploads, additions and edits of one cloud folder; folder sessions by ID from the index.
  func folderQueue(folder: UUID, sessions: Set<UUID>) -> [ParkedItem] {
    var result: [ParkedItem] = []
    // Also a session already in the cloud whose original waits for the download, which will not come.
    let originals = videoJobs().filter { $0.1.holdsOriginals && belongs($0.1.endpoint, $0.1.ownerID) }
    for (url, job) in jobs() + originals
    where job.manifest.folder_id == folder || sessions.contains(job.sessionID) {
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
  /// Waiting and parked attachment deletions of the folder's sessions; after sync stops they are no longer sent.
  func folderRemovals(sessions: Set<UUID>) -> [URL] {
    removals().filter { sessions.contains($0.1.sessionID) }.map(\.0)
      + parkedItems.filter { $0.kind == .removal && sessions.contains($0.sessionID) }.map(\.url)
  }
  func dropRemovals(_ files: [URL]) {
    for file in files { try? fm.removeItem(at: file) }
    didChange?()
  }
  /// Text of a waiting edit (for writing to the local file).
  func editFields(_ item: ParkedItem) -> CloudEdit.Fields? {
    item.kind == .edit ? readEdit(editFile(item))?.fields : nil
  }
  /// Returns a parked item to the queue and resets its errors.
  func retryParked(_ item: ParkedItem) throws {
    guard item.retryable, !item.stranded else { throw CloudFailure.invalid }
    let lower = item.sessionID.uuidString.lowercased()
    if item.kind == .removal {
      // Waiting deletions of the same session are merged; indexes are not duplicated.
      guard let removal = readRemoval(item.url.appendingPathComponent("removal.json")) else {
        throw CloudFailure.invalid
      }
      // Stopped sync would drop the deletion from the queue; it stays parked.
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
        throw CloudFailure(L("cloud.library.editAlreadyWaiting"))
      }
      try fm.createDirectory(
        at: editsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try fm.moveItem(at: editFile(item), to: target)
      if item.url != editFile(item) { try? fm.removeItem(at: item.url) }
    } else {
      let target = queue.appendingPathComponent(lower, isDirectory: true)
      guard !fm.fileExists(atPath: target.path) else {
        throw CloudFailure(L("cloud.previousAdditionSessionWaiting"))
      }
      try? fm.removeItem(at: item.url.appendingPathComponent("reason.txt"))
      try fm.moveItem(at: item.url, to: target)
    }
    clearFailure("job:" + lower)
    clearFailure("edit:" + lower)
    retryAt = .distantPast
    didChange?()
  }
  /// Saves the item content as a local session to the chosen directory and removes the item from the queue.
  /// An item with a missing file is saved without it, stays and throws.
  /// `onlyAdded`: for an addition only the new screenshots (the original session is already on disk).
  @discardableResult func saveParkedLocally(_ item: ParkedItem, to folder: URL, onlyAdded: Bool = false) throws -> URL {
    // Deleting attachments has nothing to save.
    if item.kind == .removal { throw CloudFailure.invalid }
    if item.kind == .edit {
      guard let edit = readEdit(editFile(item)) else { throw CloudFailure.invalid }
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
      let file = folder.appendingPathComponent(
        uniqueName(readableSessionName(edit.fields.title, created: Date())) {
          fm.fileExists(atPath: folder.appendingPathComponent($0 + ".md").path)
        } + ".md")
      // An edit carries only text; captions stay in screenshot order.
      let captions = edit.fields.captions.enumerated().filter { !$0.element.isEmpty }.map {
        "\($0.offset+1). " + $0.element
      }.joined(separator: "\n\n")
      // Parked tags are applied to the last known session tags.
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
    // The page context went through the policy of its cloud folder when the job was made; the export adds no other limit.
    // The switches of the Mac parts apply again; a folder with the context off, also one without a policy, has them off.
    // So do the ones behind the names of clicked elements, on the steps only: the element positions stay whole.
    var policy = ContextPolicy()
    policy.includeBodies = true
    var names = ContextPolicy()
    if let folder = job.manifest.folder_id {
      let current = CloudContextPolicies.effective(folder)
      policy.includeApp = current.enabled && current.includeApp
      policy.includeImageText = current.enabled && current.includeImageText
      policy.includeSteps = current.enabled && current.includeSteps
      names.includeElementText = current.enabled && current.includeTargetNames
    }
    let topic = Topic(
      id: "", name: "", detail: "", folder: "", combined: false, combinedFile: "", contextPolicy: policy)
    var draft = Draft(
      images: [], comment: job.manifest.comment, title: job.manifest.title, topic: topic, imageNotes: [:])
    var complete = true
    let skip = onlyAdded ? (job.manifest.base_images ?? 0) : 0
    for (image, caption) in zip(job.manifest.images, job.manifest.captions) where image.index > skip {
      let name = "\(image.index).png"
      try fm.copyItem(at: item.url.appendingPathComponent(name), to: work.appendingPathComponent(name))
      draft.images.append(name)
      if !caption.isEmpty { draft.imageNotes?[name] = caption }
      // Everything the job holds goes back next to the poster, otherwise it would be lost.
      let poster = work.appendingPathComponent(name)
      if try !exportVideo(image.index, of: job, in: item.url, to: poster) { complete = false }
      for side in (job.sent ?? []) + (job.attachments ?? []) where side.index == image.index && side.isContext {
        let file = item.url.appendingPathComponent(side.filename)
        guard fm.fileExists(atPath: file.path) else {
          complete = false
          continue
        }
        let target = contextSidecars(poster)[side.kind == "har" ? 1 : 0]
        guard !fm.fileExists(atPath: target.path) else { continue }
        if side.kind == "har" {
          try fm.copyItem(at: file, to: target)
        } else {
          guard let context = outgoingContext(try Data(contentsOf: file), policy: names, text: { $0 }) else { continue }
          guard fm.createFile(atPath: target.path, contents: context, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path])
          }
        }
        draft.contexts = (draft.contexts ?? [:]).merging([name: name + ".context.json"]) { $1 }
      }
    }
    try finish(draft, root: work, dest: folder, keepsText: true)
    guard complete else { throw CloudFailure(LF("cloud.library.savedIncomplete", job.manifest.title)) }
    try discardParked(item, permanently: true)
    return folder
  }
  /// Discards the item (to the macOS Trash); content saved locally is deleted right away.
  func discardParked(_ item: ParkedItem, permanently: Bool = false) throws {
    if permanently { try fm.removeItem(at: item.url) } else { try recycle(item.url) }
    let lower = item.sessionID.uuidString.lowercased()
    // Best effort: the server releases the upload's slot and reserved space now; on failure it frees them after 30 idle minutes.
    // Only a new session of this account and server: an addition's job is the session, another device may be extending it.
    if item.kind == .upload, item.retryable, let c = connection,
      let endpoint = CloudEndpoint(c.endpoint)
    {
      Task {
        _ = try? await CloudTransport.shared.request(
          endpoint, "/api/v1/uploads/" + lower, method: "DELETE", token: c.token)
      }
    }
    clearFailure("job:" + lower)
    clearFailure("edit:" + lower)
    clearRemovalFailures(lower)
    didChange?()
  }
}
/// The reason shown in Parked items; if it cannot be written, the item is parked without one.
func writeParkedReason(_ reason: String, to target: URL) {
  bestEffort("parked reason write") {
    try Data(reason.utf8).write(to: target.appendingPathComponent("reason.txt"), options: .atomic)
  }
}
