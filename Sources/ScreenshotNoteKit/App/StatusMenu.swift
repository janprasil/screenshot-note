import AppKit
import BridgeWire

/// Template SF Symbol at the status menu's icon size; nil when the symbol does not exist.
func menuIcon(_ symbol: String) -> NSImage? {
  let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(
    NSImage.SymbolConfiguration(pointSize: 16, weight: .regular))
  image?.size = NSSize(width: 18, height: 18)
  image?.isTemplate = true
  return image
}

extension AppDelegate {
  func installStatusMenu() {
    item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "Screenshot Note")
    let menu = NSMenu()
    menu.delegate = self
    for (title, symbol, action) in [
      (L("app.menu.captureArea"), "viewfinder", #selector(area)),
      (L("app.menu.captureFullScreen"), "display", #selector(full)),
      (L("app.menu.openSession"), "square.and.pencil", #selector(resume)),
      (L("app.menu.openScreenshotsFolder"), "folder", #selector(openFolder(_:))),
      (L("app.menu.cloudLibraryEllipsis"), "icloud", #selector(openCloudSettings)),
      (L("app.menu.settingsEllipsis"), "gearshape", #selector(preferences)),
      (L("common.aboutScreenshotNoteEllipsis"), "info.circle", #selector(aboutApp)),
      (L("app.menu.quit"), "power", #selector(quit)),
    ] {
      if symbol == "gearshape" { menu.addItem(.separator()) }
      let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
      entry.target = self
      entry.image = menuIcon(symbol)
      if symbol == "folder" { folderEntry = entry }
      if symbol == "square.and.pencil" { addRecordingItems(to: menu) }
      menu.addItem(entry)
      if symbol == "info.circle", Updates.shared.isRunning {
        let update = NSMenuItem(
          title: L("app.menu.checkUpdatesEllipsis"), action: #selector(Updates.checkForUpdates(_:)), keyEquivalent: "")
        update.target = Updates.shared
        update.image = menuIcon("arrow.triangle.2.circlepath")
        updateEntry = update
        menu.addItem(update)
      }
      if symbol == "icloud" {
        // Parked queue items are visible even without the cloud window open.
        let parked = NSMenuItem(
          title: L("app.menu.setAsideCloudItems"), action: #selector(openParked), keyEquivalent: "")
        parked.target = self
        parked.image = menuIcon("exclamationmark.icloud")
        parkedEntry = parked
        menu.addItem(parked)
        // Saved notes that are not in the cloud yet.
        let waiting = NSMenuItem(title: "", action: #selector(openCloudSettings), keyEquivalent: "")
        waiting.target = self
        waiting.image = menuIcon("arrow.triangle.2.circlepath.icloud")
        waiting.isHidden = true
        waitingEntry = waiting
        menu.addItem(waiting)
        // Paused sync with the reason; a click shows the dialog with the fix.
        let paused = NSMenuItem(title: "", action: #selector(openSyncBlock), keyEquivalent: "")
        paused.target = self
        let pausedIcon = NSImage(systemSymbolName: "exclamationmark.icloud.fill", accessibilityDescription: nil)?
          .withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 16, weight: .regular).applying(
              .init(hierarchicalColor: .systemOrange)))
        pausedIcon?.size = NSSize(width: 18, height: 18)
        paused.image = pausedIcon
        paused.isHidden = true
        pausedEntry = paused
        menu.addItem(paused)
        let missing = NSMenuItem(
          title: L("app.menu.missingFolderDirectoryEllipsis"), action: #selector(openMissing), keyEquivalent: "")
        missing.target = self
        missing.image = menuIcon("folder.badge.questionmark")
        missing.isHidden = true
        missingEntry = missing
        menu.addItem(missing)
        let unsaved = NSMenuItem(
          title: L("app.menu.unsavedSessionsEllipsis"), action: #selector(openUnsaved), keyEquivalent: "")
        unsaved.target = self
        unsaved.image = menuIcon("tray.and.arrow.down")
        unsaved.isHidden = true
        unsavedEntry = unsaved
        menu.addItem(unsaved)
      }
    }
    // Staging and local builds have an environment line at the top of the menu, so they can be told from production.
    if let label = AppEnvironment.current.label {
      let environment = NSMenuItem(title: label.uppercased(), action: nil, keyEquivalent: "")
      environment.isEnabled = false
      menu.insertItem(.separator(), at: 0)
      menu.insertItem(environment, at: 0)
    }
    updateFolderMenu()
    item.menu = menu
    statusMenu = menu
  }
  @objc func area() { capture(full: false) }
  @objc func full() { capture(full: true) }
  /// Menu bar: Stop recording (only while recording) and Record video, which opens the recording setup.
  func addRecordingItems(to menu: NSMenu) {
    let stop = NSMenuItem(title: L("common.stopRecording"), action: #selector(stopRecording), keyEquivalent: "")
    stop.target = self
    stop.image = menuIcon("stop.circle")
    stop.isHidden = true
    menu.insertItem(stop, at: 0)
    stopEntry = stop
    let entry = NSMenuItem(title: L("common.recordVideoEllipsis"), action: #selector(recordFromMenu), keyEquivalent: "")
    entry.target = self
    entry.image = menuIcon("record.circle")
    menu.addItem(entry)
    recordEntry = entry
  }
  @objc func recordFromMenu() { startRecording() }
  @objc func stopRecording() { recording.stop() }
  @objc func openCloudSettings() { cloudSettings.show() }
  @objc func openSyncBlock() { SyncBlockNotice.shared.present(force: true) }
  @objc func openParked() { Task { @MainActor in await showModal { FolderDialogs.resolveParked() } } }
  @objc func openMissing() { Task { @MainActor in await FolderDialogs.resolveMissing(manual: true) } }
  @objc func preferences() { settings.show() }
  @objc func aboutApp() { AboutController.shared.show() }
  func menuNeedsUpdate(_ menu: NSMenu) {
    guard menu === item?.menu else { return }
    updateFolderMenu()
    parkedEntry?.isHidden = CloudLibrary.shared.parkedItems.isEmpty
    let waiting = CloudLibrary.shared.pendingCount
    waitingEntry?.isHidden = waiting == 0
    waitingEntry?.title = LF("cloud.settings.waitingUpload", waiting)
    let block = SyncBlockNotice.shared.current()
    pausedEntry?.isHidden = block == nil
    if let block { pausedEntry?.title = LF("app.menu.syncPaused", block.reason) }
    let missing = FolderDialogs.missingFolders()
    missingEntry?.isHidden = missing.isEmpty
    missingEntry?.title =
      missing.count == 1
      ? LF("common.localDirectoryFolderMissing", missing[0].displayName) : L("app.menu.missingFolderDirectoryEllipsis")
    let unsaved = unsavedQuickSessions().count
    unsavedEntry?.isHidden = unsaved == 0
    unsavedEntry?.title = LF("app.menu.unsavedSessionsCountEllipsis", unsaved)
    updateEntry?.title =
      Updates.shared.updateWaiting ? L("app.menu.installUpdateEllipsis") : L("app.menu.checkUpdatesEllipsis")
  }
  func updateFolderMenu() {
    guard let entry = folderEntry else { return }
    let configurations = Topics.all.filter(\.savesLocally)
    if configurations.count <= 1 {
      guard let configuration = configurations.first else {
        entry.submenu = nil
        entry.action = nil
        entry.representedObject = nil
        return
      }
      entry.submenu = nil
      entry.action = #selector(openFolder(_:))
      entry.target = self
      entry.representedObject = configuration.folder
    } else {
      let submenu = NSMenu(title: L("common.configurations"))
      submenu.autoenablesItems = false
      for configuration in configurations {
        // A team folder has the team in its name; the subtitle says where it saves.
        let child = NSMenuItem(
          title: configuration.cloudTeam == true ? configuration.name : configuration.displayName,
          action: #selector(openFolder(_:)), keyEquivalent: "")
        child.target = self
        child.representedObject = configuration.folder
        child.toolTip = configuration.storageKind + "\n" + configuration.folder
        if #available(macOS 14.4, *) { child.subtitle = configuration.storageKind }
        child.image = NSImage(
          systemSymbolName: configuration.storageSymbol, accessibilityDescription: configuration.storageKind)
        child.image?.isTemplate = true
        submenu.addItem(child)
      }
      entry.action = nil
      entry.representedObject = nil
      entry.submenu = submenu
    }
  }
  /// The single folder entry and each submenu item carry the folder path.
  @objc func openFolder(_ sender: NSMenuItem) {
    guard let path = sender.representedObject as? String else { return }
    do { try openFolderPath(path) } catch { showError(error.localizedDescription) }
  }
  func openFolderPath(_ path: String) throws {
    let folder = URL(fileURLWithPath: path, isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    if !NSWorkspace.shared.open(folder) {
      throw NSError(
        domain: "ScreenshotNote", code: 47,
        userInfo: [NSLocalizedDescriptionKey: L("common.unableOpenFolder") + path])
    }
  }
  @objc func quit() {
    if composer != nil || capturing || recording.state != .idle || deliveringRecording {
      showError(L("app.menu.saveCloseCurrentSession"))
      return
    }
    NSApp.terminate(nil)
  }
}
