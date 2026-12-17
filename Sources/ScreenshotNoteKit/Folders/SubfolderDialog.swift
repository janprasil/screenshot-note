import AppKit

extension Composer {
  func refreshSubfolder() {
    guard let topic = liveTopic else {
      subfolderLink.isHidden = true
      return
    }
    // Starší server strom neposílá; složka jen v cloudu nemá místní adresáře.
    let supported = topic.cloudFolderID != nil ? topic.subfolders != nil : topic.savesLocally
    let choices = supported ? subfolderChoices(topic) : []
    if let key = draft.subfolder, !choices.contains(where: { $0.key == key }) { draft.subfolder = nil }
    subfolderLink.isHidden = !supported
    subfolderLink.title = draft.subfolder.flatMap { subfolderPath($0, in: topic) } ?? L("Bez podsložky")
    subfolderLink.isEnabled = draft.previous == nil
    subfolderLink.toolTip =
      draft.previous == nil ? L("Podsložka nové relace") : L("Uložená relace zůstává ve své podsložce.")
    subfolderLink.setAccessibilityLabel(L("Podsložka") + ": " + subfolderLink.title)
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
    add(L("Bez podsložky"), nil, depth: 0)
    for choice in subfolderChoices(topic) { add(choice.name, choice.key, depth: choice.depth + 1) }
    menu.addItem(.separator())
    let create = NSMenuItem(title: L("Nová podsložka…"), action: #selector(newSubfolder), keyEquivalent: "")
    create.target = self
    create.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)
    // Strukturu týmové složky spravuje vlastník nebo správce.
    create.isEnabled = topic.canManageCloudFolder
    if !create.isEnabled { create.toolTip = L("Podsložky týmové složky spravuje jen vlastník nebo správce týmu.") }
    menu.addItem(create)
    menu.popUp(
      positioning: nil,
      at: NSPoint(x: 0, y: subfolderLink.isFlipped ? subfolderLink.bounds.maxY + 4 : subfolderLink.bounds.minY - 4),
      in: subfolderLink)
  }
  @objc func pickSubfolder(_ sender: NSMenuItem) {
    draft.subfolder = sender.representedObject as? String
    if let topic = draft.topic { LastSubfolder.set(topic, draft.subfolder) }
    refreshSubfolder()
  }
  /// Dialog nové podsložky: název a umístění (kořen nebo podsložka první úrovně).
  func subfolderAlert(_ topic: Topic) -> (NSAlert, NSTextField, NSPopUpButton, [SubfolderChoice]) {
    let parents = subfolderChoices(topic).filter { $0.depth == 0 }
    let alert = NSAlert()
    alert.messageText = L("Nová podsložka")
    alert.informativeText =
      topic.cloudFolderID != nil
      ? L("Podsložka se vytvoří v cloudu a hned potom na tomto Macu.")
      : L("Podsložka se vytvoří v místním adresáři složky.")
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 94))
    let field = NSTextField(frame: NSRect(x: 0, y: 68, width: 300, height: 24))
    field.placeholderString = L("Název podsložky")
    view.addSubview(field)
    // Chyba názvu přímo pod polem, Vytvořit jde jen s platným názvem.
    let error = NSTextField(wrappingLabelWithString: "")
    error.frame = NSRect(x: 0, y: 32, width: 300, height: 32)
    error.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
    error.textColor = .systemRed
    view.addSubview(error)
    let parent = NSPopUpButton(frame: NSRect(x: -2, y: 0, width: 304, height: 26))
    parent.addItem(withTitle: L("V kořeni složky"))
    for choice in parents { parent.addItem(withTitle: LF("V podsložce %@", choice.name)) }
    // Vnořit jde jen do první úrovně; vybraná podsložka je předvolená.
    let current = draft.subfolder.flatMap { key in subfolderChoices(topic).first { $0.key == key } }.flatMap {
      $0.parent ?? $0.key
    }
    if let current, let i = parents.firstIndex(where: { $0.key == current }) { parent.selectItem(at: i + 1) }
    view.addSubview(parent)
    alert.accessoryView = view
    alert.addButton(withTitle: L("Vytvořit"))
    alert.addButton(withTitle: L("Zrušit"))
    alert.window.initialFirstResponder = field
    let check = SubfolderNameCheck(field: field, parent: parent, error: error, create: alert.buttons[0]) {
      [weak self] name, index in
      self?.subfolderNameProblem(name, topic: topic, parentKey: index > 0 ? parents[index - 1].key : nil)
    }
    subfolderCheck = check
    check.update()
    return (alert, field, parent, parents)
  }
  /// Důvod, proč název nejde použít; prázdný název jen vypne tlačítko.
  func subfolderNameProblem(_ raw: String, topic: Topic, parentKey: String?) -> String? {
    let name = cleanSubfolderName(raw)
    if name.isEmpty { return "" }
    guard validNewSubfolderName(name) else {
      return name.lowercased() == "assets"
        ? L("„assets“ je vyhrazený pro složku obrázků.")
        : L("Nejvýš 50 písmen, číslic, mezer, pomlček nebo podtržítek.")
    }
    if subfolderChoices(topic).contains(where: {
      $0.parent == parentKey && subfolderNameKey($0.name) == subfolderNameKey(name)
    }) {
      return L("Podsložka s tímto názvem už existuje.")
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
    // Seznam podsložek se mohl během dialogu změnit (synchronizace), proto kontrola znovu.
    if let problem = subfolderNameProblem(name, topic: topic, parentKey: parentKey) {
      showError(
        problem.isEmpty
          ? L(
            "Název podsložky: nejvýš 50 písmen, číslic, mezer, pomlček nebo podtržítek. „assets“ je vyhrazený pro složku obrázků."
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
    // Místní složka: obyčejný adresář, název nesmí kolidovat (bez ohledu na velikost písmen).
    guard
      !subfolderChoices(topic).contains(where: {
        $0.parent == parentKey && subfolderNameKey($0.name) == subfolderNameKey(name)
      })
    else {
      showError(L("Podsložka s tímto názvem už existuje."))
      return
    }
    let key = (parentKey.map { $0 + "/" } ?? "") + name
    do {
      _ = try localSubfolderDirectory(topic, key)
      draft.subfolder = key
      LastSubfolder.set(topic, key)
      refreshSubfolder()
    } catch { showError(error.localizedDescription) }
  }
}

/// Živá kontrola názvu v dialogu nové podsložky.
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
