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
      (L("Vyfotit oblast"), "viewfinder", #selector(area)),
      (L("Vyfotit celou obrazovku"), "display", #selector(full)),
      (L("Otevřít relaci"), "square.and.pencil", #selector(resume)),
      (L("Otevřít složku screenshotů"), "folder", #selector(openFolder(_:))),
      (L("Cloudová knihovna…"), "icloud", #selector(openCloudSettings)),
      (L("Nastavení…"), "gearshape", #selector(preferences)),
      (L("O aplikaci Screenshot Note…"), "info.circle", #selector(aboutApp)),
      (L("Ukončit"), "power", #selector(quit)),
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
          title: L("Zkontrolovat aktualizace…"), action: #selector(Updates.checkForUpdates(_:)), keyEquivalent: "")
        update.target = Updates.shared
        update.image = menuIcon("arrow.triangle.2.circlepath")
        updateEntry = update
        menu.addItem(update)
      }
      if symbol == "icloud" {
        // Odložené položky fronty jsou vidět i bez otevřeného okna cloudu.
        let parked = NSMenuItem(
          title: L("Odložené cloudové položky…"), action: #selector(openParked), keyEquivalent: "")
        parked.target = self
        parked.image = menuIcon("exclamationmark.icloud")
        parkedEntry = parked
        menu.addItem(parked)
        // Pozastavená synchronizace s důvodem; klik ukáže dialog s řešením.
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
        let missing = NSMenuItem(title: L("Chybí adresář složky…"), action: #selector(openMissing), keyEquivalent: "")
        missing.target = self
        missing.image = menuIcon("folder.badge.questionmark")
        missing.isHidden = true
        missingEntry = missing
        menu.addItem(missing)
        let unsaved = NSMenuItem(title: L("Neuložené relace…"), action: #selector(openUnsaved), keyEquivalent: "")
        unsaved.target = self
        unsaved.image = menuIcon("tray.and.arrow.down")
        unsaved.isHidden = true
        unsavedEntry = unsaved
        menu.addItem(unsaved)
      }
    }
    // Staging a lokální build mají nahoře v menu řádek s prostředím, ať je poznat od produkce.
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
  /// Menu bar: Zastavit záznam (jen během záznamu) a Nahrát video, které otevře nastavení záznamu.
  func addRecordingItems(to menu: NSMenu) {
    let stop = NSMenuItem(title: L("Zastavit záznam"), action: #selector(stopRecording), keyEquivalent: "")
    stop.target = self
    stop.image = menuIcon("stop.circle")
    stop.isHidden = true
    menu.insertItem(stop, at: 0)
    stopEntry = stop
    let entry = NSMenuItem(title: L("Nahrát video…"), action: #selector(recordFromMenu), keyEquivalent: "")
    entry.target = self
    entry.image = menuIcon("record.circle")
    menu.addItem(entry)
    recordEntry = entry
  }
  @objc func recordFromMenu() { startRecording() }
  @objc func stopRecording() { recording.stop() }
  @objc func openCloudSettings() { cloudSettings.show() }
  @objc func openSyncBlock() { SyncBlockNotice.shared.present(force: true) }
  @objc func openParked() { Task { @MainActor in FolderDialogs.resolveParked() } }
  @objc func openMissing() { Task { @MainActor in await FolderDialogs.resolveMissing(manual: true) } }
  @objc func preferences() { settings.show() }
  @objc func aboutApp() { AboutController.shared.show() }
  func menuNeedsUpdate(_ menu: NSMenu) {
    guard menu === item?.menu else { return }
    updateFolderMenu()
    parkedEntry?.isHidden = CloudLibrary.shared.parkedItems.isEmpty
    let block = SyncBlockNotice.shared.current()
    pausedEntry?.isHidden = block == nil
    if let block { pausedEntry?.title = LF("Synchronizace pozastavena: %@", block.reason) }
    let missing = FolderDialogs.missingFolders()
    missingEntry?.isHidden = missing.isEmpty
    missingEntry?.title =
      missing.count == 1 ? LF("Místní adresář složky %@ chybí.", missing[0].displayName) : L("Chybí adresář složky…")
    let unsaved = unsavedQuickSessions().count
    unsavedEntry?.isHidden = unsaved == 0
    unsavedEntry?.title = LF("Neuložené relace (%d)…", unsaved)
    updateEntry?.title = Updates.shared.updateWaiting ? L("Nainstalovat aktualizaci…") : L("Zkontrolovat aktualizace…")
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
      let submenu = NSMenu(title: L("Konfigurace"))
      submenu.autoenablesItems = false
      for configuration in configurations {
        // Týmová složka má tým v názvu; podtitul říká, kde se ukládá.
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
        userInfo: [NSLocalizedDescriptionKey: L("Složku se nepodařilo otevřít: ") + path])
    }
  }
  @objc func quit() {
    if composer != nil || capturing || recording.state != .idle || deliveringRecording {
      showError(L("Nejprve ulož nebo zavři rozpracované okno."))
      return
    }
    NSApp.terminate(nil)
  }
}
