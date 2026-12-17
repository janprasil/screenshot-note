import Foundation

extension CloudFolders {
  /// folders: jen tyto cloudové složky (po uložení snímku); nil = všechny.
  @MainActor func refresh(_ connection: CloudConnection?, folders: Set<UUID>? = nil) async {
    if syncing {
      if let folders { againFolders.formUnion(folders) } else { againAll = true }
      return
    }
    var scope = folders
    var next = connection
    while true {
      // Plný průchod pokryje i dříve odložené požadavky.
      if scope == nil {
        againAll = false
        againFolders = []
      }
      await refreshPass(next, folders: scope)
      guard againAll || !againFolders.isEmpty else { return }
      // Po chybě s odstupem počká odložený požadavek na další průchod.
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
    // Chyba jedné složky v omezeném průchodu neodkládá ostatní složky; globální odstup jen při 401/429 nebo chybě mimo složky.
    var folderOnly = false
    do {
      // Týmy z /me; tým, který zmizel, skryje své složky dřív, než se cokoli stáhne.
      var libraries = try await self.libraries(endpoint: endpoint, token: c.token, owner: owner)
      // Až 200 složek se šablonami a popisy; limit s rezervou.
      let data = try await request(endpoint, "/api/v1/folders", c.token, 33_554_432)
      guard currentConnection()?.token == c.token else { throw CloudFailure.invalid }
      let remote = try APIEnvelope<[RemoteFolder]>.decode(data)
      // Zmizelá týmová složka může znamenat odchod z týmu těsně po /me; /me se ověří znovu.
      let teamIDs: Set<UUID> = Set((libraries ?? []).filter(\.isTeam).map(\.id))
      let listed: Set<[UUID]> = Set(remote.map { [$0.id, $0.owner_id ?? owner] })
      if records.contains(where: { record in
        mine(record) && record.isTeam && record.unavailable != true && record.remoteDeleted != true
          && teamIDs.contains(record.owner) && !listed.contains([record.id, record.owner])
      }) {
        libraries = try await self.libraries(endpoint: endpoint, token: c.token, owner: owner)
      }
      let allowed = Set([owner] + (libraries ?? []).filter(\.isTeam).map(\.id))
      // Složka týmu, ke kterému už přístup není (souběh s /me), se v tomto průchodu vynechá.
      try accept(
        remote.map { $0.record(owner: owner, origin: c.endpoint) }.filter { allowed.contains($0.owner) },
        libraries: libraries)
      // Chybu jiné složky smaže jen průchod všech složek; složka čekající na odstup ji zase vrátí.
      let previousError = lastError
      if folders == nil { lastError = nil }
      // Globální výchozí název (nastavení aplikace) jen ve sdílené instanci, před stahováním kvůli jménům souborů.
      if self === CloudFolders.shared { await syncDefaultTitle(c) }
      // Chyba jedné složky nezastaví ostatní; ohlásí se první z nich.
      var failure: Error?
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
          // Starší server koš nezná; bez seznamu koše se koš nesynchronizuje.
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
          if let cloud = error as? CloudFailure, [401, 429].contains(cloud.status) { break }
        }
      }
      if let failure {
        folderOnly = folders != nil
        throw failure
      }
      // Složka, která ještě čeká na svůj odstup, zůstává mezi selhanými.
      if folders == nil { failedFolders = failedFolders.filter { (folderRetryAt[$0] ?? .distantPast) > now() } }
      // Chybu a odstup ruší úspěch všech složek, které předtím selhaly.
      if failedFolders.isEmpty {
        lastError = nil
        failures = 0
        retryAt = .distantPast
      }
    } catch {
      lastError =
        (error as? CloudFailure)?.message
        ?? L("Cloudové složky se nepodařilo synchronizovat. Místní data zůstávají zachovaná.")
      // Potíže serveru nebo sítě prodlužují odstup (Retry-After má přednost); vadná jedna relace ne.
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
      // Odebrané zařízení vrací 403 device_forbidden; stav ověří párovací endpoint.
      if cloud?.isDeviceForbidden == true { onDeviceForbidden?(c.token) }
    }
  }
  /// Nahrávat do osobního cloudu jde s tarifem nebo trialem; neznámý stav nic neblokuje.
  var personalCloudAllowed: Bool {
    guard let access, access.owner == currentConnection()?.ownerID, let cloud = access.cloud else { return true }
    return cloud.upload_allowed
  }
  /// Tarif osobní knihovny z /me pro aktivní účet; nil = neznámý, starší server nebo vypnutý billing.
  var personalCloudAccess: CloudAccess? {
    guard let access, access.owner == currentConnection()?.ownerID else { return nil }
    return access.cloud
  }
  /// Stav tarifu z /me získaný jinde (fronta nahrávání); týmy zůstávají z poslední odpovědi.
  func noteAccess(owner: UUID, cloud: CloudAccess?, requestedAt: Date) {
    access = (owner, cloud, access?.owner == owner ? access!.teams : [])
    onAccess?(cloud, requestedAt)
  }
  /// Přesun do cloudu má smysl s osobním tarifem nebo spravovaným týmem.
  var canMoveToCloud: Bool {
    personalCloudAllowed || (access.map { $0.owner == currentConnection()?.ownerID && !$0.teams.isEmpty } ?? false)
  }
  /// Týmy z /me, ve kterých smí uživatel zakládat složky (owner/admin).
  @MainActor func manageableTeams() async throws -> [CloudLibraryRef] {
    guard let c = currentConnection(), let account = c.ownerID, let endpoint = CloudEndpoint(c.endpoint) else {
      return []
    }
    return (try await libraries(endpoint: endpoint, token: c.token, owner: account) ?? []).filter {
      $0.isTeam && LibraryRole.manages($0.role)
    }
  }
  /// Library z /me; chybějící pole (starší server) je nil = jen osobní.
  @MainActor private func libraries(endpoint: CloudEndpoint, token: String, owner: UUID) async throws
    -> [CloudLibraryRef]?
  {
    let requestedAt = Date()
    let me = try APIEnvelope<CloudOwner>.decode(await request(endpoint, "/api/v1/me", token, 524288))
    guard currentConnection()?.token == token, me.id == owner else { throw CloudFailure.invalid }
    access = (owner, me.cloud, me.libraries?.filter { $0.isTeam && LibraryRole.manages($0.role) } ?? [])
    onAccess?(me.cloud, requestedAt)
    guard let list = me.libraries else { return nil }
    guard list.count <= 100, Set(list.map(\.id)).count == list.count,
      list.allSatisfy({
        LibraryKind(rawValue: $0.kind) != nil && ($0.isTeam || $0.id == owner)
          && ($0.name?.unicodeScalars.count ?? 0) <= 100
      })
    else { throw CloudFailure.invalid }
    return list
  }
  /// Před mazáním podle 404 v týmové složce se ověří, že tým v /me pořád je; jinak se složka skryje.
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
      // Týmová složka se zúží i na library týmu.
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
    // Nedostupný kořen (smazaný, odpojený disk, práva) se nesynchronizuje, aby nevznikl prázdný adresář; uživatel dostane oznámení.
    let identity = itemIdentity(base)
    let readableRoot = identity != nil && (try? fm.contentsOfDirectory(atPath: base.path)) != nil
    if !readableRoot && !index.cloudRecords(base: base, folder: folderID).isEmpty {
      try markMissing(topic, true)
      return
    }
    // Nepřipojený disk: prázdná složka se nestahuje, jinak by vznikla na systémovém disku.
    if !readableRoot && Topics.volumeMissing(base.path) { return }
    localMoves.removeAll()
    // Nová složka s podsložkami: kořen vznikne hned, aby relace šly rovnou na své místo.
    if !readableRoot, topic.subfolders?.isEmpty == false {
      try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    }
    let orphans = fm.fileExists(atPath: base.path) ? applySubfolders(topic, base: base) : []
    // Adresáře smazaných podsložek se uklidí až po zpracování koše.
    defer { removeOrphans(orphans, base: base) }
    // Relace, která už na webu není aktivní (koš, smazání), na koš z tohoto Macu nečeká.
    // Koš potvrzený seznamem (odpověď na POST se ztratila) převezme kopii, kterou uživatel dal do .trash; druhá kopie nevznikne.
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
        // Seznam koše se nenačetl (trashed == nil): čekání zůstane a rozhodne se v dalším průchodu.
        else if trashed != nil {
          record.trashPending = nil
          index.put(record)
        }
      }
    }
    if trashed != nil {
      // Relace vrácená uživatelem z .trash se obnoví i na serveru.
      for record in index.cloudRecords(base: base, folder: folderID) where record.trashed == true {
        guard let id = UUID(uuidString: record.id), let found = userRestored(record, base: base) else { continue }
        do {
          _ = try await send(endpoint, "/api/v1/sessions/" + record.id + "/restore", "POST", token, Data("{}".utf8))
        } catch let failure as CloudFailure where failure.notFoundReason != nil {
          // Záznam zahodí jen známý důvod 404; neznámý důvod i 404 bez obálky API (proxy, nasazení) se zkusí znovu příště.
          switch failure.notFoundReason {
          case .unknown?, nil: continue
          case .retention?:
            index.remove(record)
            notify(
              LF(
                "Relaci „%@“ nelze obnovit: cloudová kopie byla smazána po konci předplatného. Místní soubory zůstávají.",
                record.title))
          case .deleted?, .blocked?: index.remove(record)
          }
          continue
        }  // Cizí relaci v týmu obnovit nelze; soubory zůstanou a znovu se to nezkouší.
        catch let failure as CloudFailure where failure.isRoleForbidden {
          index.remove(record)
          notify(
            LF(
              "Relaci „%@“ nelze obnovit v cloudu: v týmové složce ji smí obnovit jen autor nebo správce. Místní soubory zůstávají.",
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
      // Relace, která není v žádném seznamu a detail vrací 404, byla smazána natrvalo.
      let known = Set((active + (trashed ?? [])).map { $0.id.uuidString.lowercased() })
      var checks = 0
      var member: Bool?
      var retained = 0
      var blocked = 0
      // Oznámení i při předčasném konci smyčky (chyba, ztráta týmu).
      // Víc dávek po 20 kontrolách dává jednu zprávu v okně; systémové oznámení se nahrazuje.
      defer {
        if retained > 0 {
          let text = LF(
            "Cloudová kopie byla smazána po konci předplatného, místní soubory jsou v koši složky %@ (.trash).",
            topic.displayName)
          if !messages.contains(text) { notify(text) }
          onRetained?(topic)
        }
        if blocked > 0 {
          let text = LF(
            "Relace ve složce %@ není v cloudu dostupná, místní soubory jsou v koši složky (.trash).", topic.displayName
          )
          if !messages.contains(text) { notify(text) }
        }
      }
      // Nejdřív dosud nekontrolované, pak nejdéle nekontrolované; pořadí indexu rozhoduje při shodě.
      // Relace, které z indexu zmizely, se z paměti kontrol zahodí.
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
          // Smazání po konci předplatného: soubory jdou do .trash a nic se nemaže.
          case .retention?:
            guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
            if retain(record, base: base) { retained += 1 }
          // Blokace obsahu: soubory jen do .trash, nic se nemaže (ani to, co už v koši je).
          case .blocked?:
            guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
            if retain(record, base: base) { blocked += 1 }
          // Jen 404 not_found z API bez důvodu znamená smazání natrvalo.
          case .deleted?:
            if member == nil { member = try await stillMember(topic, endpoint: endpoint, token: token) }
            // Ztráta týmu není smazání: nic se nemaže ani nepřesouvá.
            guard member == true else { return }
            guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
            purge(record, base: base)
          // Neznámý důvod nebo 404 bez obálky API (proxy, nasazení): nic se nemaže ani nepřesouvá, příště se zkusí znovu.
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
      // Neznámý kořen je nový, jen když v něm není žádná známá relace; jinak běží běžné hledání přesunů.
      let saved = index.root(base)
      let fresh =
        saved == nil
        && index.cloudRecords(base: base, folder: folderID).filter { $0.trashed != true }.allSatisfy {
          !fm.fileExists(atPath: $0.file)
        }
      if (saved != nil && saved != identity) || fresh || isMissing(topic) {
        // Vyměněný, vrácený nebo nový kořen: tento průchod nic nemaže a chybějící relace se stáhnou znovu.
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
    // Ruční změny štítků se zařadí dřív, než stažení soubor přepíše.
    if readableRoot { captureTagEdits(topic, base: base) }
    var failure: Error?
    if topic.combined {
      try await materializeCombined(
        active, trashed: trashed ?? [], topic: topic, base: base, endpoint: endpoint, token: token)
    } else {
      // Chyba jedné relace nezastaví stažení ostatních.
      // Nové relace od nejstarší, aby časy souborů odpovídaly pořadí snímků; datum se čte jen u nových.
      let baseKey = SessionIndex.key(base)
      let indexed = Set(index.all.filter { $0.isCloud && $0.base == baseKey }.map(\.id))
      let isNew = { (item: RemoteNoteList.Note) in !indexed.contains(item.id.uuidString.lowercased()) }
      let fresh = active.enumerated().filter { isNew($0.element) }
      let ordered =
        active.filter { !isNew($0) }
        + fresh.map { (serverSortTime($0.element.created_at) ?? .infinity, $0.offset, $0.element) }
        .sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
      for item in ordered {
        do { try await download(item, topic: topic, base: base, endpoint: endpoint, token: token) } catch {
          failure = failure ?? error
          guard isCurrent(topic, token: token) else { throw error }
        }
      }
      flatten(topic, base: base)
      for item in trashed ?? [] { trashSeparate(item.id, base: base) }
    }
    // Kořen vytvořený prvním stažením se hned zapamatuje, aby jeho výměnu šlo poznat.
    if index.root(base) == nil, let created = itemIdentity(base) { index.setRoot(base, created) }
    // Místní poznámky v cloudovém adresáři přijdou o staré značky až po přepsání cloudových souborů.
    migrateLegacyMarkers(
      in: base, skip: [topic.combinedFile, (topic.combinedFile as NSString).deletingPathExtension + "_cloud.md"])
    if let failure { throw failure }
  }
}
