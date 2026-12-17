import AppKit

extension Composer {
  /// Složka relace na disku: soubor vybrané relace, podsložka, nebo kořen složky.
  func openInTarget() -> (folder: URL, file: URL?)? {
    guard let topic = liveTopic, topic.savesLocally else { return nil }
    if let previous = draft.previous {
      let file = URL(fileURLWithPath: previous.path)
      return (file.deletingLastPathComponent(), file)
    }
    if let key = draft.subfolder {
      if topic.cloudFolderID != nil, let id = UUID(uuidString: key),
        let directory = CloudFolders.shared.subfolderDirectory(topic, id)
      {
        return (directory, nil)
      }
      if topic.cloudFolderID == nil, validLocalSubfolderPath(key) {
        return (topic.destination.appendingPathComponent(key, isDirectory: true), nil)
      }
    }
    return (topic.destination, nil)
  }
  func refreshOpenIn() {
    // Bez zobrazeného okna (testy mimo hlavní vlákno) se ovládání nemění.
    guard window != nil else { return }
    let hidden = openInTarget() == nil
    folderMoreButton.isHidden = hidden
    saveMenuButton.isEnabled = saveButton.isEnabled
  }
  /// Markdown, který uložení právě zapsalo (nová relace nemá známou cestu).
  func newestMarkdown(in folder: URL, since: Date) -> URL? {
    let files =
      (try? fm.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
    return files.filter { $0.pathExtension.lowercased() == "md" }.compactMap { url in
      (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { (url, $0) }
    }.filter { $0.1 >= since.addingTimeInterval(-2) }.max { $0.1 < $1.1 }?.0
  }
  func open(in app: FolderApp) {
    guard let target = openInTarget() else { return }
    OpenIn.open(target.folder, file: target.file, in: app) { [weak self] message in
      showError(message)
      self?.window?.makeKeyAndOrderFront(nil)
    }
  }
  /// Položka aplikace s ikonou; `action` rozhodne, jestli otevře hned, nebo jen po uložení.
  func appItem(_ title: String, _ app: FolderApp, action: Selector, current: FolderApp?) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
    item.target = self
    item.representedObject = app.bundleID
    item.image = app.icon
    if let current { item.state = app == current ? .on : .off }
    return item
  }
  /// Seznam aplikací: editory, AI nástroje ve vlastní sekci, Finder poslední.
  /// Podnabídka aplikací (editory, Finder poslední) nebo AI nástrojů; ✓ u poslední volby.
  func appsMenu(ai: Bool, action: Selector) -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    if ai {
      let current = OpenIn.currentAI
      for app in OpenIn.installedAI { menu.addItem(appItem(app.name, app, action: action, current: current)) }
    } else {
      let current = OpenIn.current
      for app in OpenIn.installed where app != OpenIn.finder {
        menu.addItem(appItem(app.name, app, action: action, current: current))
      }
      menu.addItem(.separator())
      menu.addItem(appItem(OpenIn.finder.name, OpenIn.finder, action: action, current: current))
    }
    return menu
  }
  func app(for item: NSMenuItem) -> FolderApp? {
    (item.representedObject as? String).flatMap { id in (OpenIn.known + OpenIn.ai).first { $0.bundleID == id } }
  }
  /// ⋯ u složky: popover s řádky Otevřít v / Zeptat se v; klik otevře v poslední volbě, › nabídne jinou (otevře a zapamatuje).
  @objc func showFolderMenu() {
    if folderPopover?.isShown == true {
      folderPopover?.close()
      return
    }
    var rows: [(String, FolderApp, Bool)] = [(LF("Otevřít v %@", OpenIn.current.name), OpenIn.current, false)]
    if let tool = OpenIn.currentAI { rows.append((LF("Zeptat se v %@", tool.name), tool, true)) }
    let width: CGFloat = 300
    let rowHeight: CGFloat = 34
    let view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: CGFloat(rows.count) * rowHeight + 12))
    for (i, row) in rows.enumerated() {
      let y = view.bounds.height - 6 - CGFloat(i + 1) * rowHeight
      let main = AppIconButton(frame: NSRect(x: 6, y: y, width: width - 48, height: rowHeight))
      main.role = .quiet
      main.title = row.0
      main.image = row.1.icon
      main.target = self
      main.action = #selector(openFromPopover(_:))
      main.tag = row.2 ? 1 : 0
      main.setAccessibilityLabel(row.0)
      view.addSubview(main)
      let more = styledButton(
        "", symbol: "chevron.right", role: .quiet, frame: NSRect(x: width - 40, y: y, width: 34, height: rowHeight),
        target: self, action: #selector(showAppChoices(_:)))
      more.tag = row.2 ? 1 : 0
      more.toolTip = row.2 ? L("Vybrat jiný AI nástroj") : L("Vybrat jinou aplikaci")
      more.setAccessibilityLabel(more.toolTip)
      view.addSubview(more)
    }
    let controller = NSViewController()
    controller.view = view
    let popover = NSPopover()
    popover.behavior = .transient
    popover.contentViewController = controller
    popover.contentSize = view.frame.size
    folderPopover = popover
    popover.show(relativeTo: folderMoreButton.bounds, of: folderMoreButton, preferredEdge: .maxY)
  }
  @objc func openFromPopover(_ sender: NSButton) {
    folderPopover?.close()
    if let app = sender.tag == 1 ? OpenIn.currentAI : OpenIn.current { open(in: app) }
  }
  /// › u řádku: seznam aplikací nebo AI s ✓ u poslední volby.
  @objc func showAppChoices(_ sender: NSButton) {
    let menu = appsMenu(ai: sender.tag == 1, action: #selector(pickOpenInApp(_:)))
    menu.popUp(
      positioning: nil, at: NSPoint(x: sender.bounds.maxX, y: sender.isFlipped ? 0 : sender.bounds.maxY), in: sender)
  }
  /// Šipka u Uložit: uložit, uložit a otevřít, uložit a zeptat se (poslední volby).
  @objc func showSaveMenu() {
    let menu = NSMenu()
    menu.autoenablesItems = false
    let local = openInTarget() != nil
    let plain = NSMenuItem(title: L("Uložit"), action: #selector(save), keyEquivalent: "")
    plain.target = self
    menu.addItem(plain)
    var options = [(LF("Uložit a otevřít v %@", OpenIn.current.name), OpenIn.current)]
    if let tool = OpenIn.currentAI { options.append((LF("Uložit a zeptat se v %@", tool.name), tool)) }
    for (title, app) in options {
      let item = appItem(title, app, action: #selector(saveAndOpen(_:)), current: nil)
      item.isEnabled = local
      if !local { item.toolTip = L("Složka se ukládá jen do cloudu, na Macu není co otevřít.") }
      menu.addItem(item)
    }
    menu.popUp(
      positioning: nil,
      at: NSPoint(x: 0, y: saveMenuButton.isFlipped ? saveMenuButton.bounds.maxY + 4 : saveMenuButton.bounds.minY - 4),
      in: saveMenuButton)
  }
  @objc func pickOpenInApp(_ sender: NSMenuItem) {
    guard let app = app(for: sender) else { return }
    // Otevře hned a volbu zapamatuje pro příště (i pro Uložit a otevřít).
    folderPopover?.close()
    OpenIn.remember(app)
    open(in: app)
  }
}
