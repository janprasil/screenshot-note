import AppKit

extension Composer {
  /// The session's folder on disk: the selected session's file, the subfolder, or the folder root.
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
    // Without a shown window (tests off the main thread) the controls do not change.
    guard window != nil else { return }
    let hidden = openInTarget() == nil
    folderMoreButton.isHidden = hidden
    saveMenuButton.isEnabled = saveButton.isEnabled
  }
  /// The Markdown the save just wrote (a new session has no known path).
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
  /// App item with an icon; `action` decides whether it opens right away or only after saving.
  func appItem(_ title: String, _ app: FolderApp, action: Selector, current: FolderApp?) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
    item.target = self
    item.representedObject = app.bundleID
    item.image = app.icon
    if let current { item.state = app == current ? .on : .off }
    return item
  }
  /// Submenu of apps (editors, Finder last) or AI tools; ✓ at the last choice.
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
  /// ⋯ at the folder: a popover with Open in / Ask in rows; a click opens in the last choice, › offers another (opens and remembers it).
  @objc func showFolderMenu() {
    if folderPopover?.isShown == true {
      folderPopover?.close()
      return
    }
    var rows: [(String, FolderApp, Bool)] = [(LF("session.openIn.open", OpenIn.current.name), OpenIn.current, false)]
    if let tool = OpenIn.currentAI { rows.append((LF("session.openIn.ask", tool.name), tool, true)) }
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
      more.toolTip = row.2 ? L("session.openIn.chooseAnotherAiTool") : L("session.openIn.chooseAnotherApp")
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
  /// › at a row: list of apps or AI tools with ✓ at the last choice.
  @objc func showAppChoices(_ sender: NSButton) {
    let menu = appsMenu(ai: sender.tag == 1, action: #selector(pickOpenInApp(_:)))
    menu.popUp(
      positioning: nil, at: NSPoint(x: sender.bounds.maxX, y: sender.isFlipped ? 0 : sender.bounds.maxY), in: sender)
  }
  /// The arrow at Save: save, save and open, save and ask (last choices).
  @objc func showSaveMenu() {
    let menu = NSMenu()
    menu.autoenablesItems = false
    let local = openInTarget() != nil
    let plain = NSMenuItem(title: L("common.save"), action: #selector(save), keyEquivalent: "")
    plain.target = self
    menu.addItem(plain)
    var options = [(LF("session.openIn.saveOpen", OpenIn.current.name), OpenIn.current)]
    if let tool = OpenIn.currentAI { options.append((LF("session.openIn.saveAsk", tool.name), tool)) }
    for (title, app) in options {
      let item = appItem(title, app, action: #selector(saveAndOpen(_:)), current: nil)
      item.isEnabled = local
      if !local { item.toolTip = L("session.openIn.folderSavesCloudOnly") }
      menu.addItem(item)
    }
    menu.popUp(below: saveMenuButton)
  }
  @objc func pickOpenInApp(_ sender: NSMenuItem) {
    guard let app = app(for: sender) else { return }
    // Opens right away and remembers the choice for next time (also for Save and open).
    folderPopover?.close()
    OpenIn.remember(app)
    open(in: app)
  }
}
