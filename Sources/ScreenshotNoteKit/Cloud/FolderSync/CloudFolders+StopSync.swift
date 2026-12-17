import Foundation

extension CloudFolders {
  /// Odpojit na tomto Macu: složka zůstává v cloudu, místní kopie se nestahuje.
  /// Index zůstává, aby nové namapování na stejný adresář nevytvořilo duplikáty.
  func detach(_ topic: Topic) throws {
    guard let i = records.firstIndex(where: { matches($0, topic) && $0.unavailable != true }) else {
      throw CloudFailure.invalid
    }
    var updated = records
    updated[i].folder = ""
    updated[i].missingRoot = nil
    updated[i].detached = true
    try persist(updated)
    if let id = topic.cloudFolderID, let base = try? Topics.checkedDestination(topic.folder) {
      let index = SessionIndex.shared
      index.batch {
        for var record in index.cloudRecords(base: base, folder: id)
        where record.keptLocal != true && (record.missingSince != nil || record.held != nil || record.askDelete != nil)
        {
          record.missingSince = nil
          record.held = nil
          record.askDelete = nil
          record.confirmed = nil
          index.put(record)
        }
      }
    }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  /// ID relací složky z indexu (pro frontu).
  func sessionIDs(_ topic: Topic) -> Set<UUID> {
    Set(SessionIndex.shared.all.filter { Self.inFolder($0, topic) }.compactMap { UUID(uuidString: $0.id) })
  }
  /// Záznam složky, jejíž synchronizaci tento Mac ukončil, podle lokální kopie.
  private func stoppedRecord(_ local: Topic) -> Int? {
    records.firstIndex {
      mine($0) && $0.stopped == true && $0.id == local.formerCloudFolderID && $0.owner == local.formerCloudOwnerID
        && $0.origin == local.formerCloudOrigin
    }
  }
  /// Lokální kopie složky, jejíž synchronizaci tento Mac ukončil; cloudová složka pořád existuje.
  func isStopped(_ local: Topic) -> Bool { local.cloudFolderID == nil && stoppedRecord(local) != nil }
  /// Přestat synchronizovat na tomto Macu: místní soubory převezme lokální složka, cloud zůstává beze změny.
  /// Index relací zůstává, aby opětovné zapnutí spárovalo relace podle ID. Vrací lokální složku (nil bez adresáře).
  @discardableResult func stopSync(_ topic: Topic) throws -> Topic? {
    guard readable,
      let i = records.firstIndex(where: { matches($0, topic) && $0.unavailable != true && $0.stopped != true }),
      !records[i].folder.isEmpty
    else { throw CloudFailure.invalid }
    let record = records[i]
    var updated = records
    updated[i].folder = ""
    updated[i].stopped = true
    updated[i].missingRoot = nil
    updated[i].detached = nil
    updated[i].migratedLocalIDs = nil
    var local = storedLocal()
    var copy: Topic? = nil
    var moved: [String: String] = [:]
    if !record.folder.isEmpty {
      var value = localCopy(record)
      // Týmová složka zůstane jako odpojená kopie s názvem týmu.
      if record.isTeam {
        value.detachedCopy = true
        value.formerCloudOwnerName = record.ownerName
      }
      let old = superseded(record, local)
      local.removeAll { old.contains($0.id) || $0.id == value.id }
      local.append(value)
      copy = value
      for id in [record.topic.id] + old { moved[id] = value.id }
    }
    let hidden = Set(updated.flatMap { $0.migratedLocalIDs ?? [] })
    try Topics.validateDestinations(local.filter { !hidden.contains($0.id) } + updated.map(\.topic))
    try saveLocal(local)
    try persist(updated)
    rememberMoved(moved)
    // Rozpracovaná mazání z disku se zahodí; nic z nich už nemá jít do cloudu.
    if let base = try? Topics.checkedDestination(record.folder), !record.folder.isEmpty {
      let index = SessionIndex.shared
      index.batch {
        for var item in index.cloudRecords(base: base, folder: record.id)
        where item.missingSince != nil || item.held != nil || item.askDelete != nil {
          item.missingSince = nil
          item.held = nil
          item.askDelete = nil
          item.confirmed = nil
          index.put(item)
        }
      }
    }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    return copy
  }
  /// Smaže z cloudu osobní složku, jejíž synchronizaci tento Mac ukončil (30 dní v Koši na webu); místní soubory zůstávají.
  @MainActor func trashStopped(_ local: Topic) async throws {
    guard let i = stoppedRecord(local), let c = currentConnection(), let endpoint = CloudEndpoint(c.endpoint),
      account?.0 == c.ownerID, records[i].origin == c.endpoint
    else { throw CloudFailure.invalid }
    let record = records[i]
    guard !record.isTeam else { throw Self.forbidden }
    do {
      _ = try await send(
        endpoint, "/api/v1/folders/" + record.id.uuidString.lowercased() + "/trash", "POST", c.token, Data("{}".utf8))
    } catch let failure as CloudFailure where failure.status == 404 && failure.code == .notFound {} catch let failure
      as CloudFailure
    { throw Self.friendly(failure) }
    guard currentConnection()?.token == c.token else { throw CloudFailure.invalid }
    try unlink(record)
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  /// Cloudová složka zmizela: lokální kopie přestane být její kopií, aby se příště nahrála celá.
  private func unlink(_ record: CloudFolderRecord) throws {
    var local = storedLocal()
    for i in local.indices
    where local[i].formerCloudFolderID == record.id && local[i].formerCloudOwnerID == record.owner
      && local[i].formerCloudOrigin == record.origin
    {
      local[i].formerCloudFolderID = nil
      local[i].formerCloudOwnerID = nil
      local[i].formerCloudOrigin = nil
      local[i].formerCloudOwnerName = nil
      local[i].detachedCopy = nil
    }
    try saveLocal(local)
    try persist(without([record]))
  }
  /// Vrátí ukončení synchronizace po nepovedeném znovupropojení.
  func restopStopped(_ local: Topic) {
    guard
      let i = records.firstIndex(where: {
        mine($0) && $0.id == local.formerCloudFolderID && $0.owner == local.formerCloudOwnerID
          && $0.origin == local.formerCloudOrigin && $0.folder.isEmpty
      })
    else { return }
    // Selhání se zapíše do logu; složka pak zůstane zapnutá jako po úspěšném znovupropojení.
    var updated = records
    updated[i].stopped = true
    bestEffort("stopped folder restore") { try persist(updated) }
  }
  /// Úloha fronty patří složce, jejíž synchronizaci tento Mac ukončil (podle složky, jinak podle relace v indexu).
  func isStopped(folder: UUID?, session: UUID) -> Bool {
    let ids = Set(records.filter { mine($0) && $0.stopped == true }.map(\.id))
    guard !ids.isEmpty else { return false }
    if let folder { return ids.contains(folder) }
    let lower = session.uuidString.lowercased()
    return SessionIndex.shared.all.contains {
      $0.id == lower && $0.isCloud && ($0.folder.flatMap(UUID.init(uuidString:)).map(ids.contains) ?? false)
    }
  }
  /// Znovu zapnout synchronizaci lokální kopie: cloudová složka se vrátí a spáruje se přes znovupropojení.
  func resumeStopped(_ local: Topic) throws {
    guard let i = stoppedRecord(local) else { throw CloudFailure.invalid }
    var updated = records
    updated[i].stopped = nil
    try persist(updated)
  }
  /// Adresáře jiných složek uvnitř kořene (dřívější vnoření); synchronizace ani mazání do nich nelezou.
  func nestedRoots(_ base: URL) -> Set<String> {
    Set(
      otherTopics.filter(\.savesLocally).compactMap { try? Topics.checkedDestination($0.folder) }.filter {
        Topics.inside($0, base)
      }.map { SessionIndex.key($0) })
  }
  /// Soubory, které zapsala aplikace: Markdown relací, jejich obrázky (v kořeni i v podsložkách) a vygenerované kopie.
  func knownFiles(_ directory: URL) -> Set<String> {
    let key = SessionIndex.key(directory)
    let nested = nestedRoots(directory)
    var known = Set<String>()
    func add(_ url: URL) { if fm.fileExists(atPath: url.path) { known.insert(SessionIndex.key(url)) } }
    // Soubory vnořené složky patří jí, ne této složce.
    func foreign(_ path: String) -> Bool { nested.contains { path.hasPrefix($0 + "/") } }
    for record in SessionIndex.shared.all
    where record.file.hasPrefix(key + "/") && !record.file.hasPrefix(key + "/.trash/") && !foreign(record.file) {
      let markdown = URL(fileURLWithPath: record.file)
      let parent = markdown.deletingLastPathComponent()
      add(markdown)
      // Plochá relace má obrázky ve společném assets/, starší podsložka ve vlastním.
      let flat = record.flat == true || SessionIndex.key(parent) == key
      // Obrázky leží v assets/ vedle Markdownu (kořen i podsložka).
      for image in record.images {
        let directory = parent.appendingPathComponent("assets")
        add(directory.appendingPathComponent(image))
        for file in assetContextFiles(directory, image) { add(file) }
        // Video: MP4 a soubory ve složce snímků patří relaci.
        let video = assetVideoFiles(directory, image)
        add(video[0])
        for file in regularFiles(video[1]) { add(file) }
      }
      if !flat { for name in record.files.keys { add(parent.appendingPathComponent(name)) } }
    }
    for path in SessionIndex.shared.generatedFiles
    where path.hasPrefix(key + "/") && !path.hasPrefix(key + "/.trash/") && !foreign(path) {
      add(URL(fileURLWithPath: path))
    }
    return known
  }
  /// Běžné soubory stromu bez skrytých položek (včetně .trash).
  private func regularFiles(_ url: URL) -> [URL] {
    guard
      let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
    else { return [] }
    return walker.compactMap { $0 as? URL }.filter {
      (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
    }
  }
  /// Co jde do Koše: podsložka jen se soubory aplikace celá, jinak jednotlivé známé soubory.
  func knownItems(_ directory: URL) -> [URL] {
    let known = knownFiles(directory)
    var items: [URL] = []
    for child
      in ((try? fm.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []).sorted(by: {
        $0.lastPathComponent < $1.lastPathComponent
      })
    {
      guard (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
        if known.contains(SessionIndex.key(child)) { items.append(child) }
        continue
      }
      let inside = regularFiles(child)
      if child.lastPathComponent != "assets", !inside.isEmpty,
        inside.allSatisfy({ known.contains(SessionIndex.key($0)) })
      {
        items.append(child)
      } else {
        items += inside.filter { known.contains(SessionIndex.key($0)) }
      }
    }
    return items
  }
  /// Adresář (rekurzivně, i assets/ a podsložky) obsahuje soubory, které aplikace nezná.
  func hasUnknownFiles(_ path: String) -> Bool {
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    let known = knownFiles(directory)
    return regularFiles(directory).contains { !known.contains(SessionIndex.key($0)) }
  }
  /// Celý adresář jde do Koše jen bez cizích souborů; jinak se přesunou jen soubory aplikace.
  func recycleFolder(_ path: String) throws {
    guard !path.isEmpty, fm.fileExists(atPath: path) else { return }
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    // S vnořenou složkou uvnitř nikdy celý adresář.
    if !hasUnknownFiles(path), nestedRoots(directory).isEmpty {
      try recycle(directory)
      return
    }
    for item in knownItems(directory) { try recycle(item) }
    let assets = directory.appendingPathComponent("assets")
    if let left = try? fm.contentsOfDirectory(atPath: assets.path), left.allSatisfy({ $0.hasPrefix(".") }) {
      try recycle(assets)
    }
  }
  /// Lokální složky, které dřív patřily do cloudu tohoto účtu a ta složka na webu pořád je.
  var repairCandidates: [Topic] {
    guard let account else { return [] }
    let hidden = migratedLocalIDs
    let active = topics
    return storedLocal().filter { local in
      local.formerCloudOrigin == account.1
        && (local.formerCloudOwnerID == account.0
          || (local.detachedCopy == true
            && local.id.hasPrefix("former-cloud:" + account.0.uuidString.lowercased() + ":")))
        && !hidden.contains(local.id)
        && active.contains {
          $0.cloudFolderID != nil && $0.cloudFolderID == local.formerCloudFolderID
            && $0.cloudOwnerID == local.formerCloudOwnerID
        }
    }
  }
  /// Znovupropojení: místní relace se nahrají existující cestou přesunu, cloudové se stáhnou.
  @MainActor func repair(_ source: Topic, library: CloudLibrary = .shared, transfers: FolderTransfers = .shared)
    async throws -> Bool
  {
    guard
      let target = topics.first(where: { $0.cloudFolderID != nil && $0.cloudFolderID == source.formerCloudFolderID })
    else { throw CloudFailure.invalid }
    // Po propojení se každá relace porovná s cloudem znovu, aby rozdílné verze dostaly _cloud.md.
    let former = source.formerCloudFolderID!.uuidString.lowercased()
    let index = SessionIndex.shared
    index.batch {
      for var record in index.all where record.isCloud && record.folder == former && record.digest != nil {
        record.digest = nil
        record.updated = nil
        index.put(record)
      }
    }
    return try await transfers.move(source, to: target, library: library, folders: self)
  }
  /// Smaže cloudovou složku (30 dní v Koši na webu) a místní adresář přesune do Koše v macOS.
  @MainActor func trashFolder(_ topic: Topic) async throws {
    guard let c = currentConnection(), let endpoint = CloudEndpoint(c.endpoint), let id = topic.cloudFolderID,
      topic.cloudOrigin == c.endpoint, account?.0 == c.ownerID,
      let record = records.first(where: { matches($0, topic) && $0.unavailable != true })
    else { throw CloudFailure.invalid }
    guard record.topic.canManageCloudFolder else { throw Self.forbidden }
    do {
      _ = try await send(
        endpoint, "/api/v1/folders/" + id.uuidString.lowercased() + "/trash", "POST", c.token, Data("{}".utf8))
    } catch let failure as CloudFailure where failure.status == 404 && failure.code != .notFound {
      throw CloudFailure(L("Server zatím mazání cloudových složek nepodporuje. Nic se nesmazalo."), status: 404)
    } catch let failure as CloudFailure where failure.status == 404 {} catch let failure as CloudFailure {
      throw Self.friendly(failure)
    }
    guard currentConnection()?.token == c.token else { throw CloudFailure.invalid }
    let old = superseded(record, storedLocal())
    if !old.isEmpty { try saveLocal(storedLocal().filter { !old.contains($0.id) }) }
    try persist(without([record]))
    try recycleFolder(record.folder)
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  /// Lokální složka zmizí z aplikace a její adresář jde do Koše v macOS.
  func deleteLocalFolder(_ topic: Topic) throws {
    guard topic.cloudFolderID == nil else { throw CloudFailure.invalid }
    try recycleFolder(topic.folder)
    try saveLocal(storedLocal().filter { $0.id != topic.id })
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
}
