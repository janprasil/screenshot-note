import AppKit

extension TopicSettings {
  @objc func chooseCloudRoot() {
    guard
      let url = chooseDirectory(
        message: L("V této složce se vytvoří podsložky pojmenované podle cloudových složek."),
        start: FolderDialogs.cloudRoot)
    else { return }
    do { try Topics.validateParent(url, among: Topics.all) } catch {
      showError(error.localizedDescription)
      return
    }
    FolderDialogs.cloudRoot = url
    Task { @MainActor in await FolderDialogs.mapUnmapped() }
  }
  @objc func resetCloudRoot() { FolderDialogs.cloudRoot = nil }
  @objc func syncSelected() {
    guard let topic = list.first(where: { $0.id == editingID }), !FolderDialogs.working.contains(topic.id) else {
      return
    }
    if topic.cloudFolderID != nil {
      syncNow()
      return
    }
    if signedIn, !CloudFolders.shared.canMoveToCloud {
      Task { @MainActor in
        if await FolderDialogs.cloudReady() {
          self.updateMode()
          self.syncSelected()
        } else {
          self.updateMode()
        }
      }
      return
    }
    guard signedIn else { return }
    // Přesun pracuje s uloženou složkou; neuložené změny by se ztratily.
    if hasUnsavedChanges {
      showError(L("Nejdřív ulož změny složky, pak ji synchronizuj s cloudem."))
      return
    }
    // Dřívější cloudová složka odpojená na tomto Macu se vrátí do stejné cloudové složky.
    if CloudFolders.shared.isStopped(topic) || topic.detachedCopy == true {
      Task { @MainActor in
        guard await FolderDialogs.resumeSync(topic) else { return }
        self.list = Topics.all
        if let target = self.list.first(where: {
          $0.cloudFolderID != nil && $0.cloudFolderID == topic.formerCloudFolderID
        }) {
          self.editingID = target.id
        }
        self.reloadFolders()
      }
      return
    }
    Task { @MainActor in
      await FolderDialogs.move([topic])
      self.list = Topics.all
      if let moved = CloudFolders.shared.records.first(where: { $0.migratedLocalIDs?.contains(topic.id) == true }),
        let target = self.list.first(where: { $0.cloudFolderID == moved.id })
      {
        self.editingID = target.id
      }
      self.reloadFolders()
    }
  }
  /// Smaže složku: cloudovou i na webu (30 dní v Koši), adresář jde do Koše v macOS.
  @objc func syncNow() {
    Task { @MainActor in
      await CloudLibrary.shared.sync()
      await CloudFolders.shared.refresh(CloudLibrary.shared.connection)
    }
  }
  @objc func showSyncMenu() {
    let menu = NSMenu()
    menu.autoenablesItems = false
    let now = NSMenuItem(title: L("Synchronizovat teď"), action: #selector(syncNow), keyEquivalent: "")
    now.target = self
    now.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)
    menu.addItem(now)
    menu.addItem(.separator())
    let stop = NSMenuItem(
      title: L("Přestat synchronizovat na tomto Macu…"), action: #selector(stopSyncSelected), keyEquivalent: "")
    stop.target = self
    stop.image = NSImage(systemSymbolName: "icloud.slash", accessibilityDescription: nil)
    menu.addItem(stop)
    menu.popUp(
      positioning: nil,
      at: NSPoint(x: 0, y: syncMenuButton.isFlipped ? syncMenuButton.bounds.maxY + 4 : syncMenuButton.bounds.minY - 4),
      in: syncMenuButton)
  }
  @objc func stopSyncSelected() {
    guard let topic = list.first(where: { $0.id == editingID }), topic.cloudFolderID != nil else { return }
    if hasUnsavedChanges {
      showError(L("Nejdřív ulož změny složky, pak synchronizaci ukonči."))
      return
    }
    Task { @MainActor in
      guard let local = await FolderDialogs.stopSync(topic) else { return }
      self.list = Topics.all
      self.editingID = local.id
      self.reloadFolders()
    }
  }
  @objc func deleteTopic() {
    guard let topic = list.first(where: { $0.id == editingID }) else { return }
    let alert = NSAlert()
    alert.messageText = LF("Smazat složku „%@“?", topic.displayName)
    alert.informativeText =
      topic.cloudFolderID != nil
      ? L("Složka se smaže i v cloudu (bude 30 dní v Koši na webu). Lokální soubory se přesunou do Koše v macOS.")
      : L("Složka zmizí z aplikace a její lokální soubory se přesunou do Koše v macOS.")
    // Cizí soubory v adresáři zůstávají; uživatel to ví předem.
    if !topic.folder.isEmpty, CloudFolders.shared.hasUnknownFiles(topic.folder) {
      alert.informativeText +=
        "\n\n"
        + L(
          "Adresář obsahuje i jiné soubory. Ty zůstanou na místě; do Koše v macOS se přesunou jen poznámky Screenshot Note."
        )
    }
    alert.addButton(withTitle: L("Smazat"))
    alert.addButton(withTitle: L("Zrušit"))
    alert.buttons[0].hasDestructiveAction = true
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    Task { @MainActor in
      do {
        if topic.cloudFolderID != nil {
          try await CloudFolders.shared.trashFolder(topic)
        } else {
          try CloudFolders.shared.deleteLocalFolder(topic)
        }
        self.editingID = nil
        self.list = Topics.all
        self.reloadFolders()
      } catch { showError(error.localizedDescription) }
    }
  }
  @objc func toggleAskBeforeDelete() {
    guard askBeforeDelete.state == .on, let topic = list.first(where: { $0.id == editingID }) else { return }
    do {
      try CloudFolders.shared.setConfirmLocalDeletes(topic, true)
      list = Topics.all
      updateMode()
    } catch {
      askBeforeDelete.state = .off
      showError(error.localizedDescription)
    }
  }
}
