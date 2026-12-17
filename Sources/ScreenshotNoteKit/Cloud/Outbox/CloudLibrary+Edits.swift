import Foundation

extension CloudLibrary {
  // Úprava textu cloudové relace (PATCH) čeká ve frontě jako soubor, aby se neztratila bez sítě.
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
    // Změna štítků; ve frontě štítků (.tag-edits) je text beze změny a sending je právě odesílaná část.
    var tags: TagChange? = nil
    var sending: TagChange? = nil
    /// Pořadí uložení úpravy; novější uložení během odesílání (PATCH) se pozná a nepřepíše ani nesmaže.
    var generation: Int? = nil
    /// Celá čekající změna štítků (odesílaná a novější).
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
  /// Texty relace z konceptu ve tvaru úpravy.
  static func editFields(_ draft: Draft) -> CloudEdit.Fields {
    // Prázdný název v AI složce zůstane prázdný, aby ho AI mohla doplnit.
    return CloudEdit.Fields(
      title: DefaultTitle.cloudTitle(draft.title, topic: draft.topic, allowAI: true), comment: draft.comment,
      captions: draft.images.map { draft.imageNotes?[$0] ?? "" })
  }
  /// Čekající text úpravy relace; znovu otevřená relace ho zobrazí místo staženého.
  func queuedEdit(_ id: UUID) -> CloudEdit.Fields? {
    edits().first { $0.1.sessionID == id && $0.1.fields != $0.1.base }?.1.fields
  }
  /// Uložení znovu otevřené cloudové relace bez nových snímků: jen text, obrázky se nesmí změnit.
  @discardableResult func enqueueEdit(
    _ draft: Draft, root: URL, sessionID: UUID, base shas: [String], original: CloudEdit.Fields, revision: String?,
    draftBase: CloudEdit.Fields? = nil
  ) throws -> Bool {
    try requireAccount()
    guard let c = connection, let owner = c.ownerID else { throw CloudFailure.invalid }
    if stopped(draft.topic?.cloudFolderID, sessionID) { throw Self.stoppedFailure }
    guard draft.images.count == shas.count else {
      throw CloudFailure(
        L("U cloudové relace lze jen přidávat nové snímky. Původní snímky nelze upravit, odebrat ani přeřadit."))
    }
    for (index, filename) in draft.images.enumerated() {
      let url = root.appendingPathComponent(filename)
      let raw = try boundedData(url, max: 52_428_800)
      guard
        sessionFingerprint(raw) == shas[index]
          || [true, false].contains(where: {
            (try? cloudImage(url, density: $0)).map(sessionFingerprint) == shas[index]
          })
      else {
        throw CloudFailure(
          L("U cloudové relace lze jen přidávat nové snímky. Původní snímky nelze upravit, odebrat ani přeřadit."))
      }
    }
    let fields = Self.editFields(draft)
    func valid(_ s: String, _ points: Int, _ bytes: Int) -> Bool {
      !s.contains("\0") && s.unicodeScalars.count <= points && s.utf8.count <= bytes
    }
    guard valid(fields.title, 500, 2000), valid(fields.comment, 100000, 100000),
      fields.captions.allSatisfy(CloudManifest.captionWithinLimits)
    else { throw CloudFailure(L("Text relace překračuje cloudový limit. Lokální data zůstávají zachovaná.")) }
    // Požadavek po JSON escapování musí projít serverovým stropem.
    guard
      ((try? JSONSerialization.data(withJSONObject: [
        "title": fields.title, "comment": fields.comment, "captions": fields.captions,
      ]).count) ?? .max) <= CloudManifest.requestLimit
    else { throw CloudFailure(L("Text relace překračuje cloudový limit. Lokální data zůstávají zachovaná.")) }
    // Mazání příloh až po ověření textu, aby neplatné uložení nic nesmazalo.
    try enqueueAttachmentRemoval(draft, sessionID: sessionID)
    let file = editsDirectory.appendingPathComponent(sessionID.uuidString.lowercased() + ".json")
    // Dřívější čekající úprava si drží původní základ pro sloučení.
    let pending = readEdit(file).flatMap { $0.endpoint == c.endpoint && $0.ownerID == owner ? $0 : nil }
    // Nová úprava se položí na čekající; pole změněné znovu vyhrává novější text.
    let next = pending.map { Self.overlay(fields, base: draftBase ?? original, onto: $0.fields) } ?? fields
    let base = pending?.base ?? draftBase ?? original
    // Vrácení na základ během odesílání PATCH: server po něm bude mít odesílaný text, takže se návrat musí poslat.
    guard next != base || editsInFlight.contains(sessionID) else {
      try? fm.removeItem(at: file)
      return false
    }
    try fm.createDirectory(
      at: editsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var edit = CloudEdit(
      endpoint: c.endpoint, ownerID: owner, sessionID: sessionID, fields: next, revision: pending?.revision ?? revision,
      base: base)
    edit.generation = (pending?.generation ?? 0) + 1
    try JSONEncoder().encode(edit).write(to: file, options: .atomic)
    didChange?()
    return true
  }
  /// Pole, která uživatel oproti svému základu nezměnil, převezmou hodnotu z čekající úpravy.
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
  /// Úpravy textu se pošlou PATCHem; při změně jinde se sloučí, nebo zůstanou místní s _cloud.md.
  @MainActor func sendEdits(endpoint: CloudEndpoint, token: String) async throws {
    for (file, listed) in edits() {
      // Průchod čeká na síť u jiných relací; soubor se čte znovu, aby rozhodoval aktuální stav (novější uložení).
      guard let original = readEdit(file), original.sessionID == listed.sessionID, original.endpoint == listed.endpoint,
        original.ownerID == listed.ownerID
      else { continue }
      if stopped(nil, original.sessionID) {
        if !parkEdit(file, original, reason: Self.stoppedFailure.message) {
          holdUnparked(Self.stoppedFailure, key: "edit:" + original.sessionID.uuidString.lowercased())
        }
        continue
      }
      // Commit doplnění by souběžný PATCH přepsal; úprava počká, až se doplnění nahraje.
      if jobs().contains(where: { $0.1.sessionID == original.sessionID }) { continue }
      let key = "edit:" + original.sessionID.uuidString.lowercased()
      if deferred(key) || cooldown(.edit(original.sessionID)) != nil { continue }
      var edit = original
      let path = "/api/v1/sessions/" + edit.sessionID.uuidString.lowercased()
      // Odložené štítky vrácené do fronty patří do fronty štítků.
      if let change = edit.allTags {
        do { try enqueueTags(change, sessionID: edit.sessionID, folder: nil, base: edit.base) } catch { continue }
        edit.tags = nil
        edit.sending = nil
        if edit.fields == edit.base {
          try? fm.removeItem(at: file)
          continue
        }
        // Nezapsaný stav neublíží: PATCH soubor smaže, jinak se štítky příště zařadí znovu (sloučení je idempotentní).
        bestEffort("edit queue write") { try JSONEncoder().encode(edit).write(to: file, options: .atomic) }
      }
      // Návrat na základ uložený během dřívějšího odesílání se pošle i tak: odesílání mohlo na serveru proběhnout
      // (ztracená odpověď). PATCH se stejným textem nic nezmění, při jiné revizi sloučení soubor uzavře.
      editsInFlight.insert(edit.sessionID)
      defer { editsInFlight.remove(edit.sessionID) }
      do {
        // Bez revize se nejdřív načte stav serveru; PATCH s revizí null by server odmítl.
        if !CloudManifest.validRevision(edit.revision) {
          guard try await rebaseEdit(&edit, file: file, path: path, endpoint: endpoint, token: token) else { continue }
        }
        for _ in 0..<3 {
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
          case .sessionTrashed: reason = L("Relace je na webu v koši. Úprava zůstala odložená ve frontě.")
          // Cizí týmová relace: úprava zůstane v místním souboru a znovu se neposílá.
          case .roleForbidden:
            reason = LF(
              "Relaci „%@“ v týmové složce smí upravit jen autor nebo správce. Úprava zůstala jen v místním souboru.",
              edit.fields.title)
          case .notFound:
            reason = L(
              "Úpravu relace se nepodařilo nahrát: relace v cloudu už neexistuje. Úprava zůstala odložená ve frontě.")
          // Odmítnutý obsah (400, 413 mimo kvótu) se opakováním nespraví.
          default: reason = LF("Server odmítl úpravu relace „%@“: %@", edit.fields.title, failure.message)
          }
          if parkEditOrHold(file, edit, reason: reason, error: failure), cause == .roleForbidden {
            onEditConflict?(edit.sessionID, edit.fields)
          }
        // Úprava nezná složku; tarif nebo úložiště odloží jen ji, ne celou frontu.
        case .cooldown:
          let failure = CloudFailure.of(error)
          cooldowns[.edit(edit.sessionID)] = now().addingTimeInterval(
            max(900, failure.retryAfter) + Double.random(in: 0...2))
          if passQuota == nil { passQuota = failure.message }
        default:
          // Holá 404 a 405 (proxy, nasazení; PATCH server má) jsou přechodné a zkusí se znovu.
          let (stop, parkIt) = noteFailure(error, key: key)
          if stop { throw error }
          let message = (error as? CloudFailure)?.message ?? error.localizedDescription
          if parkIt {
            parkEditOrHold(
              file, edit, reason: LF("Nahrání relace „%@“ opakovaně selhalo: %@", edit.fields.title, message),
              error: error)
          } else {
            drainFailure = message
          }
        }
      }
    }
  }
  /// Odloží úpravu a hlášku zapíše do lastError; když se odložení nezapíše, úprava zůstane ve frontě s odstupem
  /// a hláška netvrdí, že je odložená. true = odloženo.
  @discardableResult private func parkEditOrHold(_ file: URL, _ edit: CloudEdit, reason: String, error: Error) -> Bool {
    if parkEdit(file, edit, reason: reason) {
      lastError = reason
      return true
    }
    holdUnparked(error, key: "edit:" + edit.sessionID.uuidString.lowercased())
    lastError = Self.unparkedReason(edit.fields.title, error)
    return false
  }
  /// Odeslaná úprava je hotová. Novější uložení během PATCH zůstane ve frontě se základem a revizí podle serveru.
  private func settleEdit(_ file: URL, sent: CloudEdit, response: Data) {
    guard var current = readEdit(file), current.generation != sent.generation, current.endpoint == sent.endpoint,
      current.ownerID == sent.ownerID
    else {
      bestEffort("edit queue removal") { if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) } }
      return
    }
    let revision = (try? APIEnvelope<RemoteSession>.decode(response))?.revision?.value
    // Bez revize z odpovědi se před dalším PATCH načte stav serveru (rebase).
    current.base = sent.fields
    current.revision = revision.flatMap { CloudManifest.validRevision($0) ? $0 : nil }
    if current.fields == current.base && current.allTags == nil {
      try? fm.removeItem(at: file)
      return
    }
    bestEffort("edit queue write") { try JSONEncoder().encode(current).write(to: file, options: .atomic) }
  }
  /// Soubor fronty má novější uložení, než je odesílaná úprava.
  private func editSuperseded(_ file: URL, _ edit: CloudEdit) -> Bool {
    readEdit(file).map { $0.generation != edit.generation } ?? false
  }
  /// Načte relaci ze serveru, sloučí úpravu a převezme revizi; při střetu úpravu odloží.
  @MainActor private func rebaseEdit(
    _ edit: inout CloudEdit, file: URL, path: String, endpoint: CloudEndpoint, token: String
  ) async throws -> Bool {
    let remote = try APIEnvelope<RemoteSession>.decode(
      await CloudTransport.shared.request(endpoint, path, token: token, limit: CloudTransport.jsonLimit))
    guard let revision = remote.revision?.value, CloudManifest.validRevision(revision) else {
      throw CloudFailure.invalid
    }
    // Uložení během načítání: příští průchod pošle novější úpravu (i se sloučením), stará se neslučuje ani neodkládá.
    if editSuperseded(file, edit) { return false }
    let theirs = CloudEdit.Fields(title: remote.title, comment: remote.comment, captions: remote.captions)
    guard let merged = Self.merge(edit.fields, base: edit.base, remote: theirs) else {
      // Konflikt: místní verze zůstane v souboru, cloudová se stáhne vedle jako _cloud.md.
      let reason = LF(
        "Relace „%@“ byla mezitím změněna jinde. Tvoje úprava zůstala v místním souboru, cloudová verze je vedle jako _cloud.md.",
        edit.fields.title)
      if parkEditOrHold(file, edit, reason: reason, error: CloudFailure(reason, status: 409, code: .sessionChanged)) {
        onEditConflict?(edit.sessionID, edit.fields)
      }
      return false
    }
    // Další sloučení vychází z právě načtené verze serveru.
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
  /// Sloučení po pole: co změnil jen jeden, vyhraje; stejné pole změněné oběma je konflikt.
  static func merge(_ local: CloudEdit.Fields, base: CloudEdit.Fields, remote: CloudEdit.Fields) -> CloudEdit.Fields? {
    func pick(_ mine: String, _ old: String, _ theirs: String) -> String? {
      mine == old ? theirs : (theirs == old || theirs == mine ? mine : nil)
    }
    guard let title = pick(local.title, base.title, remote.title),
      let comment = pick(local.comment, base.comment, remote.comment)
    else { return nil }
    // Ubyly snímky (smazání na webu): čísla se posunula a popisky po pozicích by trefily jiný snímek.
    // Přidání jde jen na konec, takže pozice zůstávají; smazání a pak přidání počet nepozná (chce identitu snímků).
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
  /// false: odložená kopie se nezapsala a úprava zůstává ve frontě i se svým počtem chyb (odstup běží dál).
  @discardableResult func parkEdit(_ file: URL, _ original: CloudEdit, reason: String) -> Bool {
    // Novější uložení během odesílání obsahuje i odesílané změny (překryv); odloží se ono, ne starší kopie.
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
    // Do odložené úpravy se zapíše aktuální stav, ne původní soubor.
    if bestEffort(
      "parked edit write",
      { try JSONEncoder().encode(edit).write(to: target.appendingPathComponent("edit.json"), options: .atomic) })
    {
      // Úprava nesmí zůstat zároveň ve frontě a v Odložených: bez odebrání z fronty se odložená kopie zahodí.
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
