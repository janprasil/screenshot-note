import AppKit

/// Odkaz z webu „Fotit do relace“: `<schéma>://capture?session=<uuid>` otevře okno uložené relace k doplnění.
/// Odkaz umí spustit jakákoli stránka: nic neuloží, nenahraje ani nepřepne účet, jen otevře okno, jako by uživatel relaci vybral sám.
enum CaptureLink {
  /// Schéma podle prostředí buildu (Info.plist); staging a lokální build mají vlastní.
  static var scheme: String? {
    let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
    return (types?.first?["CFBundleURLSchemes"] as? [String])?.first?.lowercased()
  }

  /// ID relace z odkazu; cokoli jiného (cizí schéma, jiná cesta, další parametry) je nil.
  static func session(from url: URL, scheme: String?) -> UUID? {
    guard let scheme, url.scheme?.lowercased() == scheme, url.host?.lowercased() == "capture",
      url.path.isEmpty || url.path == "/",
      url.user == nil, url.password == nil, url.fragment == nil,
      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, items.count == 1,
      items[0].name == "session", let value = items[0].value, value.count == 36
    else { return nil }
    return UUID(uuidString: value)
  }

  /// Odkaz, který spustil appku: AppKit ho může doručit dřív, než doběhne start (cloud, obnova konceptu).
  /// Čte a mění se jen z hlavního vlákna (delegát aplikace a jeho dispatch na main).
  nonisolated(unsafe) static var ready = false
  nonisolated(unsafe) static var pending: String?
  /// Relace, jejichž složka se právě zjišťuje na serveru; druhý klik na stejný odkaz nečeká na další dotaz.
  nonisolated(unsafe) static var lookups = Set<String>()
}

extension AppDelegate {
  func application(_ application: NSApplication, open urls: [URL]) {
    // Víc odkazů najednou (dvojklik) otevře jen první platný.
    guard let id = urls.lazy.compactMap({ CaptureLink.session(from: $0, scheme: CaptureLink.scheme) }).first else {
      return
    }
    // Před koncem startu počká; otevře ho applicationDidFinishLaunching.
    guard CaptureLink.ready else {
      CaptureLink.pending = id.uuidString.lowercased()
      return
    }
    openLinkedSession(id.uuidString.lowercased())
  }

  /// Volá konec applicationDidFinishLaunching: od teď se odkazy otevírají hned, čekající se otevře.
  func captureLinksReady() {
    CaptureLink.ready = true
    guard let id = CaptureLink.pending else { return }
    CaptureLink.pending = nil
    DispatchQueue.main.async { [weak self] in self?.openLinkedSession(id) }
  }

  /// Uložená relace s tímto ID v cloudové složce, kam jde ukládat bez dialogu. Odkaz přichází z webu, takže
  /// lokální kopie (třeba po vypnutí synchronizace) cílem není; cloudové složky se při čtení ani nepřevádějí.
  private func linkedSession(_ id: String) -> (topic: Topic, session: PreviousSession)? {
    let topics = Topics.all.filter {
      $0.cloudFolderID != nil && $0.savesLocally && !Topics.hasNoLocalDirectory($0) && !FolderDialogs.isMissing($0)
    }
    // Nejdřív index: čte se (a případně převádí na nový formát) jen složka, kde relace je, ne všechny.
    let file = SessionIndex.shared.all.first { $0.id.lowercased() == id }.map {
      URL(fileURLWithPath: $0.file).standardizedFileURL.path
    }
    let likely =
      file.map { path in
        topics.filter { path.hasPrefix(URL(fileURLWithPath: $0.folder).standardizedFileURL.path + "/") }
      } ?? []
    // Index může ukazovat na starou složku (přesun ve Finderu); pak se projdou i ostatní.
    for topic in likely + topics.filter({ topic in !likely.contains { $0.id == topic.id } }) {
      if let found = ((try? previousSessions(for: topic)) ?? []).first(where: { $0.target.session?.lowercased() == id })
      {
        return (topic, found)
      }
    }
    return nil
  }

  /// lookedUp: složka relace už se zjišťovala na serveru (synchronizace nebo dočasná kopie); nenalezená relace pak jen hlásí chybu.
  func openLinkedSession(_ id: String, attempt: Int = 0, lookedUp: Bool = false) {
    // Během snímání (i před zpožděným snímkem) se nic neukazuje, okno ani dotaz by skončily ve snímku; zkusí se znovu.
    // Stejně se počká na zavření modálního dialogu (třeba potvrzení smazání v cloudu); druhý dialog by se mu vnutil.
    if isBusy || !dialogsAllowed {
      // Po pěti minutách se pokus potichu zahodí; hláška by vzala fokus rozpracovanému snímání nebo dialogu.
      if attempt < 300 {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
          self?.openLinkedSession(id, attempt: attempt + 1, lookedUp: lookedUp)
        }
      }
      return
    }
    NSApp.activate(ignoringOtherApps: true)
    // Otevřené okno té relace se jen ukáže; cizí rozpracované okno se nemění.
    if let composer {
      if composer.draft.previous?.session?.lowercased() == id {
        composer.reveal()
      } else {
        showError(L("Otevřené okno poznámky nejdřív ulož nebo zavři a odkaz z webu otevři znovu."))
      }
      return
    }
    guard let found = linkedSession(id) else {
      if lookedUp { showError(Self.linkMissing) } else { openUnsyncedSession(id) }
      return
    }
    // V týmové složce smí do cizí relace přidávat jen autor nebo správce.
    if found.topic.cloudFolderID != nil,
      !(UUID(uuidString: id).map { CloudFolders.shared.mayChange($0, topic: found.topic) } ?? false)
    {
      showError(L("Do této relace nemůžeš přidávat snímky."))
      return
    }
    guard !parkedDraftBlocksLink() else { return }
    let root = fm.temporaryDirectory.appendingPathComponent("ScreenshotNote-" + UUID().uuidString)
    do {
      try fm.createDirectory(at: root, withIntermediateDirectories: true)
      let draft = try workingDraft(from: found.session, topic: found.topic, root: root)
      session = root
      present(draft, root: root)
      composer?.reveal()
    } catch {
      try? fm.removeItem(at: root)
      session = nil
      showError(error.localizedDescription)
    }
  }

  static var linkMissing: String {
    L("Tahle relace na tomto Macu není. Zkontroluj, že je její složka synchronizovaná a stažená, a odkaz otevři znovu.")
  }

  /// Rozpracovaný koncept má přednost; odkaz ho jen čte, nemění ani neřeší jeho cíl (to dělá běžné otevření z menu).
  /// Nečitelný koncept se nebere jako prázdný: odkaz by ho mohl nechat přepsat.
  func parkedDraftBlocksLink() -> Bool {
    let parked: Draft
    do { parked = try readDraft(draftRoot) } catch {
      showError(error.localizedDescription)
      return true
    }
    if !parked.images.isEmpty || !parked.comment.isEmpty || !(parked.title ?? "").isEmpty {
      showError(L("Máš rozpracovanou relaci. Ulož ji nebo zahoď a odkaz z webu otevři znovu."))
      return true
    }
    return false
  }

  /// Relace z odkazu, která na Macu není: složku zjistí ze serveru a nabídne její synchronizaci, nebo otevře jen tuto relaci
  /// v dočasné složce (snímky ze serveru, uložení jde frontou do cloudu, po zavření okna se složka smaže).
  func openUnsyncedSession(_ id: String) {
    guard let uuid = UUID(uuidString: id), CloudLibrary.shared.connection != nil else {
      showError(Self.linkMissing)
      return
    }
    guard !CaptureLink.lookups.contains(id) else { return }
    CaptureLink.lookups.insert(id)
    Task { @MainActor [weak self] in
      defer { CaptureLink.lookups.remove(id) }
      guard let self else { return }
      let folder: LinkedFolder
      do { folder = try await CloudFolders.shared.linkedFolder(of: uuid) } catch {
        showError(Self.linkMissing)
        return
      }
      // Během zjišťování mohlo začít snímání nebo se otevřít jiné okno; dotaz by se vnutil.
      // lookedUp:false: po skončení snímání nebo dialogu se nabídka zobrazí znovu (lookups už ID nedrží, defer proběhne dřív).
      guard !isBusy, dialogsAllowed, composer == nil else {
        DispatchQueue.main.async { [weak self] in self?.openLinkedSession(id) }
        return
      }
      switch folder {
      case .unknown: showError(Self.linkMissing)
      case .synced(let topic):
        // Složka se stahuje, relace ještě nedorazila: stáhne se jen tahle složka a zkusí se znovu.
        if let folderID = topic.cloudFolderID { await syncLinkedFolder(id, folder: folderID) }
        openLinkedSession(id, lookedUp: true)
      case .stopped(_, let local, let title):
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = LF(
          "Relace „%@“ je ve složce %@, která se na tomto Macu nesynchronizuje.",
          title.isEmpty ? L("Bez názvu") : title, local.displayName)
        alert.informativeText = L(
          "Po zapnutí synchronizace se relace otevře. Dočasně ji otevřít nejde, změny ve složce bez synchronizace se do cloudu nenahrají."
        )
        alert.addButton(withTitle: L("Znovu synchronizovat…"))
        let cancel = alert.addButton(withTitle: L("Zrušit"))
        cancel.keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn, await FolderDialogs.resumeSync(local) else { return }
        openLinkedSession(id, lookedUp: true)
      case .unmapped(let topic, let title):
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = LF(
          "Relace „%@“ je ve složce %@, kterou tento Mac nestahuje.", title.isEmpty ? L("Bez názvu") : title,
          topic.displayName)
        alert.informativeText = L(
          "Synchronizace stáhne složku do adresáře na tomto Macu a relaci pak otevře. Můžeš taky otevřít jen tuto relaci: stáhne se do dočasné složky, uložením se změny nahrají do cloudu a po zavření okna se dočasná kopie smaže."
        )
        alert.addButton(withTitle: L("Synchronizovat složku…"))
        alert.addButton(withTitle: L("Otevřít jen tuto relaci"))
        let cancel = alert.addButton(withTitle: L("Zrušit"))
        cancel.keyEquivalent = "\u{1b}"
        switch alert.runModal() {
        case .alertFirstButtonReturn:
          guard let mapped = mapLinkedFolder(topic), let folderID = mapped.cloudFolderID else { return }
          await syncLinkedFolder(id, folder: folderID)
          openLinkedSession(id, lookedUp: true)
        case .alertSecondButtonReturn: await openTemporarySession(uuid, topic: topic)
        default: return
        }
      }
    }
  }

  /// Stažení složky z odkazu. Běžící průchod si požadavek jen zapamatuje a vrátí se hned; počká se na jeho konec
  /// (i s odloženým průchodem této složky), každý ze tří pokusů nejvýš 40 s.
  @MainActor func syncLinkedFolder(_ id: String, folder: UUID) async {
    let store = CloudFolders.shared
    for _ in 0..<3 {
      await store.refresh(CloudLibrary.shared.connection, folders: [folder])
      var waited = 0
      while store.syncing && waited < 80 {
        try? await Task.sleep(nanoseconds: 500_000_000)
        waited += 1
      }
      if linkedSession(id) != nil { return }
    }
  }

  /// Adresář pro cloudovou složku: podsložka v nastavené nadřazené složce, jinak výběr. nil = zrušeno nebo chyba.
  @MainActor func mapLinkedFolder(_ topic: Topic) -> Topic? {
    do {
      if let root = FolderDialogs.cloudRoot, fm.fileExists(atPath: root.path) {
        try FolderDialogs.assign([topic], root: root, folders: .shared)
      } else {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = L("Vybrat")
        panel.message = LF("Vyber místní adresář pro cloudovou složku „%@“.", topic.displayName)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        try CloudFolders.shared.setFolder(topic, path: url.path)
      }
    } catch {
      showError(error.localizedDescription)
      return nil
    }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    return CloudFolders.shared.allTopics.first { $0.id == topic.id }
  }

  /// Jen tahle relace v dočasné složce; okno je stejné jako u uložené relace (přidat snímky, upravit text).
  @MainActor func openTemporarySession(_ id: UUID, topic: Topic) async {
    let root = fm.temporaryDirectory.appendingPathComponent("ScreenshotNote-" + UUID().uuidString)
    do {
      try fm.createDirectory(at: root, withIntermediateDirectories: true)
      let draft = try await CloudFolders.shared.temporaryCopy(id, topic: topic, root: root)
      guard draft.remote?.mayChange == true else {
        try? fm.removeItem(at: root)
        showError(L("Do této relace nemůžeš přidávat snímky."))
        return
      }
      // Mezitím otevřené okno nebo koncept mají přednost, stejně jako u stažené relace.
      guard composer == nil, !isBusy else {
        try? fm.removeItem(at: root)
        showError(L("Otevřené okno poznámky nejdřív ulož nebo zavři a odkaz z webu otevři znovu."))
        return
      }
      guard !parkedDraftBlocksLink() else {
        try? fm.removeItem(at: root)
        return
      }
      NSApp.activate(ignoringOtherApps: true)
      session = root
      present(draft, root: root)
      composer?.reveal()
    } catch {
      try? fm.removeItem(at: root)
      session = nil
      showError(error.localizedDescription)
    }
  }
}
