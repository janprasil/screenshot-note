import AppKit

extension Composer {
  func refreshSubfolder() {
    guard let topic = liveTopic else {
      subfolderLink.isHidden = true
      return
    }
    // An older server does not send the tree; a cloud-only folder has no local directories.
    let supported = topic.cloudFolderID != nil ? topic.subfolders != nil : topic.savesLocally
    let choices = supported ? subfolderChoices(topic) : []
    if let key = draft.subfolder, !choices.contains(where: { $0.key == key }) { draft.subfolder = nil }
    subfolderLink.isHidden = !supported
    subfolderLink.title =
      draft.subfolder.flatMap { subfolderPath($0, in: topic) } ?? L("folders.subfolders.noSubfolder")
    subfolderLink.isEnabled = draft.previous == nil
    subfolderLink.toolTip =
      draft.previous == nil
      ? L("folders.subfolders.subfolderNewSession") : L("folders.subfolders.savedSessionStaysSubfolder")
    subfolderLink.setAccessibilityLabel(L("folders.subfolders.subfolder") + ": " + subfolderLink.title)
    subfolderLink.needsDisplay = true
    layoutContextRow()
  }
  @objc func chooseSubfolder() {
    guard draft.previous == nil, let topic = liveTopic else { return }
    let menu = NSMenu()
    menu.autoenablesItems = false
    func add(_ title: String, _ key: String?, depth: Int) {
      let item = NSMenuItem(title: title, action: #selector(pickSubfolder(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = key
      item.indentationLevel = depth
      item.state = draft.subfolder == key ? .on : .off
      if key != nil { item.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil) }
      menu.addItem(item)
    }
    add(L("folders.subfolders.noSubfolder"), nil, depth: 0)
    for choice in subfolderChoices(topic) { add(choice.name, choice.key, depth: choice.depth + 1) }
    menu.addItem(.separator())
    let create = NSMenuItem(
      title: L("folders.subfolders.newSubfolderEllipsis"), action: #selector(newSubfolder), keyEquivalent: "")
    create.target = self
    create.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)
    // The owner or an admin manages the structure of a team folder.
    create.isEnabled = topic.canManageCloudFolder
    if !create.isEnabled { create.toolTip = L("common.onlyTeamOwnersAdmins") }
    menu.addItem(create)
    menu.popUp(below: subfolderLink)
  }
  @objc func pickSubfolder(_ sender: NSMenuItem) {
    draft.subfolder = sender.representedObject as? String
    if let topic = draft.topic { LastSubfolder.set(topic, draft.subfolder) }
    refreshSubfolder()
  }
  /// New subfolder dialog: name and location (root or a first-level subfolder).
  func subfolderAlert(_ topic: Topic) -> (NSAlert, NSTextField, NSPopUpButton, [SubfolderChoice]) {
    let parents = subfolderChoices(topic).filter { $0.depth == 0 }
    let alert = NSAlert()
    alert.messageText = L("folders.subfolders.newSubfolder")
    alert.informativeText =
      topic.cloudFolderID != nil
      ? L("folders.subfolders.subfolderCreatedCloudMac")
      : L("folders.subfolders.subfolderCreatedFoldersLocal")
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 94))
    let field = NSTextField(frame: NSRect(x: 0, y: 68, width: 300, height: 24))
    field.placeholderString = L("folders.subfolders.subfolderName")
    view.addSubview(field)
    // Name error right under the field; Create works only with a valid name.
    let error = NSTextField(wrappingLabelWithString: "")
    error.frame = NSRect(x: 0, y: 32, width: 300, height: 32)
    error.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
    error.textColor = .systemRed
    view.addSubview(error)
    let parent = NSPopUpButton(frame: NSRect(x: -2, y: 0, width: 304, height: 26))
    parent.addItem(withTitle: L("folders.subfolders.folderRoot"))
    for choice in parents { parent.addItem(withTitle: LF("folders.subfolders.inSubfolder", choice.name)) }
    // Nesting only into the first level; the selected subfolder is preselected.
    let current = draft.subfolder.flatMap { key in subfolderChoices(topic).first { $0.key == key } }.flatMap {
      $0.parent ?? $0.key
    }
    if let current, let i = parents.firstIndex(where: { $0.key == current }) { parent.selectItem(at: i + 1) }
    view.addSubview(parent)
    alert.accessoryView = view
    alert.addButton(withTitle: L("folders.subfolders.create"))
    alert.addButton(withTitle: L("common.cancel"))
    alert.window.initialFirstResponder = field
    let check = SubfolderNameCheck(field: field, parent: parent, error: error, create: alert.buttons[0]) {
      [weak self] name, index in
      self?.subfolderNameProblem(name, topic: topic, parentKey: index > 0 ? parents[index - 1].key : nil)
    }
    subfolderCheck = check
    check.update()
    return (alert, field, parent, parents)
  }
  /// Why the name cannot be used; an empty name only disables the button.
  func subfolderNameProblem(_ raw: String, topic: Topic, parentKey: String?) -> String? {
    let name = cleanSubfolderName(raw)
    if name.isEmpty { return "" }
    guard validNewSubfolderName(name) else {
      return name.lowercased() == "assets"
        ? L("folders.subfolders.assetsReservedImagesFolder")
        : L("folders.subfolders.up50LettersNumbers")
    }
    if subfolderChoices(topic).contains(where: {
      $0.parent == parentKey && subfolderNameKey($0.name) == subfolderNameKey(name)
    }) {
      return L("common.subfolderNameAlreadyExists")
    }
    return nil
  }
  @objc func newSubfolder() {
    guard let topic = liveTopic else { return }
    childEditorOpen = true
    defer { childEditorClosed() }
    snapshotFields()
    let (alert, field, parent, parents) = subfolderAlert(topic)
    defer { subfolderCheck = nil }
    guard alert.runModal() == .alertFirstButtonReturn else {
      window.makeKeyAndOrderFront(nil)
      return
    }
    window.makeKeyAndOrderFront(nil)
    let name = cleanSubfolderName(field.stringValue)
    let parentKey = parent.indexOfSelectedItem > 0 ? parents[parent.indexOfSelectedItem - 1].key : nil
    // The subfolder list may have changed during the dialog (sync), so check again.
    if let problem = subfolderNameProblem(name, topic: topic, parentKey: parentKey) {
      showError(
        problem.isEmpty
          ? L(
            "folders.subfolders.nameRules"
          ) : problem)
      return
    }
    if topic.cloudFolderID != nil {
      subfolderLink.isEnabled = false
      Task { @MainActor in
        do {
          let created = try await CloudFolders.shared.createSubfolder(
            topic, name: name, parent: parentKey.flatMap { UUID(uuidString: $0) })
          if self.draft.topic?.id == topic.id {
            self.draft.subfolder = created.id.uuidString.lowercased()
            LastSubfolder.set(topic, self.draft.subfolder)
          }
        } catch { showError(error.localizedDescription) }
        self.refreshSubfolder()
      }
      return
    }
    // Local folder: a plain directory; the name clash check (case-insensitive) already ran above.
    let key = (parentKey.map { $0 + "/" } ?? "") + name
    do {
      _ = try localSubfolderDirectory(topic, key)
      draft.subfolder = key
      LastSubfolder.set(topic, key)
      refreshSubfolder()
    } catch { showError(error.localizedDescription) }
  }
}

/// Live name check in the new subfolder dialog.
final class SubfolderNameCheck: NSObject {
  let field: NSTextField, parent: NSPopUpButton, error: NSTextField, create: NSButton, problem: (String, Int) -> String?
  init(
    field: NSTextField, parent: NSPopUpButton, error: NSTextField, create: NSButton,
    problem: @escaping (String, Int) -> String?
  ) {
    self.field = field
    self.parent = parent
    self.error = error
    self.create = create
    self.problem = problem
    super.init()
    NotificationCenter.default.addObserver(
      self, selector: #selector(update), name: NSControl.textDidChangeNotification, object: field)
    parent.target = self
    parent.action = #selector(update)
  }
  deinit { NotificationCenter.default.removeObserver(self) }
  @objc func update() {
    let result = problem(field.stringValue, parent.indexOfSelectedItem)
    error.stringValue = result ?? ""
    create.isEnabled = result == nil
  }
}
