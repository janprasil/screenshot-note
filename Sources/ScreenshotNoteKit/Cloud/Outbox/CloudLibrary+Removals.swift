import CryptoKit
import Foundation

/// Removing screenshot attachments of an already uploaded session (Remove Context on a reopened session).
struct AttachmentRemoval: Codable {
  let endpoint: String
  let ownerID: UUID
  let sessionID: UUID
  var indices: [Int]
  /// Identity of the deleted attachments: sha256 of the screenshot's context and HAR by index at queue time. Before deleting, the index is looked up
  /// in the current session, because deleting a screenshot on the web shifts positions. Without a record (older queue) the index applies.
  struct Target: Codable, Equatable {
    let index: Int
    let sha256: [String]
  }
  var targets: [Target]? = nil
}
/// Attachments that leave with a removed context; the element sidecar of a video carries page selectors and texts too.
private let removalKinds = ["context", "har", "elements"]
/// The item is also known by its annotation layer. That stays: it is sent again without page data (`enqueueVideoLayers`).
private let identityKinds = removalKinds + ["overlay", "annotations"]
extension CloudLibrary {
  private var removalsDirectory: URL { queue.appendingPathComponent(".attachment-removals", isDirectory: true) }
  /// Screenshots of a reopened session with removed context; the attachments are deleted on the server.
  static func removedAttachmentIndices(_ draft: Draft) -> [Int] {
    guard let removed = draft.removedContexts, !removed.isEmpty, let imported = draft.previous?.imported else {
      return []
    }
    return draft.images.enumerated().compactMap {
      imported[$0.element].map(removed.contains) == true ? $0.offset + 1 : nil
    }
  }
  /// `known`: the session before its changed annotation layers left the record. The job of a changed layer (`layers`, from 0)
  /// deletes the element positions itself and finds the item by its image, so an item without another identity is not
  /// deleted by its position.
  func enqueueAttachmentRemoval(_ draft: Draft, sessionID: UUID, known: SessionRecord? = nil, layers: [Int] = [])
    throws
  {
    let record = known ?? cloudRecord(sessionID)
    let indices = Self.removedAttachmentIndices(draft).filter {
      !layers.contains($0 - 1) || Self.removalTargets([$0], record: record) != nil
    }
    guard !indices.isEmpty, let c = connection, let owner = c.ownerID else { return }
    try storeRemoval(
      AttachmentRemoval(
        endpoint: c.endpoint, ownerID: owner, sessionID: sessionID, indices: indices,
        targets: Self.removalTargets(indices, record: record)))
    didChange?()
  }
  func cloudRecord(_ id: UUID) -> SessionRecord? {
    SessionIndex.shared.all.first { $0.isCloud && $0.id == id.uuidString.lowercased() }
  }
  /// sha256 of the downloaded context attachments of screenshots by index (from file fingerprints in the session index).
  fileprivate static func removalTargets(_ indices: [Int], record: SessionRecord?) -> [AttachmentRemoval.Target]? {
    guard let record else { return nil }
    let targets = indices.compactMap { index -> AttachmentRemoval.Target? in
      guard index >= 1, index <= record.images.count else { return nil }
      let stem = ((record.images[index - 1] as NSString).lastPathComponent as NSString).deletingPathExtension
      let shas = record.files.filter {
        (["context.json", "har", videoElementsExtension] + videoLayerExtensions).map { stem + "." + $0 }.contains(
          ($0.key as NSString).lastPathComponent)
      }.map(\.value).sorted()
      return shas.isEmpty ? nil : AttachmentRemoval.Target(index: index, sha256: shas)
    }
    return targets.isEmpty ? nil : targets
  }
  /// The queue file belongs to a session and account: the same session in two accounts (team) has two files and nothing is overwritten.
  /// An older file named only by session is taken over when it belongs to the same account.
  private func removalFile(_ removal: AttachmentRemoval) -> URL {
    let lower = removal.sessionID.uuidString.lowercased()
    let account = SHA256.hash(data: Data((removal.endpoint + "|" + removal.ownerID.uuidString).utf8)).prefix(6).map {
      String(format: "%02x", $0)
    }.joined()
    let file = removalsDirectory.appendingPathComponent(lower + "-" + account + ".json")
    let legacy = removalsDirectory.appendingPathComponent(lower + ".json")
    if !fm.fileExists(atPath: file.path), let old = readRemoval(legacy), old.endpoint == removal.endpoint,
      old.ownerID == removal.ownerID
    {
      bestEffort("removal queue rename") { try fm.moveItem(at: legacy, to: file) }
    }
    return file
  }
  /// Writes a deletion to the queue and merges it with a waiting deletion of the same account.
  func storeRemoval(_ removal: AttachmentRemoval) throws {
    try fm.createDirectory(
      at: removalsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let file = removalFile(removal)
    var merged = removal
    if let pending = readRemoval(file), pending.endpoint == removal.endpoint, pending.ownerID == removal.ownerID {
      merged.indices = Array(Set(pending.indices + removal.indices)).sorted()
      // Each identity stays separate even if two share a position (screenshots moved between saves);
      // an index without identity (older queue) stays positional.
      var targets = pending.targets ?? []
      for target in removal.targets ?? [] where !targets.contains(target) { targets.append(target) }
      merged.targets = targets.isEmpty ? nil : targets
    }
    try JSONEncoder().encode(merged).write(to: file, options: .atomic)
  }
  func removals() -> [(URL, AttachmentRemoval)] {
    guard let c = connection else { return [] }
    return ((try? fm.contentsOfDirectory(at: removalsDirectory, includingPropertiesForKeys: nil)) ?? []).filter {
      $0.pathExtension == "json"
    }.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { file in
      readRemoval(file).flatMap { $0.endpoint == c.endpoint && $0.ownerID == c.ownerID ? (file, $0) : nil }
    }
  }
  func readRemoval(_ file: URL) -> AttachmentRemoval? {
    (try? boundedData(file, max: 1_048_576)).flatMap { try? JSONDecoder().decode(AttachmentRemoval.self, from: $0) }
  }
  /// Current screenshot with the deleted attachments by sha256 in the session detail, loaded just before deleting; nil = the attachments are no longer on the server.
  /// The screenshot with the most matching attachments wins; on a tie the original position, otherwise the nearest lower one (deleting on the web shifts down).
  @MainActor private func currentImage(
    _ item: AttachmentRemoval, _ target: AttachmentRemoval.Target, endpoint: CloudEndpoint, token: String
  ) async throws -> RemoteNote.Image? {
    let remote = try APIEnvelope<RemoteNote>.decode(
      await CloudTransport.shared.request(
        endpoint, "/api/v1/sessions/" + item.sessionID.uuidString.lowercased(), token: token,
        limit: CloudTransport.jsonLimit))
    let wanted = Set(target.sha256)
    let scored = remote.images.map { image in
      (
        image.index,
        Set((image.attachments ?? []).filter { identityKinds.contains($0.kind) }.map(\.sha256)).intersection(
          wanted
        ).count
      )
    }.filter { $0.1 > 0 }
    guard let best = scored.map(\.1).max() else { return nil }
    let top = scored.filter { $0.1 == best }.map(\.0)
    let index = top.contains(target.index) ? target.index : (top.filter { $0 < target.index }.max() ?? top[0])
    return remote.images.first { $0.index == index }
  }
  /// Deleting attachments waits for the upload of an addition to the same session. Only a verified API 404 is final (neither attachment nor session is on the server).
  /// A bare 404, trash (409 session_trashed) and concurrency (409 job_conflict) retry with a back-off; 400 and 403 park the deletion (Parked…).
  @MainActor func sendRemovals(endpoint: CloudEndpoint, connection c: CloudConnection) async throws {
    for (file, item) in removals() {
      if stopped(nil, item.sessionID) {
        try? fm.removeItem(at: file)
        continue
      }
      if jobs().contains(where: { $0.1.sessionID == item.sessionID }) { continue }
      let key = removalKey(file)
      if deferred(key) { continue }
      do {
        // The identity is looked up in the current session before each screenshot; nil = the attachments are no longer on the server, nothing is deleted.
        // An index without identity (older queue) is deleted by position.
        let identified = Set((item.targets ?? []).map(\.index))
        var positions: [(Int, AttachmentRemoval.Target?)] = (item.targets ?? []).map { ($0.index, $0) }
        positions += item.indices.filter { !identified.contains($0) }.map { ($0, nil) }
        for (index, identity) in positions where (1...30).contains(index) {
          var target = index
          var headers: [String: String] = [:]
          if let identity {
            guard let image = try await currentImage(item, identity, endpoint: endpoint, token: c.token) else {
              continue
            }
            target = image.index
            // Bound to the video: when the item moves meanwhile, the web refuses and the next one keeps its attachments.
            headers["x-video-sha256"] = image.attachments?.first { $0.kind == "video" }?.sha256
          }
          for kind in removalKinds {
            do {
              _ = try await CloudTransport.shared.request(
                endpoint, "/api/v1/sessions/\(item.sessionID.uuidString.lowercased())/attachments/\(target)/\(kind)",
                method: "DELETE", token: c.token, headers: headers)
            } catch  where OutboxPolicy.disposition(for: error, operation: .removal) == .done {
              // The position is past the end: the item moved, or the session is gone. The next lookup tells.
              if identity != nil { throw CloudFailure(error.localizedDescription, status: 409, code: .jobConflict) }
            }
          }
        }
        settleRemoval(file, sent: item)
        clearFailure(key)
      } catch {
        switch OutboxPolicy.disposition(for: error, operation: .removal) {
        // The session is verifiably gone (404 of the detail or the deletion): the attachments went with it.
        case .done:
          settleRemoval(file, sent: item)
          clearFailure(key)
        // A rejection (invalid request, someone else's session, device without permission) will not succeed on retry; the attachments stay on the server.
        case .park:
          let failure = CloudFailure.of(error)
          let reason =
            failure.isRoleForbidden
            ? LF(
              "cloud.library.onlyAuthorAdminRemove",
              sessionTitle(item.sessionID))
            : LF(
              "cloud.library.serverRefusedRemovePage", sessionTitle(item.sessionID), failure.message)
          if !parkRemoval(file, item, reason: reason) { holdUnparked(failure, key: key) }
          // Device without permission: the app checks the connection state right away, as with the other queues.
          if failure.isDeviceForbidden { onDeviceForbidden?(c.token) }
        default:
          let (stop, parkIt) = noteFailure(error, key: key)
          if stop { throw error }
          if parkIt {
            let reason = LF(
              "cloud.library.removingPageContextSession", sessionTitle(item.sessionID),
              (error as? CloudFailure)?.message ?? error.localizedDescription)
            if !parkRemoval(file, item, reason: reason) { holdUnparked(error, key: key) }
          }
        }
      }
    }
  }
  /// Title of a cloud session from the index (for queue messages without their own text).
  func sessionTitle(_ id: UUID) -> String {
    let lower = id.uuidString.lowercased()
    let title =
      SessionIndex.shared.all.first { $0.isCloud && $0.id == lower }?.title.trimmingCharacters(
        in: .whitespacesAndNewlines) ?? ""
    return title.isEmpty ? L("common.untitledSession") : title
  }
  /// Parks an attachment deletion; if parking fails, it stays in the queue and the message says so. true = parked.
  @discardableResult private func parkRemoval(_ file: URL, _ item: AttachmentRemoval, reason: String) -> Bool {
    guard let target = try? parkedLocation("removal-" + item.sessionID.uuidString.lowercased()),
      bestEffort(
        "parked removal write",
        {
          try fm.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
          try JSONEncoder().encode(item).write(to: target.appendingPathComponent("removal.json"), options: .atomic)
        })
    else {
      lastError = LF(
        "cloud.library.pageContextRemovalSession",
        sessionTitle(item.sessionID))
      return false
    }
    lastError = reason
    writeParkedReason(reason, to: target)
    settleRemoval(file, sent: item)
    clearFailure(removalKey(file))
    didChange?()
    return true
  }
  /// A sent (or parked) deletion is closed; indexes added to the queue during sending stay in it.
  private func settleRemoval(_ file: URL, sent: AttachmentRemoval) {
    // The file disappeared meanwhile or belongs to another account (account switch during sending): it stays as is.
    guard var current = readRemoval(file), current.endpoint == sent.endpoint, current.ownerID == sent.ownerID,
      current.sessionID == sent.sessionID
    else { return }
    // The sent identities are done; a new identity at the same position (queued during sending) stays.
    let sentTargets = sent.targets ?? []
    current.targets = current.targets?.filter { !sentTargets.contains($0) }
    if current.targets?.isEmpty == true { current.targets = nil }
    let identified = Set((current.targets ?? []).map(\.index))
    current.indices = current.indices.filter { !sent.indices.contains($0) || identified.contains($0) }
    if current.indices.isEmpty {
      bestEffort("removal queue removal") { try fm.removeItem(at: file) }
      return
    }
    // An unwritten remainder must not disappear: the file stays whole and the sent ones are looked up again next time (an identity without a match deletes nothing).
    bestEffort("removal queue write") { try JSONEncoder().encode(current).write(to: file, options: .atomic) }
  }
}
