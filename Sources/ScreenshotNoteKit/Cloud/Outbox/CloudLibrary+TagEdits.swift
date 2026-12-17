import Foundation

extension CloudLibrary {
  /// Added and removed tags; a later change of the same tag wins.
  struct TagChange: Codable, Equatable {
    var add: [String]
    var remove: [String]
    var isEmpty: Bool { add.isEmpty && remove.isEmpty }
    /// A follow-up change; a tag added and removed again before sending disappears from the request.
    func then(_ next: TagChange) -> TagChange {
      let add = Set(add).subtracting(next.remove).union(Set(next.add).subtracting(remove))
      let remove = Set(remove).subtracting(next.add).union(Set(next.remove).subtracting(self.add))
      return TagChange(add: add.sorted(), remove: remove.subtracting(add).sorted())
    }
    /// Tags after applying the change to the list from the server.
    func applied(to tags: [String]) -> [String] { sortedTags(Array(Set(tags).subtracting(remove).union(add))) }
  }
  /// A tag change from .md in the queue has the same format as an edit (for Parked and stopping sync).
  typealias TagEdit = CloudEdit
  var tagsDirectory: URL { queue.appendingPathComponent(".tag-edits", isDirectory: true) }
  private func tagFile(_ id: UUID) -> URL { tagsDirectory.appendingPathComponent(id.uuidString.lowercased() + ".json") }
  func tagEdits() -> [(URL, TagEdit)] { queuedEdits(in: tagsDirectory) }
  /// Waiting tag changes of a session in apply order (for rendering .md with merged tags).
  func queuedTags(_ id: UUID) -> [TagChange] {
    guard let c = connection, let owner = c.ownerID, let edit = readEdit(tagFile(id)), edit.endpoint == c.endpoint,
      edit.ownerID == owner
    else { return [] }
    return [edit.sending, edit.tags].compactMap { $0 }.filter { !$0.isEmpty }
  }
  /// A tag change from .md goes to the queue; offline it waits and retries. The part being sent is not merged.
  @discardableResult func enqueueTags(_ change: TagChange, sessionID: UUID, folder: UUID?, base: CloudEdit.Fields)
    throws -> Bool
  {
    try requireAccount()
    guard let c = connection, let owner = c.ownerID else { throw CloudFailure.invalid }
    if stopped(folder, sessionID) { throw Self.stoppedFailure }
    let file = tagFile(sessionID)
    var next =
      readEdit(file).flatMap { $0.endpoint == c.endpoint && $0.ownerID == owner ? $0 : nil }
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
  /// Tags go via PATCH /tags; the part being sent first, newer changes wait for the next pass.
  @MainActor func sendTags(endpoint: CloudEndpoint, token: String) async throws {
    for (file, _) in tagEdits() {
      // The queue may have changed meanwhile; the item is read just before sending.
      guard let original = readEdit(file) else { continue }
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
          // Older web: the tag limit comes as 409 resource_limit with a generic text.
          let failure =
            rejected.status == 409 && rejected.has(.resourceLimit)
            ? rejected.withMessage(CloudTransport.message(.tagLimit, status: 409)) : rejected
          let reason: String
          switch cause {
          case .notFound:
            reason = L(
              "cloud.sessionEditCouldntUploaded")
          case .sessionTrashed: reason = L("cloud.sessionWebTrashEdit")
          case .roleForbidden:
            reason = LF(
              "cloud.tags.onlyAuthorAdminChange",
              entry.fields.title)
          default: reason = LF("cloud.tags.serverRejectedTagsSession", entry.fields.title, failure.message)
          }
          // An unparked change stays in the queue with a back-off and a message that does not claim it is in Parked.
          guard parkTagEdit(file, entry, change, reason: reason) else {
            holdUnparked(failure, key: key)
            lastError =
              cause == .notFound || cause == .sessionTrashed
              ? Self.unparkedReason(entry.fields.title, failure)
              : LF("cloud.tags.serverRejectedTagsSession", entry.fields.title, failure.message)
            continue
          }
          clearFailure(key)
          guard cause != .notFound && cause != .sessionTrashed else { continue }
          // A newer change refers to the state without the rejected tags; the server would reject removing them again.
          if var current = readEdit(file), let next = current.tags {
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
            let reason = LF("cloud.uploadingSessionFailedRepeatedly", entry.fields.title, message)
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
  /// The sent part is done; newer changes stay in the queue.
  private func settleTags(_ file: URL) {
    guard var current = readEdit(file) else { return }
    current.sending = nil
    if current.tags == nil {
      try? fm.removeItem(at: file)
    } else {
      bestEffort("tag queue write") { try JSONEncoder().encode(current).write(to: file, options: .atomic) }
    }
  }
  /// Parks the tag change being sent; newer changes stay in the queue.
  @discardableResult private func parkTagEdit(_ file: URL, _ entry: TagEdit, _ change: TagChange, reason: String)
    -> Bool
  {
    var parked = CloudEdit(
      endpoint: entry.endpoint, ownerID: entry.ownerID, sessionID: entry.sessionID, fields: entry.fields, revision: nil,
      base: entry.fields)
    parked.tags = change
    // Without a saved parked copy the change stays in the queue and the message does not claim it is in Parked.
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
    writeParkedReason(reason, to: target)
    lastError = reason
    settleTags(file)
    onTagsRejected?(entry.sessionID, change)
    return true
  }

}
