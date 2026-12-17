import Foundation

extension CloudLibrary {
  /// Přidané a odebrané štítky; pozdější změna stejného štítku vyhrává.
  struct TagChange: Codable, Equatable {
    var add: [String]
    var remove: [String]
    var isEmpty: Bool { add.isEmpty && remove.isEmpty }
    /// Navazující změna; štítek přidaný a zase odebraný před odesláním z požadavku zmizí.
    func then(_ next: TagChange) -> TagChange {
      let add = Set(add).subtracting(next.remove).union(Set(next.add).subtracting(remove))
      let remove = Set(remove).subtracting(next.add).union(Set(next.remove).subtracting(self.add))
      return TagChange(add: add.sorted(), remove: remove.subtracting(add).sorted())
    }
    /// Štítky po použití změny na seznam ze serveru.
    func applied(to tags: [String]) -> [String] { sortedTags(Array(Set(tags).subtracting(remove).union(add))) }
  }
  /// Změna štítků z .md ve frontě má stejný formát jako úprava (kvůli Odloženým a ukončení synchronizace).
  typealias TagEdit = CloudEdit
  var tagsDirectory: URL { queue.appendingPathComponent(".tag-edits", isDirectory: true) }
  private func tagFile(_ id: UUID) -> URL { tagsDirectory.appendingPathComponent(id.uuidString.lowercased() + ".json") }
  private func readTagEdit(_ url: URL) -> TagEdit? { readEdit(url) }
  func tagEdits() -> [(URL, TagEdit)] {
    guard let c = connection, let owner = c.ownerID else { return [] }
    return
      ((try? fm.contentsOfDirectory(at: tagsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))
      ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url in
        guard let edit = readTagEdit(url), edit.endpoint == c.endpoint, edit.ownerID == owner else { return nil }
        return (url, edit)
      }
  }
  /// Čekající změny štítků relace v pořadí použití (pro vykreslení .md se sloučenými štítky).
  func queuedTags(_ id: UUID) -> [TagChange] {
    guard let c = connection, let owner = c.ownerID, let edit = readTagEdit(tagFile(id)), edit.endpoint == c.endpoint,
      edit.ownerID == owner
    else { return [] }
    return [edit.sending, edit.tags].compactMap { $0 }.filter { !$0.isEmpty }
  }
  /// Změna štítků z .md jde do fronty; offline počká a opakuje se. Odesílaná část se nesčítá.
  @discardableResult func enqueueTags(_ change: TagChange, sessionID: UUID, folder: UUID?, base: CloudEdit.Fields)
    throws -> Bool
  {
    try requireAccount()
    guard let c = connection, let owner = c.ownerID else { throw CloudFailure.invalid }
    if stopped(folder, sessionID) { throw Self.stoppedFailure }
    let file = tagFile(sessionID)
    var next =
      readTagEdit(file).flatMap { $0.endpoint == c.endpoint && $0.ownerID == owner ? $0 : nil }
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
  /// Štítky jdou PATCHem /tags; nejdřív odesílaná část, novější změny počkají na další průchod.
  @MainActor func sendTags(endpoint: CloudEndpoint, token: String) async throws {
    for (file, _) in tagEdits() {
      // Fronta se mezitím mohla změnit; položka se čte až těsně před odesláním.
      guard let original = readTagEdit(file) else { continue }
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
          // Starší web: limit štítků přijde jako 409 resource_limit s obecným textem.
          let failure =
            rejected.status == 409 && rejected.has(.resourceLimit)
            ? rejected.withMessage(CloudTransport.message(.tagLimit, status: 409)) : rejected
          let reason: String
          switch cause {
          case .notFound:
            reason = L(
              "Úpravu relace se nepodařilo nahrát: relace v cloudu už neexistuje. Úprava zůstala odložená ve frontě.")
          case .sessionTrashed: reason = L("Relace je na webu v koši. Úprava zůstala odložená ve frontě.")
          case .roleForbidden:
            reason = LF(
              "Štítky relace „%@“ v týmové složce smí měnit jen autor nebo správce. Změna je v Odložených.",
              entry.fields.title)
          default: reason = LF("Server odmítl štítky relace „%@“: %@", entry.fields.title, failure.message)
          }
          // Neodložená změna zůstává ve frontě s odstupem a hláškou, která netvrdí, že je v Odložených.
          guard parkTagEdit(file, entry, change, reason: reason) else {
            holdUnparked(failure, key: key)
            lastError =
              cause == .notFound || cause == .sessionTrashed
              ? Self.unparkedReason(entry.fields.title, failure)
              : LF("Server odmítl štítky relace „%@“: %@", entry.fields.title, failure.message)
            continue
          }
          clearFailure(key)
          guard cause != .notFound && cause != .sessionTrashed else { continue }
          // Novější změna se vztahuje ke stavu bez odmítnutých štítků; jejich odebrání by server znovu odmítl.
          if var current = readTagEdit(file), let next = current.tags {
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
            let reason = LF("Nahrání relace „%@“ opakovaně selhalo: %@", entry.fields.title, message)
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
  /// Odeslaná část je hotová; novější změny ve frontě zůstanou.
  private func settleTags(_ file: URL) {
    guard var current = readTagEdit(file) else { return }
    current.sending = nil
    if current.tags == nil {
      try? fm.removeItem(at: file)
    } else {
      bestEffort("tag queue write") { try JSONEncoder().encode(current).write(to: file, options: .atomic) }
    }
  }
  /// Odloží odesílanou změnu štítků; novější změny ve frontě zůstanou.
  @discardableResult private func parkTagEdit(_ file: URL, _ entry: TagEdit, _ change: TagChange, reason: String)
    -> Bool
  {
    var parked = CloudEdit(
      endpoint: entry.endpoint, ownerID: entry.ownerID, sessionID: entry.sessionID, fields: entry.fields, revision: nil,
      base: entry.fields)
    parked.tags = change
    // Bez uložené odložené kopie zůstane změna ve frontě a hláška netvrdí, že je v Odložených.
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
    bestEffort("parked reason write") {
      try Data(reason.utf8).write(to: target.appendingPathComponent("reason.txt"), options: .atomic)
    }
    lastError = reason
    settleTags(file)
    onTagsRejected?(entry.sessionID, change)
    return true
  }

}
