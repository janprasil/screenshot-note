import AppKit

enum FolderDialogs {
  /// Lokální složky, jejichž synchronizace se právě zapíná; mění se jen na hlavním vlákně.
  nonisolated(unsafe) private(set) static var working = Set<String>()
  @MainActor static func begin(_ ids: [String]) -> Bool {
    guard working.isDisjoint(with: ids) else { return false }
    working.formUnion(ids)
    NotificationCenter.default.post(name: .folderSyncWorkChanged, object: nil)
    return true
  }
  @MainActor static func end(_ ids: [String]) {
    working.subtract(ids)
    NotificationCenter.default.post(name: .folderSyncWorkChanged, object: nil)
  }
  @MainActor static func name(_ initial: String) -> String? {
    let alert = NSAlert()
    alert.messageText = L("cloud.folderDialogs.cloudFolderName")
    alert.addButton(withTitle: L("common.continue"))
    alert.addButton(withTitle: L("common.cancel"))
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 330, height: 28))
    field.stringValue = initial
    alert.accessoryView = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    return field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  /// Kam přesunout: osobní cloud, nebo tým, kde je uživatel owner/admin; nil = zrušeno.
  @MainActor static func library(for name: String, teams: [CloudLibraryRef], personal: Bool = true) -> CloudLibraryRef??
  {
    guard !teams.isEmpty else { return .some(nil) }
    let alert = NSAlert()
    alert.messageText = LF("cloud.folderDialogs.whereGo", name)
    alert.informativeText = L("cloud.folderDialogs.allTeamMembersSee")
    let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 330, height: 28), pullsDown: false)
    if personal { popup.addItem(withTitle: L("common.personalCloud")) }
    for team in teams { popup.addItem(withTitle: LF("common.teamNamed", team.name ?? L("common.team"))) }
    alert.accessoryView = popup
    alert.addButton(withTitle: L("common.continue"))
    alert.addButton(withTitle: L("common.cancel"))
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let index = popup.indexOfSelectedItem - (personal ? 1 : 0)
    return .some(index < 0 ? nil : teams[index])
  }
  @MainActor static func destination(_ initial: String) async throws -> Topic? {
    await CloudFolders.shared.refresh(CloudLibrary.shared.connection)
    if let error = CloudFolders.shared.lastError { throw CloudFailure(error) }
    let teams = try await CloudFolders.shared.manageableTeams()
    let personal = CloudFolders.shared.personalCloudAllowed
    guard personal || !teams.isEmpty else {
      planRequired()
      return nil
    }
    guard let choice = library(for: initial, teams: teams, personal: personal) else { return nil }
    let owner = choice?.id ?? CloudLibrary.shared.connection?.ownerID
    var title = initial
    for _ in 0..<20 {
      if let existing = CloudFolders.shared.topics.first(where: {
        $0.cloudOwnerID == owner && $0.name.lowercased() == title.lowercased()
      }) {
        let choice = ask(
          LF("cloud.folderDialogs.cloudFolderAlreadyExists", existing.name),
          L("cloud.folderDialogs.mergingAddsNotesFolder"),
          buttons: [L("cloud.folderDialogs.merge"), L("cloud.folderDialogs.rename"), L("common.skip")])
        if choice == 0 { return existing }
        guard choice == 1, let renamed = name(title) else { return nil }
        title = renamed
        continue
      }
      do { return try await CloudFolders.shared.create(title, team: choice) } catch let error as CloudFailure
        where error.code == .folderNameTaken
      { await CloudFolders.shared.refresh(CloudLibrary.shared.connection) }
    }
    throw CloudFailure.invalid
  }
  /// Cloud bez tarifu: vysvětlení a odkaz na tarify na webu.
  @MainActor static func planRequired() {
    let choice = ask(
      L("common.cloudRequiresActivePlan"),
      L("cloud.folderDialogs.folderStaysMacOnly"),
      buttons: [L("cloud.folderDialogs.openPlans"), L("common.close")])
    if choice == 0,
      let endpoint = CloudLibrary.shared.connection.flatMap({ CloudEndpoint($0.endpoint) })
    {
      NSWorkspace.shared.open(endpoint.path("/settings/plan"))
    }
  }
  /// Před přesunem ověří tarif; false = přesun nemá smysl nabízet.
  @MainActor static func cloudReady() async -> Bool {
    _ = try? await CloudFolders.shared.manageableTeams()
    if CloudFolders.shared.canMoveToCloud { return true }
    planRequired()
    return false
  }
  /// pairing omezí dávku na párování, ve kterém ji uživatel potvrdil.
  @MainActor static func move(_ sources: [Topic], confirm: Bool = true, pairing: UUID? = nil) async {
    guard await cloudReady() else { return }
    if confirm {
      let choice = ask(
        L("cloud.folderDialogs.moveLocalFoldersCloud"),
        L(
          "cloud.folderDialogs.recognizedScreenshotNoteNotes"
        ), buttons: [L("common.continue"), L("common.cancel")])
      guard choice == 0 else { return }
    }
    let ids = sources.map(\.id)
    guard begin(ids) else { return }
    defer { end(ids) }
    // Rozpracovaný přesun na pozadí se nejdřív dokončí; přesunuté složky se přeskočí.
    for _ in 0..<600 where FolderTransfers.shared.busy { try? await Task.sleep(nanoseconds: 100_000_000) }
    for source in sources where Topics.local.contains(where: { $0.id == source.id }) {
      if let pairing, CloudLibrary.shared.connection?.id != pairing { return }
      do {
        guard let target = try await destination(source.name) else { continue }
        let different =
          try !target.folder.isEmpty
          && !Topics.sameDestination(Topics.checkedDestination(target.folder), Topics.checkedDestination(source.folder))
        if different {
          let choice = ask(
            L("cloud.folderDialogs.cloudFolderAlreadyLocal"),
            L("cloud.folderDialogs.existingCloudDirectoryKept"),
            buttons: [L("common.continue"), L("common.skip")])
          if choice != 0 { continue }
        }
        // Kontext z prohlížeče přejde do cloudu jen se souhlasem; dřívější volba cloudové složky platí.
        if let id = target.cloudFolderID, !CloudContextPolicies.has(id) {
          var policy = source.contextPolicy ?? ContextPolicy()
          if policy.enabled { policy.enabled = confirmMovedContext(source) }
          CloudContextPolicies.set(policy, for: id)
        }
        if !(try await FolderTransfers.shared.move(source, to: target)) {
          showError(
            L(
              "cloud.folderDialogs.moveWaitingAllNotes"
            ))
          continue
        }
        // Nová cloudová složka převezme nastavení lokální složky.
        if let moved = CloudFolders.shared.topics.first(where: { $0.cloudFolderID == target.cloudFolderID }),
          moved.detail.isEmpty, !moved.combined, moved.markdownTemplate == nil, moved.combinedTemplate == nil
        {
          var settings = moved
          settings.detail = source.detail
          settings.combined = source.combined
          settings.combinedFile = source.combinedFile
          settings.markdownTemplate = source.markdownTemplate
          settings.combinedTemplate = source.combinedTemplate
          // Šablony položek jen místo zděděných výchozích; vlastní šablony cílové složky zůstanou.
          if moved.commentTemplate == nil || moved.commentTemplate == TemplateDefaults.shared.comment {
            settings.commentTemplate = source.commentTemplate
          }
          if moved.imageTemplate == nil || moved.imageTemplate == TemplateDefaults.shared.image {
            settings.imageTemplate = source.imageTemplate
          }
          if settings != moved { _ = try? await CloudFolders.shared.update(settings) }
        }
        // Výchozí název místní složky přejde na cloudovou, pokud ta vlastní nemá.
        if let title = source.defaultTitle,
          let moved = CloudFolders.shared.topics.first(where: { $0.cloudFolderID == target.cloudFolderID }),
          moved.defaultTitle == nil, moved.canManageCloudFolder
        {
          _ = try? await CloudFolders.shared.setDefaultTitle(moved, title)
        }
      } catch { showError(error.localizedDescription) }
    }
  }
  @MainActor private static func confirmMovedContext(_ source: Topic) -> Bool {
    ask(
      L("common.uploadBrowserContextCloud"),
      LF("cloud.folderDialogs.folderAttachesBrowserContext", source.name) + " "
        + L(
          "common.eachChromeScreenshotUploads"
        ), buttons: [L("common.turnOn"), L("cloud.folderDialogs.dontUpload")]) == 0
  }
  @MainActor private static var dismissed = Set<UUID>()
  /// Cloudové složky bez místního adresáře.
  @MainActor static func unmappedFolders(_ folders: CloudFolders = .shared) -> [Topic] {
    // Složky čekající na znovupropojení se neptají na nový adresář.
    let repairing = Set(folders.repairCandidates.compactMap(\.formerCloudFolderID))
    // Složky odpojené na tomto Macu zůstávají bez adresáře.
    return folders.topics.filter {
      $0.folder.isEmpty && $0.cloudFolderID != nil && !repairing.contains($0.cloudFolderID!) && !folders.isDetached($0)
    }
  }
  /// Odložený výběr adresářů se v tomto běhu aplikace znovu nenabízí.
  @MainActor static func dismissMapping(_ topics: [Topic]) { dismissed.formUnion(topics.compactMap(\.cloudFolderID)) }
  /// Nabídka nahrání lokálních složek platí jednou pro každé párování.
  static func transferOfferKey(_ c: CloudConnection, owner: UUID) -> String {
    "folder-transfer-offer:" + sessionFingerprint(Data((c.endpoint + owner.uuidString + c.id.uuidString).utf8))
  }
  /// Výchozí nadřazená složka cloudu; nastavená = nové složky dostanou podsložku bez dotazu.
  static var cloudRoot: URL? {
    get { UserDefaults.standard.string(forKey: "cloudFolderRoot").map { URL(fileURLWithPath: $0, isDirectory: true) } }
    set {
      if let newValue {
        UserDefaults.standard.set(newValue.path, forKey: "cloudFolderRoot")
      } else {
        UserDefaults.standard.removeObject(forKey: "cloudFolderRoot")
      }
    }
  }
  @MainActor private static var deferredHeld = Set<String>()
  @MainActor private static var deferredDeletes = Set<String>()
  /// Relace smazané z disku: jeden dotaz na složku a dávku; Esc/Později se zeptá až při dalším spuštění.
  @MainActor static func confirmDeletes(folders: CloudFolders = .shared) async {
    var changed = false
    for (topic, records) in folders.deletePrompts {
      let batch = records.map(\.id).sorted().joined(separator: ",")
      guard !deferredDeletes.contains(batch) else { continue }
      NSApp.activate(ignoringOtherApps: true)
      let alert = NSAlert()
      if records.count == 1 {
        alert.messageText = LF(
          "cloud.folderDialogs.sessionDeletedDiskMove", records[0].title)
      } else {
        alert.messageText = LP(
          records.count, "cloud.folderDialogs.sessionsDeletedDiskFolder.few",
          "cloud.folderDialogs.sessionsDeletedDiskFolder.few", "cloud.folderDialogs.sessionsDeletedDiskFolder.many",
          topic.displayName, records.count)
        alert.informativeText =
          records.prefix(5).map { "• " + $0.title }.joined(separator: "\n") + (records.count > 5 ? "\n…" : "") + "\n\n"
          + L("cloud.folderDialogs.moveThemWebTrash")
      }
      alert.addButton(withTitle: L("cloud.folderDialogs.moveTrash"))
      alert.addButton(withTitle: L("cloud.folderDialogs.restoreDisk"))
      let later = alert.addButton(withTitle: L("common.later"))
      later.keyEquivalent = "\u{1b}"
      alert.showsSuppressionButton = true
      alert.suppressionButton?.title = L("cloud.folderDialogs.dontAskAgain")
      alert.window.level = .modalPanel
      let response = alert.runModal()
      let suppress = alert.suppressionButton?.state == .on
      switch response {
      case .alertFirstButtonReturn:
        folders.resolveDeletePrompt(topic, trash: true, suppress: suppress)
        changed = true
      case .alertSecondButtonReturn:
        folders.resolveDeletePrompt(topic, trash: false, suppress: suppress)
        changed = true
      default:
        deferredDeletes.insert(batch)
        if suppress { try? folders.setConfirmLocalDeletes(topic, false) }
      }
    }
    if changed { await folders.refresh(CloudLibrary.shared.connection) }
  }
  /// Zadržené hromadné mazání se hned zeptá; „Později“ platí pro tuto dávku do konce běhu aplikace.
  @MainActor static func resolveHeld(folders: CloudFolders = .shared, manual: Bool = false) async {
    var changed = false
    for (topic, count) in folders.heldFolders {
      let batch = folders.heldBatch(topic)
      if !manual && deferredHeld.contains(batch) { continue }
      NSApp.activate(ignoringOtherApps: true)
      let choice = ask(
        LP(
          count, "cloud.folderDialogs.sessionsDisappearedFolderMove.one",
          "cloud.folderDialogs.sessionsDisappearedFolderMove.few",
          "cloud.folderDialogs.sessionsDisappearedFolderMove.many", topic.displayName,
          count),
        buttons: [
          L("cloud.folderDialogs.moveTrash"), L("cloud.folderDialogs.downloadSessionsAgain"), L("common.later"),
        ], onTop: true)
      switch choice {
      case 0:
        folders.resolveHeld(topic, trash: true)
        changed = true
      case 1:
        folders.resolveHeld(topic, trash: false)
        changed = true
      default: deferredHeld.insert(batch)
      }
    }
    if changed { await folders.refresh(CloudLibrary.shared.connection) }
  }
  /// Po přihlášení nabídne znovupropojení dřívějších cloudových složek tohoto účtu.
  @MainActor static func offerRepair(folders: CloudFolders = .shared) async {
    guard let c = CloudLibrary.shared.connection, let owner = c.ownerID else { return }
    let key = "repair-declined:" + sessionFingerprint(Data((c.endpoint + owner.uuidString).utf8))
    let declined = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    let candidates = folders.repairCandidates.filter { !declined.contains($0.id) }
    guard !candidates.isEmpty else { return }
    let answer = FolderListDialog().run(
      title: L("cloud.folderDialogs.reconnectFoldersCloud"),
      message: L(
        "cloud.folderDialogs.localFoldersUsedBelong"
      ),
      folders: candidates, checkboxes: true, buttons: [L("cloud.folderDialogs.reconnect"), L("common.notNow")])
    let accepted = answer.choice == 0
    var rejected = declined
    for (topic, checked) in zip(candidates, answer.checked) {
      guard accepted, checked else {
        rejected.insert(topic.id)
        continue
      }
      do {
        if !(try await folders.repair(topic)) {
          showError(
            L(
              "cloud.folderDialogs.moveWaitingAllNotes"
            ))
        }
      } catch { showError(error.localizedDescription) }
    }
    UserDefaults.standard.set(Array(rejected), forKey: key)
  }
  /// Na webu smazaná složka: zachovat jako lokální, nebo přesunout do Koše v macOS.
  @MainActor static func resolveDeleted(folders: CloudFolders = .shared) {
    for record in folders.deletedRemotely {
      NSApp.activate(ignoringOtherApps: true)
      let alert = NSAlert()
      alert.messageText = LF(
        "cloud.folderDialogs.folderDeletedCloudKeep", record.topic.displayName)
      alert.informativeText =
        record.folder
        + (folders.hasUnknownFiles(record.folder)
          ? "\n\n"
            + L(
              "common.folderContainsOtherFiles"
            ) : "")
      alert.addButton(withTitle: L("cloud.folderDialogs.keepLocal"))
      alert.addButton(withTitle: L("common.delete"))
      alert.addButton(withTitle: L("common.later"))
      // Obnovení na webu během dotazu dialog zavře.
      let observer = NotificationCenter.default.addObserver(forName: .cloudFoldersChanged, object: nil, queue: .main) {
        _ in
        MainActor.assumeIsolated {
          if !folders.deletedRemotely.contains(where: { $0.id == record.id }), NSApp.modalWindow === alert.window {
            NSApp.abortModal()
          }
        }
      }
      let response = alert.runModal()
      NotificationCenter.default.removeObserver(observer)
      guard folders.deletedRemotely.contains(where: { $0.id == record.id }) else { continue }
      do {
        switch response {
        case .alertFirstButtonReturn: rememberMoved(try folders.keepDeleted(record.id))
        case .alertSecondButtonReturn: try folders.discardDeleted(record.id)
        default: break
        }
      } catch { showError(error.localizedDescription) }
    }
  }
  /// Cloudové složky bez místního adresáře dostanou adresář hned po připojení.
  @MainActor static func mapUnmapped(folders: CloudFolders = .shared) async {
    let unmapped = unmappedFolders(folders)
    guard !unmapped.isEmpty else { return }
    // Nastavená nadřazená složka: podsložky bez dotazu; chybí-li adresář, zeptá se jako dřív.
    if let root = cloudRoot, fm.fileExists(atPath: root.path) {
      // Starší nadřazená složka uvnitř jiné složky se zruší a appka se zeptá jako dřív.
      if (try? Topics.validateParent(root, among: folders.allTopics.filter { !$0.folder.isEmpty } + Topics.local))
        == nil
      {
        cloudRoot = nil
      } else {
        do {
          try assign(unmapped, root: root, folders: folders)
          NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
          await folders.refresh(CloudLibrary.shared.connection)
          return
        } catch { showError(error.localizedDescription) }
      }
    }
    guard unmapped.contains(where: { !dismissed.contains($0.cloudFolderID!) }) else { return }
    let answer = FolderListDialog().run(
      title: L("common.cloudFoldersNeedLocal"),
      message: L("common.eachCloudFolderStored"),
      folders: unmapped, checkboxes: false,
      buttons: [L("common.oneParentFolderEllipsis"), L("common.eachSeparatelyEllipsis"), L("common.later")])
    var mapped = false
    switch answer.choice {
    case 0:
      guard
        let root = chooseDirectory(
          message: L(
            "cloud.subfoldersNamedAfterCloud"
          ))
      else { break }
      do {
        try assign(unmapped, root: root, folders: folders)
        mapped = true
        cloudRoot = root
      } catch { showError(error.localizedDescription) }
    case 1:
      for topic in unmapped {
        guard
          let url = chooseDirectory(message: LF("common.chooseLocalDirectoryCloud", topic.displayName))
        else { continue }
        do {
          try folders.setFolder(topic, path: url.path)
          mapped = true
        } catch { showError(error.localizedDescription) }
      }
    default: break
    }
    // Zrušený výběr se v tomto běhu aplikace znovu nenabízí.
    dismissed.formUnion(folders.topics.filter { $0.folder.isEmpty }.compactMap(\.cloudFolderID))
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    if mapped { await folders.refresh(CloudLibrary.shared.connection) }
  }
  /// Podsložky podle názvů; kolize dostanou číselnou příponu.
  static func assign(_ topics: [Topic], root: URL, folders: CloudFolders) throws {
    // Nadřazená složka nesmí ležet v jiné složce, jinak by každá podsložka byla vnořená.
    try Topics.validateParent(
      root, among: folders.allTopics.filter { !topics.map(\.id).contains($0.id) } + Topics.local)
    for topic in topics {
      let base = folderName(topic.name)
      var index = 1
      while true {
        let candidate = root.appendingPathComponent(index == 1 ? base : base + " \(index)", isDirectory: true)
        var directory: ObjCBool = false
        // Existující neprázdný adresář se nepřebírá, aby do něj stahování nepřimíchalo cizí soubory.
        let exists = fm.fileExists(atPath: candidate.path, isDirectory: &directory)
        let blocked =
          exists
          && (!directory.boolValue
            || ((try? fm.contentsOfDirectory(atPath: candidate.path)) ?? []).contains { !$0.hasPrefix(".") })
        if !blocked, (try? folders.setFolder(topic, path: candidate.path, namedAfter: topic.name)) != nil { break }
        index += 1
        guard index <= 100 else {
          throw CloudFailure(LF("cloud.folderDialogs.notFindFreeDirectory", topic.displayName))
        }
      }
    }
  }
  @MainActor private static var deferredMissing = Set<String>()
  /// Složky se zmizelým místním adresářem: cloudové po synchronizaci, lokální podle dřívějších relací.
  static func missingFolders(_ folders: CloudFolders = .shared) -> [Topic] {
    folders.missingRoots + Topics.local.filter(Topics.missingLocal)
  }
  /// Před uložením snímku: chybějící adresář se nevytváří potichu.
  static func isMissing(_ topic: Topic, folders: CloudFolders = .shared) -> Bool {
    topic.cloudFolderID != nil ? folders.missingRoots.contains { $0.id == topic.id } : Topics.missingLocal(topic)
  }
  /// Dotaz u složek se zmizelým adresářem; Později platí do dalšího spuštění (z menu se zeptá znovu).
  @MainActor static func resolveMissing(folders: CloudFolders = .shared, manual: Bool = false) async {
    var changed = false
    // Sám se ptá jen u cloudových složek; lokální čeká na menu nebo na další snímek.
    for topic in missingFolders(folders)
    where manual || (topic.cloudFolderID != nil && !deferredMissing.contains(topic.id)) {
      if askMissing(topic, folders: folders) != nil { changed = true } else { deferredMissing.insert(topic.id) }
    }
    if changed { await folders.refresh(CloudLibrary.shared.connection) }
  }
  static func missingAlert(_ topic: Topic, capture: Bool) -> NSAlert {
    let cloud = topic.cloudFolderID != nil
    return makeAlert(
      LF("common.localDirectoryFolderMissing", topic.displayName),
      (cloud
        ? L(
          "cloud.folderDialogs.sessionsCloudNothingDeleted"
        ) : L("cloud.folderDialogs.directoryDeletedMovedCreate")) + "\n\n"
        + (topic.folder as NSString).abbreviatingWithTildeInPath,
      buttons: [
        cloud ? L("cloud.folderDialogs.downloadAgain") : L("cloud.folderDialogs.createAgain"),
        L("cloud.folderDialogs.chooseAnotherDirectoryEllipsis"),
      ]
        + (cloud ? [L("cloud.folderDialogs.disconnectMac")] : []) + [capture ? L("common.cancel") : L("common.later")],
      escape: true,
      onTop: true)
  }
  /// Jeden dotaz: cloud Stáhnout znovu / Vybrat jiný adresář… / Odpojit na tomto Macu, lokální Vytvořit znovu / Vybrat jiný adresář…
  /// Vrací aktuální složku po vyřešení, nil = Později nebo Zrušit.
  @MainActor static func askMissing(_ topic: Topic, folders: CloudFolders = .shared, capture: Bool = false) -> Topic? {
    NSApp.activate(ignoringOtherApps: true)
    let cloud = topic.cloudFolderID != nil
    let alert = missingAlert(topic, capture: capture)
    let response = alert.runModal()
    do {
      switch response {
      case .alertFirstButtonReturn:
        if cloud {
          try folders.redownload(topic)
        } else {
          try Topics.ensureVolume(topic.folder)
          try fm.createDirectory(at: topic.destination, withIntermediateDirectories: true)
        }
      case .alertSecondButtonReturn:
        guard
          let url = chooseDirectory(
            message: LF("cloud.folderDialogs.chooseLocalDirectoryFolder", topic.displayName),
            start: topic.destination.deletingLastPathComponent())
        else { return nil }
        if cloud { try folders.relocate(topic, path: url.path) } else { try Topics.relocateLocal(topic, to: url) }
      case .alertThirdButtonReturn where cloud: try folders.detach(topic)
      default: return nil
      }
    } catch {
      showError(error.localizedDescription)
      return nil
    }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    return Topics.all.first { $0.id == topic.id } ?? folders.allTopics.first { $0.id == topic.id } ?? topic
  }
  /// Obsah potvrzení „Přestat synchronizovat na tomto Macu“; tlačítka v pořadí dialogu.
  struct StopSyncPrompt {
    let title: String
    let info: String
    let buttons: [String]
    let deleteOption: String?
    let warning: Bool
    // Index tlačítka „Nejdřív odeslat změny“, pokud ho dialog má.
    var sendFirst: Int? { buttons.count == 3 ? 1 : nil }
  }
  static func stopSyncPrompt(_ topic: Topic, pending: Int, online: Bool) -> StopSyncPrompt {
    let team = topic.cloudTeam == true
    var info = [
      team
        ? L(
          "cloud.folderDialogs.detachedCopyStaysMac"
        )
        : L(
          "cloud.folderDialogs.localFilesStayFolder"
        )
    ]
    if pending > 0 {
      info.append(
        LP(
          pending, "cloud.folderDialogs.changesNotCloudDont.one",
          "cloud.folderDialogs.changesNotCloudDont.few",
          "cloud.folderDialogs.changesNotCloudDont.many", pending))
    }
    if !online { info.append(L("cloud.folderDialogs.macOfflineOnlyFolder")) }
    // Smazat z cloudu jde jen u osobní složky a jen online; výchozí vypnuto.
    return StopSyncPrompt(
      title: team
        ? LF("cloud.folderDialogs.stopSyncingTeamFolder", topic.displayName)
        : LF("cloud.folderDialogs.stopSyncingFolderMac", topic.displayName),
      info: info.joined(separator: "\n\n"),
      buttons: [L("cloud.folderDialogs.stopSyncing")]
        + (pending > 0 && online ? [L("cloud.folderDialogs.sendChangesFirst")] : []) + [
          L("common.cancel")
        ],
      deleteOption: !team && online ? L("cloud.folderDialogs.deleteCloud30Days") : nil, warning: pending > 0)
  }
  static func stopSyncAlert(_ topic: Topic, pending: Int, online: Bool) -> NSAlert {
    let prompt = stopSyncPrompt(topic, pending: pending, online: online)
    let alert = NSAlert()
    alert.alertStyle = prompt.warning ? .warning : .informational
    alert.icon = NSImage(systemSymbolName: "icloud.slash", accessibilityDescription: nil)?.withSymbolConfiguration(
      NSImage.SymbolConfiguration(pointSize: 48, weight: .regular).applying(
        .init(hierarchicalColor: prompt.warning ? .systemOrange : AppPalette.accent)))
    alert.messageText = prompt.title
    alert.informativeText = prompt.info
    for title in prompt.buttons { alert.addButton(withTitle: title) }
    alert.buttons.last?.keyEquivalent = "\u{1b}"
    if let option = prompt.deleteOption {
      alert.showsSuppressionButton = true
      alert.suppressionButton?.title = option
      alert.suppressionButton?.state = .off
    }
    alert.window.level = .modalPanel
    return alert
  }
  /// Přestat synchronizovat cloudovou složku na tomto Macu; vrací lokální složku, nil = zrušeno.
  /// `ask` vrací index tlačítka a stav volby mazání z cloudu (testy bez oken).
  @MainActor static func stopSync(
    _ topic: Topic, folders: CloudFolders = .shared, library: CloudLibrary = .shared,
    transfers: FolderTransfers = .shared, ask: ((StopSyncPrompt) -> (Int, Bool))? = nil
  ) async -> Topic? {
    guard let id = topic.cloudFolderID else { return nil }
    let online =
      library.connection?.ownerID != nil && !library.needsRepair && library.connection?.endpoint == topic.cloudOrigin
    var trash = false
    while true {
      let sessions = folders.sessionIDs(topic)
      let pending =
        library.folderQueue(folder: id, sessions: sessions).count + library.folderRemovals(sessions: sessions).count
      let prompt = stopSyncPrompt(topic, pending: pending, online: online)
      let (choice, checked): (Int, Bool)
      if let ask {
        (choice, checked) = ask(prompt)
      } else {
        NSApp.activate(ignoringOtherApps: true)
        let alert = stopSyncAlert(topic, pending: pending, online: online)
        choice = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        checked = alert.suppressionButton?.state == .on
      }
      if choice == prompt.sendFirst {
        // Nejdřív odeslat: fronta a stažení proběhnou a dialog se ukáže znovu s aktuálním počtem.
        await library.sync()
        await folders.refresh(library.connection)
        continue
      }
      guard choice == 0 else { return nil }
      trash = checked && prompt.deleteOption != nil
      break
    }
    // Probíhající nahrávání, stahování nebo přesun složky se nejdřív dokončí.
    for _ in 0..<300 where library.syncing || folders.syncing || transfers.busy {
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    guard !library.syncing, !folders.syncing, !transfers.busy else {
      showError(L("cloud.folderDialogs.syncProgressTryAgain"))
      return nil
    }
    // Od tohoto místa bez čekání: fronta se už nezmění pod rukama.
    let sessions = folders.sessionIDs(topic)
    let items = library.folderQueue(folder: id, sessions: sessions)
    let removals = library.folderRemovals(sessions: sessions)
    let local: Topic?
    do { local = try folders.stopSync(topic) } catch {
      showError(error.localizedDescription)
      return nil
    }
    transfers.dropPlans(target: id)
    // Neodeslané změny zůstanou na Macu: úprava textu v místním souboru, nové snímky jako samostatná relace.
    var failed: [String] = []
    for item in items {
      if item.kind == .edit, let fields = library.editFields(item), let local,
        folders.keepLocalEdit(item.sessionID, fields, base: try? Topics.checkedDestination(local.folder))
      {
        try? library.discardParked(item, permanently: true)
        continue
      }
      // Nepovedené uložení se odloží (Odložené…), fronta ho neodešle.
      guard let local, !local.folder.isEmpty,
        (try? library.saveParkedLocally(item, to: local.destination, onlyAdded: item.kind == .addition)) != nil
      else {
        failed.append(item.title)
        try? library.parkStopped(item)
        continue
      }
    }
    library.dropRemovals(removals)
    if !failed.isEmpty {
      showError(
        LF(
          "cloud.folderDialogs.someUnsentChangesNot",
          failed.joined(separator: ", ")))
    }
    if trash, let local {
      do { try await folders.trashStopped(local) } catch {
        showError(
          L("cloud.folderDialogs.folderDisconnectedMacBut") + " "
            + error.localizedDescription)
      }
    }
    return local ?? Topics.all.first
  }
  /// Znovu zapnout synchronizaci lokální kopie dřívější cloudové složky; relace se párují podle ID.
  @MainActor static func resumeSync(_ local: Topic, folders: CloudFolders = .shared) async -> Bool {
    guard folders.isStopped(local) else {
      if local.detachedCopy == true { showError(L("cloud.folderDialogs.teamFolderNoLonger")) }
      return false
    }
    let choice = ask(
      local.detachedCopy == true
        ? LF("cloud.folderDialogs.syncFolderTeamAgain", local.name, local.formerCloudOwnerName ?? L("common.team"))
        : LF("cloud.folderDialogs.syncFolderCloudAgain", local.name),
      L(
        "cloud.folderDialogs.sessionsNotCloudUploaded"
      ), buttons: [L("common.sync"), L("common.cancel")], escape: true)
    guard choice == 0, begin([local.id]) else { return false }
    defer { end([local.id]) }
    do {
      try folders.resumeStopped(local)
      if !(try await folders.repair(local)) {
        showError(
          L("cloud.folderDialogs.moveWaitingAllNotes"))
      }
    } catch {
      folders.restopStopped(local)
      showError(error.localizedDescription)
      return false
    }
    return true
  }
  /// Cloudová složka bez místního adresáře: ukládání se zastaví, dokud se adresář nevybere.
  @MainActor static func askUnmapped(_ topic: Topic, folders: CloudFolders = .shared) -> Topic? {
    NSApp.activate(ignoringOtherApps: true)
    let choice = ask(
      LF("cloud.folderDialogs.folderNoLocalDirectory", topic.displayName),
      L("cloud.folderDialogs.chooseFolderMacFirst"), buttons: [L("cloud.chooseFolderEllipsis"), L("common.cancel")])
    guard choice == 0 else { return nil }
    guard let url = chooseDirectory(message: LF("common.chooseLocalDirectoryCloud", topic.displayName))
    else { return nil }
    do { try folders.setFolder(topic, path: url.path) } catch {
      showError(error.localizedDescription)
      return nil
    }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    return Topics.all.first { $0.id == topic.id } ?? folders.allTopics.first { $0.id == topic.id }
  }
  /// Odložené a osiřelé položky cloudové fronty: Zkusit znovu, Uložit lokálně, Zahodit.
  @MainActor static func resolveParked(library: CloudLibrary = .shared) {
    for item in library.parkedItems {
      NSApp.activate(ignoringOtherApps: true)
      let title =
        item.stranded
        ? LF("cloud.folderDialogs.sessionWaitingQueueAnother", item.title)
        : item.kind == .removal
          ? LF("cloud.folderDialogs.pageContextSessionNot", item.title)
          : LF("cloud.folderDialogs.sessionNotUploadedCloud", item.title)
      var info: [String] = []
      switch item.kind {
      case .upload: info.append(L("cloud.folderDialogs.newSessionScreenshots"))
      case .addition: info.append(L("cloud.folderDialogs.additionalScreenshotsExistingSession"))
      case .edit: info.append(L("cloud.folderDialogs.textEditSession"))
      case .removal: info.append(L("cloud.folderDialogs.removalPageContextHar"))
      }
      if let reason = item.reason { info.append(reason) }
      if item.stranded { info.append(L("cloud.folderDialogs.uploadOnceSameAccount")) }
      var buttons: [String] = []
      var actions: [String] = []
      if item.retryable {
        buttons.append(L("cloud.folderDialogs.tryAgain"))
        actions.append("retry")
      }
      if item.kind != .removal {
        buttons.append(L("cloud.folderDialogs.saveLocallyEllipsis"))
        actions.append("save")
      }
      buttons += [L("cloud.folderDialogs.discardEllipsis"), L("common.later")]
      actions += ["discard", "later"]
      let choice = ask(title, info.joined(separator: "\n\n"), buttons: buttons, escape: true, onTop: true)
      guard actions.indices.contains(choice), actions[choice] != "later" else { break }
      do {
        switch actions[choice] {
        case "retry":
          try library.retryParked(item)
          Task { @MainActor in await library.sync() }
        case "save":
          guard
            let url = chooseDirectory(
              prompt: L("cloud.folderDialogs.saveHere"),
              message: L("cloud.folderDialogs.chooseLocalFolderSession"),
              start: Topics.local.first(where: \.savesLocally)?.destination)
          else { continue }
          NSWorkspace.shared.activateFileViewerSelecting([try library.saveParkedLocally(item, to: url)])
        default:
          let confirm = NSAlert()
          confirm.messageText =
            item.kind == .removal
            ? LF("cloud.folderDialogs.discardContextRemovalSession", item.title)
            : LF("cloud.folderDialogs.discardSession", item.title)
          confirm.informativeText =
            item.kind == .removal
            ? L("cloud.folderDialogs.attachmentsNotRemovedStay")
            : L("cloud.folderDialogs.itemMovedMacosTrash")
          confirm.addButton(withTitle: L("common.discard")).hasDestructiveAction = true
          confirm.addButton(withTitle: L("common.cancel"))
          if confirm.runModal() == .alertFirstButtonReturn {
            try library.discardParked(item, permanently: item.kind == .removal)
          }
        }
      } catch { showError(error.localizedDescription) }
    }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  static func folderName(_ name: String) -> String {
    let forbidden = CharacterSet(charactersIn: "/:\\").union(.controlCharacters)
    let clean = String(String.UnicodeScalarView(name.unicodeScalars.map { forbidden.contains($0) ? "_" : $0 }))
      .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
    return clean.isEmpty ? "Cloud" : String(clean.prefix(100))
  }
}
/// Výchozí a poslední složka následují složku po změně cloud ↔ lokální.
