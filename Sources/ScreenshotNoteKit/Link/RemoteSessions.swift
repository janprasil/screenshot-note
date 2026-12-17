import AppKit
import ScreenshotNoteLink

/// Knihovna pro iPhone a předání vzdálené série ke kontrole.
extension AppDelegate {
  func startLink() {
    let remote = RemoteCaptureService.shared
    remote.isBusy = { [weak self] in self?.isBusy ?? true }
    remote.onCapturing = { [weak self] in
      self?.capturing = $0
      if $0 { RemoteHUD.shared.hideForCapture() }
    }
    let phoneName = { (device: UUID) -> String in
      LinkHost.shared.deviceStatuses.first { $0.id == device }?.name ?? "iPhone"
    }
    remote.needsConfirmation = { RemoteHUD.shared.needsConfirmation($0) }
    remote.isAsking = { RemoteHUD.shared.isAsking }
    remote.confirm = { device, within, answer in
      RemoteHUD.shared.confirm(device: device, name: phoneName(device), within: within, answer: answer)
    }
    remote.previewTaken = { device in RemoteHUD.shared.preview(name: phoneName(device)) }
    remote.shotTaken = { [weak self] device, series, index, target in
      RemoteHUD.shared.shot(
        name: phoneName(device), index: index, session: self?.remoteSessionTitle(target, series: series))
    }
    remote.library = { [weak self] in self?.remoteLibrary() ?? LibrarySnapshot(sessions: [], folders: []) }
    remote.acceptsTarget = { [weak self] in self?.remoteAccepts($0) ?? false }
    remote.deliver = { [weak self] in self?.deliverRemote($0) }
    remote.batches.resolve = { [weak self] in self?.remoteDecision($0) ?? .reject(.internalError) }
    remote.batches.onProgress = { [weak self] device, header, received, total in
      RemoteHUD.shared.receiving(
        device: device, name: phoneName(device), received: received, total: total, items: header.items.count,
        session: self?.remoteSessionTitle(header.target, series: header.batchID))
    }
    remote.batches.onResult = { [weak self] device, header, result in
      RemoteHUD.shared.delivered(
        device: device, name: phoneName(device), result: result,
        session: self?.remoteSessionTitle(header.target, series: header.batchID))
    }
    // Dávka z Fotek jde ke kontrole stejně jako série; volné okno ji hned ukáže.
    remote.batches.deliver = { [weak self] batch in
      guard let self else { return false }
      return self.deliverRemote(
        RemoteCaptureService.Handover(
          device: batch.device, series: batch.batchID, target: batch.target, files: batch.files,
          directory: batch.directory, open: true, keys: batch.keys, notes: batch.notes, fileKeys: batch.fileKeys),
        quiet: true)
    }
    remote.attach(to: LinkHost.shared)
    LinkHost.shared.start()
  }
  /// Složky s místním adresářem; jen do nich jde ukládat bez dialogu.
  private var remoteTopics: [Topic] {
    Topics.all.filter { $0.savesLocally && !Topics.hasNoLocalDirectory($0) && !FolderDialogs.isMissing($0) }
  }
  /// ID podsložky je unikátní napříč složkami.
  private static func subfolderID(_ topic: Topic, _ key: String) -> String { topic.id + "/" + key }

  /// Uložené relace s ID, nejnovější první.
  private func remoteSessions() -> [(topic: Topic, session: PreviousSession, id: String)] {
    var result: [(topic: Topic, session: PreviousSession, id: String)] = []
    for topic in remoteTopics {
      for session in (try? previousSessions(for: topic)) ?? [] {
        if let id = session.target.session { result.append((topic, session, id.lowercased())) }
      }
    }
    return result.sorted { $0.session.modified > $1.session.modified }
  }

  /// Do cizí relace týmové složky smí přidávat jen autor nebo správce.
  private func mayAppend(_ topic: Topic, _ id: String) -> Bool {
    guard topic.cloudFolderID != nil else { return true }
    return UUID(uuidString: id).map { CloudFolders.shared.mayChange($0, topic: topic) } ?? false
  }

  func remoteLibrary() -> LibrarySnapshot {
    // Otevřená relace se počítá vždy čerstvě; uložené relace a složky platí chvíli, nebo do zavření či výměny okna.
    let current = composer.map(ObjectIdentifier.init)
    if let cache = remoteLibraryCache, cache.composer == current,
      Date().timeIntervalSince(cache.at) < Self.remoteLibraryCacheLifetime
    {
      return LibrarySnapshot(
        sessions: RemoteTargets.markOpen(cache.snapshot.sessions, open: openRemoteSession()),
        folders: cache.snapshot.folders)
    }
    var folders: [FolderInfo] = []
    for topic in remoteTopics {
      let kind: FolderKind = topic.cloudFolderID == nil ? .local : (topic.cloudTeam == true ? .team : .cloud)
      folders.append(
        FolderInfo(
          id: topic.id, name: topic.name, kind: kind, ownerName: topic.cloudTeam == true ? topic.cloudOwnerName : nil))
      // Vnořená podsložka nese celou cestu, rodičem je vždy složka.
      for choice in subfolderChoices(topic) {
        folders.append(
          FolderInfo(
            id: Self.subfolderID(topic, choice.key), name: subfolderPath(choice.key, in: topic) ?? choice.name,
            parentFolderID: topic.id, kind: kind))
      }
    }
    let saved = Array(
      remoteSessions().prefix(Self.remoteSessionLimit).map {
        SessionInfo(id: $0.id, title: $0.session.title, folderID: $0.topic.id, updatedAt: $0.session.modified)
      })
    remoteLibraryCache = (LibrarySnapshot(sessions: saved, folders: folders), Date(), current)
    return LibrarySnapshot(sessions: RemoteTargets.markOpen(saved, open: openRemoteSession()), folders: folders)
  }
  static let remoteSessionLimit = 200
  static let remoteLibraryCacheLifetime: TimeInterval = 20

  /// Relace v okně: iPhone do ní fotí, dokud je okno otevřené. Neuložená dostane ID hned, aby na ni šlo mířit.
  private func openRemoteSession() -> SessionInfo? {
    guard let composer, !terminatingRemote else { return nil }
    let id = RemoteTargets.openKey(&composer.draft)
    let title = composer.draft.title.flatMap { $0.isEmpty ? nil : $0 } ?? L("Bez názvu")
    if remoteOpenSince?.id != id { remoteOpenSince = (id, Date()) }
    return SessionInfo(
      id: id, title: title, folderID: composer.draft.topic?.id, updatedAt: remoteOpenSince?.date ?? Date(),
      isOpenOnMac: true)
  }

  /// Název cíle série pro indikátor; zjišťuje se jednou za sérii.
  func remoteSessionTitle(_ target: SessionRef, series: UUID) -> String? {
    if let title = remoteTitles[series] { return title }
    let title: String?
    switch target {
    case .new(_, let value, _, _): title = value
    case .existing(let id):
      title =
        remoteSessions().first { $0.id == id.lowercased() }?.session.title
        ?? openRemoteSession().flatMap { $0.id == id.lowercased() ? $0.title : nil }
    }
    if remoteTitles.count >= 50 { remoteTitles.removeAll() }
    if let title { remoteTitles[series] = title }
    return title
  }

  /// Stav knihovny pro rozhodnutí o cíli; ID relací malými písmeny.
  private func deliveryLibrary() -> DeliveryLibrary {
    let topics = remoteTopics
    var subfolders: [LibraryID: LibraryID] = [:]
    for topic in topics {
      for choice in subfolderChoices(topic) { subfolders[Self.subfolderID(topic, choice.key)] = topic.id }
    }
    let sessions = remoteSessions().map {
      DeliveryLibrary.Session(
        id: $0.id, title: $0.session.title, folderID: $0.topic.id, writable: mayAppend($0.topic, $0.id))
    }
    // Stejná relace může být ve dvou složkách (kopie); platí novější.
    var unique: [LibraryID: DeliveryLibrary.Session] = [:]
    for s in sessions where unique[s.id] == nil { unique[s.id] = s }
    for session in RemoteTargets.trashed(SessionIndex.shared.all, topics: topics) where unique[session.id] == nil {
      unique[session.id] = session
    }
    // Neuložená relace v okně: snímky z iPhonu přidá okno samo (appendToPending).
    if let open = openRemoteSession(), unique[open.id] == nil {
      unique[open.id] = DeliveryLibrary.Session(id: open.id, title: open.title, folderID: open.folderID)
    }
    return DeliveryLibrary(
      sessions: Array(unique.values), liveFolders: Set(topics.map(\.id)), liveSubfolders: subfolders,
      replacements: remoteReplacements)
  }

  /// Relace v Koši → náhrada pro snímky z iPhonu; stálé ID, aby další dávky šly do stejné náhrady i před uložením.
  private var remoteReplacements: [String: String] {
    get { UserDefaults.standard.dictionary(forKey: "remoteReplacements") as? [String: String] ?? [:] }
    set { UserDefaults.standard.set(newValue, forKey: "remoteReplacements") }
  }

  /// Rozhodnutí o cíli podle aktuální knihovny; stejný cíl dává stejné ID náhrady.
  private func resolveRemote(_ target: SessionRef) -> DeliveryDecision {
    let records = SessionIndex.shared.all
    // Náhrady platí jen pro relace, které jsou pořád v Koši; obnovené nebo smazané z Koše vypadnou.
    let trashed = Set(records.filter { $0.isCloud && $0.trashed == true }.map(\.id))
    let stored = remoteReplacements
    var replacements = stored.filter { trashed.contains($0.key) }
    let decision = RemoteTargets.resolve(
      Self.normalized(target), in: deliveryLibrary(), replacements: &replacements, records: records,
      lostFolders: Set(
        CloudFolders.shared.records.filter { $0.unavailable == true }.map { $0.id.uuidString.lowercased() }))
    if replacements != stored { remoteReplacements = replacements }
    return decision
  }

  /// Rozhodnutí o cíli dávky z Fotek podle aktuální knihovny.
  func remoteDecision(_ target: SessionRef) -> DeliveryDecision { resolveRemote(target) }

  /// ID relace z iPhonu se porovnává malými písmeny, stejně jako v knihovně.
  private static func normalized(_ target: SessionRef) -> SessionRef {
    switch target {
    case .existing(let id): return .existing(id: id.lowercased())
    case .new(let id, let title, let folder, let subfolder):
      return .new(id: id.lowercased(), title: title, folderID: folder, subfolderID: subfolder)
    }
  }

  func remoteAccepts(_ target: SessionRef) -> Bool {
    if case .reject = resolveRemote(target) { return false }
    return true
  }

  /// Snímky z iPhonu se nikdy neuloží ani nenahrají samy; čekají na kontrolu na Macu.
  /// `open` = Dokončit na iPhonu: volné okno je hned ukáže, jinak počkají v Neuložených relacích.
  /// `quiet`: dávka z Fotek; když ji Mac nedokáže odložit, vrátí false a iPhone ji pošle znovu.
  @discardableResult func deliverRemote(_ handover: RemoteCaptureService.Handover, quiet: Bool = false) -> Bool {
    let root = handover.directory
    let images = handover.files.map(\.lastPathComponent).filter {
      fm.fileExists(atPath: root.appendingPathComponent($0).path)
    }
    guard !images.isEmpty else {
      try? fm.removeItem(at: root)
      return true
    }
    var draft = Draft(images: images, comment: "", topic: Topics.initialTopic)
    let notes = RemoteExtras(notes: handover.notes, fileKeys: handover.fileKeys).only(images)
    switch resolveRemote(handover.target) {
    case .append(let id, _):
      if appendToPending(images, root: root, id: id, open: handover.open, keys: handover.keys, notes: notes) {
        return true
      }
      // Čekají jen nové snímky; s relací se spojí až při otevření, aby kopie nezastarala.
      if let found = remoteSessions().first(where: { $0.id == id }) {
        draft = Draft(images: images, comment: "", title: found.session.title, topic: found.topic)
        draft.appendTo = id
      }
    case .create(let id, let title, let folder, let subfolder, let notices):
      if appendToPending(images, root: root, id: id, open: handover.open, keys: handover.keys, notes: notes) {
        return true
      }
      let topic = folder.flatMap { f in remoteTopics.first { $0.id == f } } ?? Topics.initialTopic
      draft = Draft(images: images, comment: "", title: title.isEmpty ? nil : title, topic: topic)
      // Relace uložená z dřívější série je v cloudu, jen ještě nestažená; další snímky ji doplní.
      if let folder = topic.cloudFolderID, let uuid = UUID(uuidString: id),
        CloudLibrary.shared.isCommitted(uuid, folder: folder)
      {
        draft.appendTo = id
      } else {
        draft.sessionID = id
      }
      if let subfolder, subfolder.hasPrefix(topic.id + "/") {
        draft.subfolder = String(subfolder.dropFirst(topic.id.count + 1))
      }
      if notices.contains(.sessionWasTrashed), case .existing(let old) = Self.normalized(handover.target) {
        draft.replacing = old
      }
    case .reject: break
    }
    if !handover.keys.isEmpty { draft.remoteKeys = handover.keys }
    for image in images { notes.apply(image, as: image, to: &draft) }
    return reviewRemote(draft, root: root, open: handover.open, quiet: quiet)
  }

  /// Náhrada za relaci v Koši: obnovit původní a sloučit, nebo nechat novou. Vrací true, když se okno otevře později.
  func offerTrashedRestore(_ draft: Draft, root: URL) -> Bool {
    let key = root.standardizedFileURL.path
    // Složka, u které běží dotaz nebo obnovení, se neotevře podruhé.
    if restoringRemoteRoots.contains(key) {
      CloudFolders.shared.notify(L("Snímky z iPhonu čekají na kontrolu. Najdeš je v menu Neuložené relace."))
      return true
    }
    guard let old = draft.replacing, let uuid = UUID(uuidString: old),
      let record = SessionIndex.shared.all.first(where: { $0.id == old && $0.isCloud && $0.trashed == true })
    else { return false }
    // Dotaz se ukáže jen jednou; koncept na disku už ho nenabídne.
    var asked = (try? readDraft(root)) ?? draft
    asked.replacing = nil
    try? stage(asked, root: root)
    restoringRemoteRoots.insert(key)
    NSApp.activate(ignoringOtherApps: true)
    let restore = ask(
      LF("Relace „%@“ je v Koši.", record.title),
      L("Snímky z iPhonu čekají v nové relaci se stejným názvem. Původní relaci můžeš obnovit a snímky do ní přidat."),
      buttons: [L("Obnovit původní a sloučit"), L("Nechat novou relaci")])
    guard restore == 0 else {
      restoringRemoteRoots.remove(key)
      return false
    }
    Task { @MainActor in
      defer { restoringRemoteRoots.remove(key) }
      let restored = await CloudFolders.shared.restoreFromNotification(uuid)
      // Obnovená relace se musí stáhnout, než se do ní snímky sloučí; čeká se nejvýš 20 s.
      var ready = false
      if restored {
        for _ in 0..<40 {
          if self.remoteSessions().contains(where: { $0.id == old }) {
            ready = true
            break
          }
          try? await Task.sleep(nanoseconds: 500_000_000)
        }
      }
      // Mezitím mohly přibýt další snímky; koncept se čte znovu z disku.
      guard var current = try? readDraft(root) else { return }
      current.replacing = nil
      if restored {
        current.appendTo = old
        current.sessionID = nil
        var map = self.remoteReplacements
        map[old] = nil
        self.remoteReplacements = map
      }
      try? stage(current, root: root)
      guard ready || !restored, self.composer == nil, !self.isBusy else {
        CloudFolders.shared.notify(L("Snímky z iPhonu čekají na kontrolu. Najdeš je v menu Neuložené relace."))
        return
      }
      restoringRemoteRoots.remove(key)
      self.presentUnsaved(current, root: root)
    }
    return true
  }

  /// Cíl rozpracované nebo čekající práce: uložená relace, nebo předem dané ID nové.
  private static func remoteKey(_ draft: Draft) -> String? {
    (draft.previous?.session ?? draft.appendTo ?? draft.sessionID)?.lowercased()
  }

  /// Okno, odložený koncept nebo čekající série se stejným cílem dostane snímky do sebe; uloží je uživatel.
  /// Snímek i s videem vedle něj (`.mp4`, `.frames`); při chybě se vše vrátí zpět.
  private func moveRemoteItem(_ source: URL, to target: URL) -> Bool {
    guard (try? fm.moveItem(at: source, to: target)) != nil else { return false }
    var moved: [(URL, URL)] = [(source, target)]
    for (from, to) in zip(videoSidecars(source), videoSidecars(target)) where fm.fileExists(atPath: from.path) {
      guard (try? fm.moveItem(at: from, to: to)) != nil else {
        for (from, to) in moved.reversed() { try? fm.moveItem(at: to, to: from) }
        return false
      }
      moved.append((from, to))
    }
    return true
  }

  private func appendToPending(
    _ images: [String], root: URL, id: String, open: Bool, keys: [String], notes: RemoteExtras = RemoteExtras()
  ) -> Bool {
    if let composer, !terminatingRemote, Self.remoteKey(composer.draft) == id {
      if !keys.isEmpty { composer.draft.remoteKeys = (composer.draft.remoteKeys ?? []) + keys }
      var failed: [String] = []
      for image in images {
        let name = UUID().uuidString + ".png"
        let moved = composer.root.appendingPathComponent(name)
        guard moveRemoteItem(root.appendingPathComponent(image), to: moved) else {
          failed.append(image)
          continue
        }
        if !composer.appendCapturedImage(name) {
          _ = moveRemoteItem(moved, to: root.appendingPathComponent(image))
          failed.append(image)
          continue
        }
        notes.apply(image, as: name, to: &composer.draft)
      }
      if open { composer.reveal() }
      if failed.isEmpty {
        try? fm.removeItem(at: root)
      } else {
        // Nepřidané snímky si nesou stejný cíl jako okno.
        var rest = Draft(images: failed, comment: "", title: composer.draft.title, topic: composer.draft.topic)
        rest.appendTo = composer.draft.previous?.session?.lowercased() ?? composer.draft.appendTo
        rest.sessionID = composer.draft.sessionID
        for image in failed { notes.apply(image, as: image, to: &rest) }
        reviewRemote(rest, root: root, open: false)
      }
      return true
    }
    if let parked = try? readDraft(draftRoot), Self.remoteKey(parked) == id {
      if !moveRemote(images, from: root, into: draftRoot, draft: parked, keys: keys, notes: notes) {
        keepRest(root, like: parked, notes: notes)
      }
      if open && !terminatingRemote && composer == nil && !isBusy { resume() }
      return true
    }
    // Složku, se kterou pracuje otevřené okno, okno při zavření smaže; snímky by zmizely s ní.
    let busy = Set([composer?.root, session].compactMap { $0?.standardizedFileURL.path })
    guard
      let pending = unsavedQuickSessions().first(where: {
        Self.remoteKey($0.draft) == id && !busy.contains($0.root.standardizedFileURL.path)
      })
    else { return false }
    if !moveRemote(images, from: root, into: pending.root, draft: pending.draft, keys: keys, notes: notes) {
      keepRest(root, like: pending.draft, notes: notes)
    }
    if open, let updated = try? readDraft(pending.root) { openReview(updated, root: pending.root) }
    return true
  }

  /// Přesune snímky do složky konceptu a zapíše ho; při chybě se snímky vrátí.
  private func moveRemote(
    _ images: [String], from root: URL, into folder: URL, draft: Draft, keys: [String], notes: RemoteExtras
  ) -> Bool {
    var draft = draft
    if !keys.isEmpty { draft.remoteKeys = (draft.remoteKeys ?? []) + keys }
    var renamed: [String: String] = [:]
    for image in images {
      let name = UUID().uuidString + ".png"
      guard moveRemoteItem(root.appendingPathComponent(image), to: folder.appendingPathComponent(name)) else {
        continue
      }
      // Stejná kontrola jako u snímku z Macu; odmítnutý snímek se vrátí a počká zvlášť.
      do { try draft.appendShot(name, root: folder, context: false, request: nil) } catch {
        if moveRemoteItem(folder.appendingPathComponent(name), to: root.appendingPathComponent(image)) { continue }
        // Vrácení selhalo: snímek zůstane v konceptu jako dřív, aby nezůstal v cílové složce bez záznamu.
        NSLog("Screenshot Note: rejected remote shot could not be moved back, kept in the draft")
        draft.images.append(name)
      }
      renamed[name] = image
      notes.apply(image, as: name, to: &draft)
    }
    do { try stage(draft, root: folder) } catch {
      NSLog("Screenshot Note: pending draft not updated: %@", error.localizedDescription)
      let known = Set((try? readDraft(folder))?.images ?? [])
      for name in draft.images where !known.contains(name) {
        _ = moveRemoteItem(folder.appendingPathComponent(name), to: root.appendingPathComponent(renamed[name] ?? name))
      }
    }
    let left = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0.hasSuffix(".png") }
    if left.isEmpty {
      try? fm.removeItem(at: root)
      return true
    }
    return false
  }

  /// Snímky, které se nepřidaly, počkají zvlášť se stejným cílem.
  private func keepRest(_ root: URL, like draft: Draft, notes: RemoteExtras = RemoteExtras()) {
    let left = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0.hasSuffix(".png") }.sorted()
    var rest = Draft(images: left, comment: "", title: draft.title, topic: draft.topic)
    for image in left { notes.apply(image, as: image, to: &rest) }
    rest.appendTo = draft.previous?.session?.lowercased() ?? draft.appendTo
    rest.sessionID = draft.sessionID
    reviewRemote(rest, root: root, open: false)
  }

  /// Série jde do Neuložených relací; Dokončit ji při volném okně rovnou otevře.
  @discardableResult private func reviewRemote(_ draft: Draft, root: URL, open: Bool, quiet: Bool = false) -> Bool {
    let kept = unsavedQuickRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
      try fm.createDirectory(at: unsavedQuickRoot, withIntermediateDirectories: true)
      try fm.moveItem(at: root, to: kept)
      try stage(draft, root: kept)
    } catch {
      NSLog("Screenshot Note: remote series not kept: %@", error.localizedDescription)
      // Dávku z Fotek má iPhone dál u sebe; vrátí se zpět a pošle se znovu.
      if quiet {
        if fm.fileExists(atPath: kept.path), (try? fm.moveItem(at: kept, to: root)) == nil {
          try? fm.removeItem(at: kept)
        }
        return false
      }
      notifyRemote(
        LF(
          "Snímky z iPhonu se nepodařilo odložit. Zkopíruj si je ze složky %@.",
          fm.fileExists(atPath: kept.path) ? kept.path : root.path))
      return true
    }
    if open {
      openReview(draft, root: kept)
    } else if !terminatingRemote {
      CloudFolders.shared.notify(L("Snímky z iPhonu čekají na kontrolu. Najdeš je v menu Neuložené relace."))
    }
    return true
  }

  /// Otevře čekající sérii v okně, jen když je volné; jinak zůstane v Neuložených relacích.
  private func openReview(_ draft: Draft, root: URL) {
    guard !terminatingRemote else { return }
    let parked =
      (try? readDraft(draftRoot)).map { !$0.images.isEmpty || !$0.comment.isEmpty || !($0.title ?? "").isEmpty }
      ?? false
    guard composer == nil, !parked, !isBusy else {
      CloudFolders.shared.notify(L("Snímky z iPhonu čekají na kontrolu. Najdeš je v menu Neuložené relace."))
      return
    }
    // Okno a dotazy až po odpovědi iPhonu; modální dotaz by jinak držel frontu požadavků a hlídače.
    DispatchQueue.main.async { [weak self] in
      let parked =
        (try? readDraft(draftRoot)).map { !$0.images.isEmpty || !$0.comment.isEmpty || !($0.title ?? "").isEmpty }
        ?? false
      guard let self, !self.terminatingRemote, self.composer == nil, !parked, !self.isBusy,
        fm.fileExists(atPath: root.path)
      else { return }
      self.presentUnsaved((try? readDraft(root)) ?? draft, root: root)
    }
  }

  /// Čekající snímky + aktuální verze cílové relace; smazaná relace z nich udělá novou.
  func materializeRemote(_ draft: Draft, root: URL) throws -> Draft {
    guard let id = draft.appendTo else { return draft }
    guard let found = remoteSessions().first(where: { $0.id == id }) else {
      // Cloudová relace se může ještě stahovat nebo mít pozastavenou synchronizaci; o novou relaci rozhodne uživatel.
      if let topic = draft.topic, topic.cloudFolderID != nil, remoteTopics.contains(where: { $0.id == topic.id }) {
        throw CloudFailure(L("Relace ještě není stažená nebo je synchronizace pozastavená."))
      }
      var draft = draft
      draft.appendTo = nil
      return draft
    }
    var working = try workingDraft(from: found.session, topic: found.topic, root: root)
    working.images += draft.images
    // Popisky a otisky položek z Fotek jdou s čekajícími snímky.
    if let notes = draft.imageNotes { working.imageNotes = (working.imageNotes ?? [:]).merging(notes) { a, _ in a } }
    working.remoteKeys = draft.remoteKeys
    working.remoteFileKeys = draft.remoteFileKeys
    return working
  }

  /// ID nové cloudové relace: předem dané z iPhonu, pokud ho cloud ještě nemá.
  func cloudSessionID(_ draft: Draft) -> UUID {
    guard draft.previous == nil, let id = draft.sessionID.flatMap(UUID.init(uuidString:)) else { return UUID() }
    if let folder = draft.topic?.cloudFolderID, CloudLibrary.shared.isCommitted(id, folder: folder) { return UUID() }
    return id
  }

  /// Při ukončení appky jen do logu; modální okno by blokovalo odhlášení.
  func notifyRemote(_ message: String) {
    if terminatingRemote { NSLog("Screenshot Note: %@", message) } else { notifyLater(message) }
  }
}

/// Čekající složky, u kterých běží dotaz na obnovení nebo obnovení samo.
private var restoringRemoteRoots = Set<String>()

/// Cíl snímků z iPhonu: relace v Koši a ztracený přístup k týmu nad společným `DeliveryResolver`.
enum RemoteTargets {
  /// Klíč relace v okně; neuložené okno bez něj dostane ID nové relace předem.
  static func openKey(_ draft: inout Draft) -> String {
    if let key = (draft.previous?.session ?? draft.appendTo ?? draft.sessionID)?.lowercased() { return key }
    let id = UUID().uuidString.lowercased()
    draft.sessionID = id
    return id
  }

  /// Otevřená relace je v seznamu vždy a jako jediná označená; neuložená jde první.
  static func markOpen(_ sessions: [SessionInfo], open: SessionInfo?) -> [SessionInfo] {
    var list = sessions.map { session in
      var s = session
      s.isOpenOnMac = open?.id == s.id
      return s
    }
    if let open, !list.contains(where: { $0.id == open.id }) {
      var first = open
      first.isOpenOnMac = true
      list.insert(first, at: 0)
    }
    return list
  }

  /// Cloudové relace v Koši na webu; položky dostane náhrada se stejným názvem ve stejné složce.
  static func trashed(_ records: [SessionRecord], topics: [Topic]) -> [DeliveryLibrary.Session] {
    records.compactMap { record in
      guard record.isCloud, record.trashed == true,
        let topic = topics.first(where: { CloudFolders.inFolder(record, $0) })
      else { return nil }
      return DeliveryLibrary.Session(id: record.id, title: record.title, folderID: topic.id, trashed: true)
    }
  }

  /// Stejná relace v Koši dostane vždy stejnou náhradu, i před jejím uložením; `replacements` se doplní.
  /// Relace z týmové složky, ke které účet ztratil přístup, je `noAccess`: iPhone nabídne jinou relaci.
  static func resolve(
    _ target: SessionRef, in library: DeliveryLibrary, replacements: inout [String: String], records: [SessionRecord],
    lostFolders: Set<String>
  ) -> DeliveryDecision {
    var existing: String?
    if case .existing(let id) = target { existing = id }
    var assigned = replacements
    let decision = DeliveryResolver.resolve(target, in: library) {
      guard let id = existing else { return UUID().uuidString.lowercased() }
      if let known = assigned[id] { return known }
      let fresh = UUID().uuidString.lowercased()
      assigned[id] = fresh
      return fresh
    }
    replacements = assigned
    if decision == .reject(.unknownSession), let id = existing,
      let record = records.first(where: { $0.id == id && $0.isCloud && $0.trashed != true }),
      lostFolders.contains(record.folder ?? "")
    {
      return .reject(.noAccess)
    }
    return decision
  }
}

/// Popisek a otisk položky z Fotek podle souboru; jdou s ním při každém přejmenování.
struct RemoteExtras {
  var notes: [String: String] = [:]
  var fileKeys: [String: String] = [:]
  func only(_ images: [String]) -> RemoteExtras {
    RemoteExtras(notes: notes.filter { images.contains($0.key) }, fileKeys: fileKeys.filter { images.contains($0.key) })
  }
  func apply(_ image: String, as name: String, to draft: inout Draft) {
    if let note = notes[image] {
      var all = draft.imageNotes ?? [:]
      all[name] = note
      draft.imageNotes = all
    }
    if let key = fileKeys[image] {
      var all = draft.remoteFileKeys ?? [:]
      all[name] = key
      draft.remoteFileKeys = all
    }
  }
}
