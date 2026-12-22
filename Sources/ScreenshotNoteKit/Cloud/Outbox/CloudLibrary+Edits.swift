import Foundation

extension CloudLibrary {
  // A text edit of a cloud session (PATCH) waits in the queue as a file so it is not lost without a network.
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
    // Tag change; in the tag queue (.tag-edits) the text is unchanged and sending is the part being sent.
    var tags: TagChange? = nil
    var sending: TagChange? = nil
    /// Save order of the edit; a newer save during sending (PATCH) is detected and neither overwritten nor deleted.
    var generation: Int? = nil
    /// Like `CloudJob.pageData`.
    var pageData: [String]? = nil
    /// Folder of the session when it was edited; the session index knows a later one. Missing in files of older apps.
    var folder: UUID? = nil
    /// The whole waiting tag change (being sent and newer).
    var allTags: TagChange? {
      let all = (sending ?? TagChange(add: [], remove: [])).then(tags ?? TagChange(add: [], remove: []))
      return all.isEmpty ? nil : all
    }
  }
  var editsDirectory: URL { queue.appendingPathComponent(".edits", isDirectory: true) }
  func readEdit(_ url: URL) -> CloudEdit? {
    guard let data = try? boundedData(url, max: 134_217_728) else { return nil }
    return try? JSONDecoder().decode(CloudEdit.self, from: data)
  }
  func edits() -> [(URL, CloudEdit)] { queuedEdits(in: editsDirectory) }
  /// Edits (or tag edits) of the connected account in a queue directory, oldest file name first.
  func queuedEdits(in directory: URL) -> [(URL, CloudEdit)] {
    guard let c = connection, let owner = c.ownerID else { return [] }
    return
      ((try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))
      ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url in
        guard let edit = readEdit(url), edit.endpoint == c.endpoint, edit.ownerID == owner else { return nil }
        return (url, edit)
      }
  }
  /// Session texts from the draft in edit form.
  static func editFields(_ draft: Draft) -> CloudEdit.Fields {
    // An empty title in an AI folder stays empty so AI can fill it in.
    return CloudEdit.Fields(
      title: DefaultTitle.cloudTitle(draft.title, topic: draft.topic, allowAI: true), comment: draft.comment,
      captions: draft.images.map { draft.imageNotes?[$0] ?? "" })
  }
  /// Waiting text of a session edit; a reopened session shows it instead of the downloaded one.
  func queuedEdit(_ id: UUID) -> CloudEdit.Fields? {
    edits().first { $0.1.sessionID == id && $0.1.fields != $0.1.base }?.1.fields
  }
  /// Saving a reopened cloud session without new screenshots: text only, the images must not change.
  @discardableResult func enqueueEdit(
    _ draft: Draft, root: URL, sessionID: UUID, base shas: [String], original: CloudEdit.Fields, revision: String?,
    draftBase: CloudEdit.Fields? = nil
  ) throws -> Bool {
    try requireAccount()
    guard let c = connection, let owner = c.ownerID else { throw CloudFailure.invalid }
    if stopped(draft.topic?.cloudFolderID, sessionID) { throw Self.stoppedFailure }
    guard draft.images.count == shas.count else {
      throw CloudFailure(
        L("cloud.onlyAddNewScreenshots"))
    }
    try requireFinishedVideoSaves(draft, root: root)
    let changedLayers = try changedVideoLayers(draft, root: root, count: shas.count)
    // The poster of a video whose annotations changed is redrawn in the draft; the one of the session stays.
    for (index, filename) in draft.images.enumerated() where !changedLayers.contains(index) {
      let url = root.appendingPathComponent(filename)
      let raw = try boundedData(url, max: 52_428_800)
      guard
        sessionFingerprint(raw) == shas[index]
          || [true, false].contains(where: {
            (try? cloudImage(url, density: $0)).map(sessionFingerprint) == shas[index]
          })
      else {
        throw CloudFailure(
          L("cloud.onlyAddNewScreenshots"))
      }
    }
    var fields = Self.editFields(draft)
    let policy = draft.topic?.effectiveContextPolicy
    var pageData: [String] = []
    for index in changedLayers {
      let image = root.appendingPathComponent(draft.images[index])
      pageData += captionPageData(image)
      fields.captions[index] = captionWithElements(
        fields.captions[index], image: image,
        pageData: policy.map { $0.includeElements && $0.includeElementText } == true
          && fm.fileExists(atPath: contextSidecars(image)[0].path), areas: true,
        track: hasOutgoingElements(image, policy: policy))
    }
    func valid(_ s: String, _ points: Int, _ bytes: Int) -> Bool {
      !s.contains("\0") && s.unicodeScalars.count <= points && s.utf8.count <= bytes
    }
    guard valid(fields.title, 500, 2000), valid(fields.comment, 100000, 100000),
      fields.captions.allSatisfy(CloudManifest.captionWithinLimits)
    else { throw CloudFailure(L("cloud.sessionTextExceedsCloud")) }
    // The request after JSON escaping must fit the server limit.
    guard
      ((try? JSONSerialization.data(withJSONObject: [
        "title": fields.title, "comment": fields.comment, "captions": fields.captions,
      ]).count) ?? .max) <= CloudManifest.requestLimit
    else { throw CloudFailure(L("cloud.sessionTextExceedsCloud")) }
    let known = cloudRecord(sessionID)
    try enqueueVideoLayers(
      changedLayers, of: draft, root: root, sessionID: sessionID, base: shas, title: fields.title)
    // Deleting attachments only after the text is checked, so an invalid save deletes nothing.
    try enqueueAttachmentRemoval(draft, sessionID: sessionID, known: known, layers: changedLayers)
    let file = editsDirectory.appendingPathComponent(sessionID.uuidString.lowercased() + ".json")
    // An earlier waiting edit keeps the original base for the merge.
    let pending = readEdit(file).flatMap { $0.endpoint == c.endpoint && $0.ownerID == owner ? $0 : nil }
    // The new edit is laid over the waiting one; a field changed again takes the newer text.
    let next = pending.map { Self.overlay(fields, base: draftBase ?? original, onto: $0.fields) } ?? fields
    let base = pending?.base ?? draftBase ?? original
    // Returning to the base while a PATCH is being sent: the server will have the sent text after it, so the return must be sent.
    guard next != base || editsInFlight.contains(sessionID) else {
      try? fm.removeItem(at: file)
      return !changedLayers.isEmpty
    }
    try fm.createDirectory(
      at: editsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var edit = CloudEdit(
      endpoint: c.endpoint, ownerID: owner, sessionID: sessionID, fields: next, revision: pending?.revision ?? revision,
      base: base)
    edit.generation = (pending?.generation ?? 0) + 1
    pageData += pending?.pageData ?? []
    edit.pageData = pageData.isEmpty ? nil : pageData
    edit.folder = draft.topic?.cloudFolderID
    try JSONEncoder().encode(edit).write(to: file, options: .atomic)
    didChange?()
    return true
  }
  /// Fields the user did not change against their base take the value from the waiting edit.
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
  /// Text edits are sent via PATCH; on a change elsewhere they are merged, or stay local with _cloud.md.
  @MainActor func sendEdits(endpoint: CloudEndpoint, token: String) async throws {
    for (file, listed) in edits() {
      // The pass waits for the network on other sessions; the file is reread so the current state (a newer save) decides.
      guard let original = readEdit(file), original.sessionID == listed.sessionID, original.endpoint == listed.endpoint,
        original.ownerID == listed.ownerID
      else { continue }
      if stopped(nil, original.sessionID) {
        if !parkEdit(file, original, reason: Self.stoppedFailure.message) {
          holdUnparked(Self.stoppedFailure, key: "edit:" + original.sessionID.uuidString.lowercased())
        }
        continue
      }
      // The addition commit would overwrite a concurrent PATCH; the edit waits until the addition is uploaded.
      if jobs().contains(where: { $0.1.sessionID == original.sessionID }) { continue }
      let key = "edit:" + original.sessionID.uuidString.lowercased()
      if deferred(key) || cooldown(.edit(original.sessionID)) != nil { continue }
      var edit = original
      let path = "/api/v1/sessions/" + edit.sessionID.uuidString.lowercased()
      // Parked tags returned to the queue belong in the tag queue.
      if let change = edit.allTags {
        do { try enqueueTags(change, sessionID: edit.sessionID, folder: nil, base: edit.base) } catch { continue }
        edit.tags = nil
        edit.sending = nil
        if edit.fields == edit.base {
          try? fm.removeItem(at: file)
          continue
        }
        // An unwritten state does no harm: PATCH deletes the file, otherwise the tags are queued again next time (the merge is idempotent).
        bestEffort("edit queue write") { try JSONEncoder().encode(edit).write(to: file, options: .atomic) }
      }
      // A return to the base saved during an earlier send is sent anyway: that send may have gone through on the server
      // (lost response). A PATCH with the same text changes nothing; with another revision the merge closes the file.
      editsInFlight.insert(edit.sessionID)
      defer { editsInFlight.remove(edit.sessionID) }
      do {
        // Without a revision the server state is loaded first; the server would reject a PATCH with revision null.
        if !CloudManifest.validRevision(edit.revision) {
          guard try await rebaseEdit(&edit, file: file, path: path, endpoint: endpoint, token: token) else { continue }
        }
        for _ in 0..<3 {
          let folder = cloudRecord(edit.sessionID)?.folder.flatMap(UUID.init) ?? edit.folder
          if let pageData = edit.pageData, !cloudElementsAllowed(folder: folder, texts: true) {
            edit.fields.captions = edit.fields.captions.map { withoutPageData($0, pageData) }
          }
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
          case .sessionTrashed: reason = L("cloud.sessionWebTrashEdit")
          // Someone else's team session: the edit stays in the local file and is not sent again.
          case .roleForbidden:
            reason = LF(
              "cloud.library.onlyAuthorAdminEdit",
              edit.fields.title)
          case .notFound:
            reason = L(
              "cloud.sessionEditCouldntUploaded")
          // Rejected content (400, 413 outside the quota) will not succeed on retry.
          default: reason = LF("cloud.library.serverRejectedEditSession", edit.fields.title, failure.message)
          }
          if parkEditOrHold(file, edit, reason: reason, error: failure), cause == .roleForbidden {
            onEditConflict?(edit.sessionID, edit.fields)
          }
        // The edit does not know its folder; plan or storage park only it, not the whole queue.
        case .cooldown:
          let failure = CloudFailure.of(error)
          cooldowns[.edit(edit.sessionID)] = now().addingTimeInterval(
            max(900, failure.retryAfter) + Double.random(in: 0...2))
          if passQuota == nil { passQuota = failure.message }
        default:
          // A bare 404 and 405 (proxy, deploy; the server has PATCH) are transient and get retried.
          let (stop, parkIt) = noteFailure(error, key: key)
          if stop { throw error }
          let message = (error as? CloudFailure)?.message ?? error.localizedDescription
          if parkIt {
            parkEditOrHold(
              file, edit, reason: LF("cloud.uploadingSessionFailedRepeatedly", edit.fields.title, message),
              error: error)
          } else {
            drainFailure = message
          }
        }
      }
    }
  }
  /// Parks the edit and writes the message to lastError; if parking is not written, the edit stays in the queue with a back-off
  /// and the message does not claim it is parked. true = parked.
  @discardableResult private func parkEditOrHold(_ file: URL, _ edit: CloudEdit, reason: String, error: Error) -> Bool {
    if parkEdit(file, edit, reason: reason) {
      lastError = reason
      return true
    }
    holdUnparked(error, key: "edit:" + edit.sessionID.uuidString.lowercased())
    lastError = Self.unparkedReason(edit.fields.title, error)
    return false
  }
  /// The sent edit is done. A newer save during the PATCH stays in the queue with the base and revision from the server.
  private func settleEdit(_ file: URL, sent: CloudEdit, response: Data) {
    guard var current = readEdit(file), current.generation != sent.generation, current.endpoint == sent.endpoint,
      current.ownerID == sent.ownerID
    else {
      bestEffort("edit queue removal") { if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) } }
      return
    }
    let revision = (try? APIEnvelope<RemoteSession>.decode(response))?.revision?.value
    // Without a revision in the response the server state is loaded before the next PATCH (rebase).
    current.base = sent.fields
    current.revision = revision.flatMap { CloudManifest.validRevision($0) ? $0 : nil }
    if current.fields == current.base && current.allTags == nil {
      try? fm.removeItem(at: file)
      return
    }
    bestEffort("edit queue write") { try JSONEncoder().encode(current).write(to: file, options: .atomic) }
  }
  /// The queue file has a newer save than the edit being sent.
  private func editSuperseded(_ file: URL, _ edit: CloudEdit) -> Bool {
    readEdit(file).map { $0.generation != edit.generation } ?? false
  }
  /// Loads the session from the server, merges the edit and takes over the revision; parks the edit on a conflict.
  @MainActor private func rebaseEdit(
    _ edit: inout CloudEdit, file: URL, path: String, endpoint: CloudEndpoint, token: String
  ) async throws -> Bool {
    let remote = try APIEnvelope<RemoteSession>.decode(
      await CloudTransport.shared.request(endpoint, path, token: token, limit: CloudTransport.jsonLimit))
    guard let revision = remote.revision?.value, CloudManifest.validRevision(revision) else {
      throw CloudFailure.invalid
    }
    // A save during loading: the next pass sends the newer edit (merged too); the old one is neither merged nor parked.
    if editSuperseded(file, edit) { return false }
    let theirs = CloudEdit.Fields(title: remote.title, comment: remote.comment, captions: remote.captions)
    guard let merged = Self.merge(edit.fields, base: edit.base, remote: theirs) else {
      // Conflict: the local version stays in the file, the cloud one is downloaded next to it as _cloud.md.
      let reason = LF(
        "cloud.library.sessionChangedElsewhereMeantime",
        edit.fields.title)
      if parkEditOrHold(file, edit, reason: reason, error: CloudFailure(reason, status: 409, code: .sessionChanged)) {
        onEditConflict?(edit.sessionID, edit.fields)
      }
      return false
    }
    // The next merge starts from the server version just loaded.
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
  /// Per-field merge: what only one side changed wins; the same field changed by both is a conflict.
  static func merge(_ local: CloudEdit.Fields, base: CloudEdit.Fields, remote: CloudEdit.Fields) -> CloudEdit.Fields? {
    func pick(_ mine: String, _ old: String, _ theirs: String) -> String? {
      mine == old ? theirs : (theirs == old || theirs == mine ? mine : nil)
    }
    guard let title = pick(local.title, base.title, remote.title),
      let comment = pick(local.comment, base.comment, remote.comment)
    else { return nil }
    // Screenshots were removed (deleted on the web): numbers shifted and positional captions would hit another screenshot.
    // Adding goes only to the end, so positions stay; delete-then-add does not change the count (needs screenshot identity).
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
  /// false: the parked copy was not written and the edit stays in the queue with its failure count (the back-off continues).
  @discardableResult func parkEdit(_ file: URL, _ original: CloudEdit, reason: String) -> Bool {
    // A newer save during sending also contains the sent changes (overlay); that one is parked, not the older copy.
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
    // The parked edit gets the current state, not the original file.
    if bestEffort(
      "parked edit write",
      { try JSONEncoder().encode(edit).write(to: target.appendingPathComponent("edit.json"), options: .atomic) })
    {
      // The edit must not be in both the queue and Parked: without removal from the queue the parked copy is discarded.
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
    writeParkedReason(reason, to: target)
    clearFailure("edit:" + edit.sessionID.uuidString.lowercased())
    didChange?()
    return true
  }
}
