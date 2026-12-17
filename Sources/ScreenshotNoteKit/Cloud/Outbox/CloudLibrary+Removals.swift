import CryptoKit
import Foundation

/// Odebrání příloh snímků už nahrané relace (Odebrat kontext u znovuotevřené relace).
struct AttachmentRemoval: Codable {
  let endpoint: String
  let ownerID: UUID
  let sessionID: UUID
  var indices: [Int]
  /// Identita mazaných příloh: sha256 kontextu a HAR snímku podle indexu při zařazení. Před mazáním se index dohledá
  /// v aktuální relaci, protože smazání snímku na webu posune pozice. Bez záznamu (starší fronta) platí index.
  struct Target: Codable, Equatable {
    let index: Int
    let sha256: [String]
  }
  var targets: [Target]? = nil
}
extension CloudLibrary {
  private var removalsDirectory: URL { queue.appendingPathComponent(".attachment-removals", isDirectory: true) }
  /// Snímky znovuotevřené relace s odebraným kontextem; přílohy se na serveru smažou.
  static func removedAttachmentIndices(_ draft: Draft) -> [Int] {
    guard let removed = draft.removedContexts, !removed.isEmpty, let imported = draft.previous?.imported else {
      return []
    }
    return draft.images.enumerated().compactMap {
      imported[$0.element].map(removed.contains) == true ? $0.offset + 1 : nil
    }
  }
  func enqueueAttachmentRemoval(_ draft: Draft, sessionID: UUID) throws {
    let indices = Self.removedAttachmentIndices(draft)
    guard !indices.isEmpty, let c = connection, let owner = c.ownerID else { return }
    let record = SessionIndex.shared.all.first { $0.isCloud && $0.id == sessionID.uuidString.lowercased() }
    try storeRemoval(
      AttachmentRemoval(
        endpoint: c.endpoint, ownerID: owner, sessionID: sessionID, indices: indices,
        targets: Self.removalTargets(indices, record: record)))
    didChange?()
  }
  /// sha256 stažených příloh kontextu snímků podle indexu (z otisků souborů v indexu relací).
  fileprivate static func removalTargets(_ indices: [Int], record: SessionRecord?) -> [AttachmentRemoval.Target]? {
    guard let record else { return nil }
    let targets = indices.compactMap { index -> AttachmentRemoval.Target? in
      guard index >= 1, index <= record.images.count else { return nil }
      let stem = ((record.images[index - 1] as NSString).lastPathComponent as NSString).deletingPathExtension
      let shas = record.files.filter {
        [stem + ".context.json", stem + ".har"].contains(($0.key as NSString).lastPathComponent)
      }.map(\.value).sorted()
      return shas.isEmpty ? nil : AttachmentRemoval.Target(index: index, sha256: shas)
    }
    return targets.isEmpty ? nil : targets
  }
  /// Soubor fronty patří relaci a účtu: stejná relace ve dvou účtech (týmová) má dva soubory a nic se nepřepisuje.
  /// Starší soubor pojmenovaný jen podle relace se převezme, když patří stejnému účtu.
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
  /// Zapíše mazání do fronty a sloučí ho s čekajícím mazáním stejného účtu.
  func storeRemoval(_ removal: AttachmentRemoval) throws {
    try fm.createDirectory(
      at: removalsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let file = removalFile(removal)
    var merged = removal
    if let pending = readRemoval(file), pending.endpoint == removal.endpoint, pending.ownerID == removal.ownerID {
      merged.indices = Array(Set(pending.indices + removal.indices)).sorted()
      // Každá identita zůstává samostatně, i když dvě sdílí pozici (snímky se mezi uloženími posunuly);
      // index bez identity (starší fronta) zůstane poziční.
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
  /// Aktuální index snímku s mazanými přílohami podle sha256 v detailu relace, načteném těsně před mazáním; 0 = přílohy na serveru už nejsou.
  /// Vyhrává snímek s nejvíc shodnými přílohami; při shodě více snímků původní pozice, jinak nejbližší nižší (mazání na webu posouvá dolů).
  @MainActor private func currentIndex(
    _ item: AttachmentRemoval, _ target: AttachmentRemoval.Target, endpoint: CloudEndpoint, token: String
  ) async throws -> Int {
    let remote = try APIEnvelope<RemoteNote>.decode(
      await CloudTransport.shared.request(
        endpoint, "/api/v1/sessions/" + item.sessionID.uuidString.lowercased(), token: token,
        limit: CloudTransport.jsonLimit))
    let wanted = Set(target.sha256)
    let scored = remote.images.map { image in
      (
        image.index,
        Set((image.attachments ?? []).filter { ["context", "har"].contains($0.kind) }.map(\.sha256)).intersection(
          wanted
        ).count
      )
    }.filter { $0.1 > 0 }
    guard let best = scored.map(\.1).max() else { return 0 }
    let top = scored.filter { $0.1 == best }.map(\.0)
    return top.contains(target.index) ? target.index : (top.filter { $0 < target.index }.max() ?? top[0])
  }
  /// Mazání příloh čeká na nahrání doplnění stejné relace. Konečná je jen ověřená 404 z API (příloha ani relace na serveru není).
  /// Holá 404, koš (409 session_trashed) a souběh (409 job_conflict) se zkusí znovu s odstupem; 400 a 403 mazání odloží (Odložené…).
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
        // Identita se dohledá v aktuální relaci před každým snímkem; 0 = přílohy už na serveru nejsou, nic se nemaže.
        // Index bez identity (starší fronta) se maže podle pozice.
        let identified = Set((item.targets ?? []).map(\.index))
        var positions: [(Int, AttachmentRemoval.Target?)] = (item.targets ?? []).map { ($0.index, $0) }
        positions += item.indices.filter { !identified.contains($0) }.map { ($0, nil) }
        for (index, identity) in positions where (1...30).contains(index) {
          var target = index
          if let identity { target = try await currentIndex(item, identity, endpoint: endpoint, token: c.token) }
          guard target > 0 else { continue }
          for kind in ["context", "har"] {
            do {
              _ = try await CloudTransport.shared.request(
                endpoint, "/api/v1/sessions/\(item.sessionID.uuidString.lowercased())/attachments/\(target)/\(kind)",
                method: "DELETE", token: c.token)
            } catch  where OutboxPolicy.disposition(for: error, operation: .removal) == .done {}
          }
        }
        settleRemoval(file, sent: item)
        clearFailure(key)
      } catch {
        switch OutboxPolicy.disposition(for: error, operation: .removal) {
        // Relace ověřeně není (404 detailu nebo mazání): přílohy s ní zmizely.
        case .done:
          settleRemoval(file, sent: item)
          clearFailure(key)
        // Odmítnutí (neplatný požadavek, cizí relace, zařízení bez práva) opakování nespraví; přílohy zůstávají na serveru.
        case .park:
          let failure = CloudFailure.of(error)
          let reason =
            failure.isRoleForbidden
            ? LF(
              "Kontext stránky z relace „%@“ v týmové složce smí odebrat jen autor nebo správce. V cloudu zůstal.",
              sessionTitle(item.sessionID))
            : LF(
              "Server odmítl odebrat kontext stránky z relace „%@“: %@", sessionTitle(item.sessionID), failure.message)
          if !parkRemoval(file, item, reason: reason) { holdUnparked(failure, key: key) }
          // Zařízení bez práva: aplikace ověří stav připojení hned, jako u ostatních front.
          if failure.isDeviceForbidden { onDeviceForbidden?(c.token) }
        default:
          let (stop, parkIt) = noteFailure(error, key: key)
          if stop { throw error }
          if parkIt {
            let reason = LF(
              "Odebrání kontextu stránky z relace „%@“ opakovaně selhalo: %@", sessionTitle(item.sessionID),
              (error as? CloudFailure)?.message ?? error.localizedDescription)
            if !parkRemoval(file, item, reason: reason) { holdUnparked(error, key: key) }
          }
        }
      }
    }
  }
  /// Název cloudové relace z indexu (pro hlášky fronty bez vlastního textu).
  func sessionTitle(_ id: UUID) -> String {
    let lower = id.uuidString.lowercased()
    let title =
      SessionIndex.shared.all.first { $0.isCloud && $0.id == lower }?.title.trimmingCharacters(
        in: .whitespacesAndNewlines) ?? ""
    return title.isEmpty ? L("Relace bez názvu") : title
  }
  /// Odloží mazání příloh mezi odložené; když se odložení nepovede, zůstane ve frontě a hláška to říká. true = odloženo.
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
        "Odebrání kontextu stránky z relace „%@“ se nepodařilo odeslat ani odložit. Zůstává ve frontě a zkusí se znovu.",
        sessionTitle(item.sessionID))
      return false
    }
    lastError = reason
    bestEffort("parked reason write") {
      try Data(reason.utf8).write(to: target.appendingPathComponent("reason.txt"), options: .atomic)
    }
    settleRemoval(file, sent: item)
    clearFailure(removalKey(file))
    didChange?()
    return true
  }
  /// Odeslané (nebo odložené) mazání se uzavře; indexy přidané do fronty během odesílání v ní zůstanou.
  private func settleRemoval(_ file: URL, sent: AttachmentRemoval) {
    // Soubor mezitím zmizel nebo patří jinému účtu (přepnutí účtu během odesílání): zůstane, jak je.
    guard var current = readRemoval(file), current.endpoint == sent.endpoint, current.ownerID == sent.ownerID,
      current.sessionID == sent.sessionID
    else { return }
    // Hotové jsou odeslané identity; nová identita na stejné pozici (zařazená během odesílání) zůstává.
    let sentTargets = sent.targets ?? []
    current.targets = current.targets?.filter { !sentTargets.contains($0) }
    if current.targets?.isEmpty == true { current.targets = nil }
    let identified = Set((current.targets ?? []).map(\.index))
    current.indices = current.indices.filter { !sent.indices.contains($0) || identified.contains($0) }
    if current.indices.isEmpty {
      bestEffort("removal queue removal") { try fm.removeItem(at: file) }
      return
    }
    // Nezapsaný zbytek nesmí zmizet: soubor zůstane celý a odeslané se příště dohledá znovu (identita bez shody nic nesmaže).
    bestEffort("removal queue write") { try JSONEncoder().encode(current).write(to: file, options: .atomic) }
  }
}
