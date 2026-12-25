import AppKit

extension TopicSettings {
  @objc func chooseCloudRoot() {
    guard
      let url = chooseLibraryDirectory(
        message: L("folders.settings.sync.subfoldersNamedAfterCloud"),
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
    // The move works with the saved folder; unsaved changes would be lost.
    if hasUnsavedChanges {
      showError(L("folders.settings.sync.saveFolderChangesFirstSync"))
      return
    }
    // A former cloud folder disconnected on this Mac returns to the same cloud folder.
    if CloudFolders.shared.isStopped(topic) || topic.detachedCopy == true {
      Task { @MainActor in
        guard await FolderDialogs.resumeSync(topic) else { return }
        self.list = Topics.all
        // Until the move finishes, the local folder shows its state.
        if !self.list.contains(where: { $0.id == topic.id }),
          let target = self.list.first(where: {
            $0.cloudFolderID != nil && $0.cloudFolderID == topic.formerCloudFolderID
          })
        {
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
  @objc func syncNow() {
    Task { @MainActor in
      await CloudLibrary.shared.sync()
      await CloudFolders.shared.refresh(CloudLibrary.shared.connection)
    }
  }
  @objc func showSyncMenu() {
    let menu = NSMenu()
    menu.autoenablesItems = false
    let now = NSMenuItem(title: L("folders.settings.sync.syncNow"), action: #selector(syncNow), keyEquivalent: "")
    now.target = self
    now.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)
    menu.addItem(now)
    menu.addItem(.separator())
    let stop = NSMenuItem(
      title: L("folders.settings.sync.stopSyncingMacEllipsis"), action: #selector(stopSyncSelected), keyEquivalent: "")
    stop.target = self
    stop.image = NSImage(systemSymbolName: "icloud.slash", accessibilityDescription: nil)
    menu.addItem(stop)
    menu.popUp(below: syncMenuButton)
  }
  @objc func stopSyncSelected() {
    guard let topic = list.first(where: { $0.id == editingID }), topic.cloudFolderID != nil else { return }
    if hasUnsavedChanges {
      showError(L("folders.settings.sync.saveFolderChangesFirstStop"))
      return
    }
    Task { @MainActor in
      guard let local = await FolderDialogs.stopSync(topic) else { return }
      self.list = Topics.all
      self.editingID = local.id
      self.reloadFolders()
    }
  }
  /// Deletes the folder: a cloud folder also on the web (30 days in Trash); the directory goes to the macOS Trash.
  @objc func deleteTopic() {
    guard let topic = list.first(where: { $0.id == editingID }) else { return }
    let alert = NSAlert()
    alert.messageText = LF("folders.settings.sync.deleteFolder", topic.displayName)
    alert.informativeText =
      topic.cloudFolderID != nil
      ? L("folders.settings.sync.deleteAlsoInCloud")
      : L("folders.settings.sync.folderRemovedAppLocal")
    // Other files in the directory stay; the user is told beforehand.
    if !topic.folder.isEmpty, CloudFolders.shared.hasUnknownFiles(topic.folder) {
      alert.informativeText +=
        "\n\n"
        + L(
          "common.folderContainsOtherFiles"
        )
    }
    alert.addButton(withTitle: L("common.delete"))
    alert.addButton(withTitle: L("common.cancel"))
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
