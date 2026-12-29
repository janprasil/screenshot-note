import AppKit

final class StarButton: AppButton {
  var isOn = false { didSet { needsDisplay = true } }
  override func draw(_ dirtyRect: NSRect) {
    if hovered || isHighlighted {
      AppPalette.raised.setFill()
      NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8).fill()
    }
    let symbol = NSImage(systemSymbolName: isOn ? "star.fill" : "star", accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: 16, weight: .medium))
    drawAdaptiveSymbol(
      symbol, in: NSRect(x: bounds.midX - 9, y: bounds.midY - 9, width: 18, height: 18),
      color: isOn ? .systemYellow : AppPalette.secondary)
  }
}
final class TopicSettings: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSWindowDelegate {
  /// How much taller the window is than the original 620 px; the top of the form moves up by the same amount.
  static let lift: CGFloat = 32
  var window: NSWindow!
  var list = Topics.all
  var editingID: String?
  let table = NSTableView()
  private let connection: () -> CloudConnection?
  /// The move of a local folder to the cloud is not finished: it runs, or waits for its next attempt.
  var isMoving: (Topic) -> Bool = {
    FolderDialogs.working.contains($0.id) || FolderTransfers.shared.target(of: $0) != nil
  }
  var signedIn: Bool { connection()?.ownerID != nil }
  var rows: [Topic] { list }
  // Design previews do not change the real default folder.
  var previewDefaultID: String?
  var defaultID: String { previewDefaultID ?? Topics.defaultTopic.id }
  init(connection: @escaping () -> CloudConnection? = { CloudLibrary.shared.connection }) {
    self.connection = connection
  }
  var editingCloud: Bool { list.first { $0.id == editingID }?.cloudFolderID != nil }
  private(set) var deleteButton: AppButton!
  // Visible only for a cloud folder where the user turned off the prompt before deleting.
  let askBeforeDelete = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  private(set) var syncButton: AppButton!
  let syncMenuButton = SplitChevronButton()
  private var saveButton: AppButton!
  private var addButton: AppButton!
  var templateButton: AppButton!
  private var chooseFolderButton: AppButton!
  private(set) var pencil: AppButton!
  let star = StarButton()
  private let nameShell = AdaptiveInputBackground(frame: .zero)
  private let nameClick = NSClickGestureRecognizer()
  var fileLabel: NSTextField!
  private(set) var syncCaption: NSTextField!
  let name = CenteredTextField(), detail = CenteredTextField(), folder = CenteredTextField(), file = CenteredTextField()
  var template = defaultMarkdownTemplate
  var fileTemplate: String?
  var commentTemplate: String?
  var imageTemplate: String?
  var pendingDefault = false
  // A new folder gets a copy of the default templates.
  var defaults = TemplateDefaults.shared
  let saveStatus = NSTextField(labelWithString: "")
  // Browser context policy; saved together with the folder.
  var contextPolicy = ContextPolicy()
  let contextToggle = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  private(set) var contextButton: AppButton!
  private(set) var contextCaption: NSTextField!
  // AI title suggestion only for a cloud folder; the owner or an admin changes it, and it applies on the server right away.
  let aiTitleToggle = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  // Icon explaining why the AI title toggle is off.
  let aiTitleInfo = NSImageView()
  // Default title of an untitled session; for a cloud folder it applies on the server right away, for a local one on save.
  private(set) var defaultTitleButton: AppButton!
  var defaultTitleValue: String? = nil
  let mode = NSPopUpButton()
  // Form state after the folder loaded; a difference means unsaved changes.
  private var loadedForm: [String]?
  // The folder as the form shows it; the list may already hold newer cloud settings.
  private var loadedTopic: Topic?
  // Turning on the AI title waits for the server; meanwhile the toggle keeps the chosen value.
  var pendingAITitle: (id: String, value: Bool)?
  // AI settings and the folder limit are requested at most once per window opening; an error allows another request.
  var aiTitleRequested = Set<String>()
  // Last known AI title limit per folder.
  var aiTitleSettings: [String: CloudFolders.AITitleSetting] = [:]
  func show(present: Bool = true, reload: Bool = true) {
    resetAITitleSettings()
    if let w = window {
      if !isExportingDesign && reload { list = Topics.all }
      reloadFolders()
      if present { presentAppWindow(w) }
      return
    }
    if !isExportingDesign && reload { list = Topics.all }
    window = ScreenshotPanel(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 620 + Self.lift),
      styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
    window.title = L("common.configurations")
    window.isReleasedWhenClosed = false
    window.delegate = self
    let view = installDesignRoot(window, headerHeight: 108)
    let sidebar = DesignSurface(frame: NSRect(x: 0, y: 0, width: 240, height: 620 + Self.lift), fill: AppPalette.raised)
    view.addSubview(sidebar)
    sidebar.addSubview(
      designLabel(L("common.folders"), NSRect(x: 20, y: 562, width: 200, height: 30), size: 19, weight: .semibold))
    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("topic"))
    column.width = 208
    table.addTableColumn(column)
    table.headerView = nil
    table.rowHeight = 58
    table.intercellSpacing = NSSize(width: 0, height: 3)
    table.delegate = self
    table.dataSource = self
    table.style = .plain
    table.backgroundColor = AppPalette.raised
    table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    let scroll = NSScrollView(frame: NSRect(x: 12, y: 68, width: 216, height: 478))
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    table.frame = NSRect(x: 0, y: 0, width: 216, height: 470)
    scroll.documentView = table
    table.frame.size.width = scroll.contentSize.width
    table.autoresizingMask = [.width]
    sidebar.addSubview(scroll)
    // Narrow overlay scroller; a line separates the list from the buttons below.
    scroll.scrollerStyle = .overlay
    scroll.verticalScroller?.controlSize = .small
    sidebar.addSubview(DesignDivider(NSRect(x: 16, y: 64, width: 208, height: 1)))
    // Only New folder at the bottom; default title and templates are in the "⋯" menu.
    addButton = styledButton(
      L("common.newFolder"), symbol: "plus", frame: NSRect(x: 16, y: 16, width: 160, height: 34),
      target: self,
      action: #selector(addTopic))
    sidebar.addSubview(addButton)
    let more = styledButton(
      "", symbol: "ellipsis", role: .quiet, frame: NSRect(x: 184, y: 16, width: 40, height: 34), target: self,
      action: #selector(showDefaultsMenu(_:)))
    more.toolTip = L("folders.settings.defaultTitleTemplates")
    more.setAccessibilityLabel(L("folders.settings.defaultTitleTemplates"))
    sidebar.addSubview(more)
    // The name is a heading; the pencil or a click switches it to editing.
    nameShell.isHidden = true
    view.addSubview(nameShell)
    name.isBordered = false
    name.drawsBackground = false
    name.font = .systemFont(ofSize: 23, weight: .semibold)
    name.textColor = .labelColor
    name.usesSingleLineMode = true
    name.lineBreakMode = .byTruncatingTail
    name.isEditable = false
    name.isSelectable = false
    name.delegate = self
    name.placeholderString = L("folders.settings.folderName")
    nameClick.target = self
    nameClick.action = #selector(beginNameEdit)
    name.addGestureRecognizer(nameClick)
    view.addSubview(name)
    pencil = styledButton(
      "", symbol: "pencil", role: .quiet, frame: .zero, target: self, action: #selector(beginNameEdit))
    pencil.toolTip = L("folders.settings.renameFolder")
    pencil.setAccessibilityLabel(pencil.toolTip)
    view.addSubview(pencil)
    star.target = self
    star.action = #selector(toggleDefault)
    star.role = .quiet
    view.addSubview(star)
    view.addSubview(
      designLabel(
        L("folders.settings.chooseWhereHowSessions"), NSRect(x: 272, y: 530, width: 560, height: 22), size: 12,
        color: AppPalette.secondary))
    view.addSubview(sectionLabel(L("folders.settings.description"), NSRect(x: 272, y: 478, width: 600, height: 18)))
    inputShell(detail, frame: NSRect(x: 272, y: 436, width: 600, height: 36), in: view)
    detail.placeholderString = L("folders.settings.shortDescriptionHelpChoose")
    view.addSubview(sectionLabel(L("folders.settings.folder"), NSRect(x: 272, y: 406, width: 600, height: 18)))
    inputShell(folder, frame: NSRect(x: 272, y: 364, width: 450, height: 36), in: view)
    folder.placeholderString = L("folders.settings.chooseLocalDirectory")
    chooseFolderButton = styledButton(
      L("folders.settings.chooseEllipsis"), symbol: "folder", frame: NSRect(x: 736, y: 365, width: 136, height: 34),
      target: self,
      action: #selector(chooseFolder))
    view.addSubview(chooseFolderButton)
    syncButton = styledButton(
      L("folders.settings.syncCloud"), symbol: "icloud.and.arrow.up",
      frame: NSRect(x: 272, y: 314, width: 250, height: 34), target: self, action: #selector(syncSelected))
    view.addSubview(syncButton)
    // The arrow on a cloud folder offers sync now and disconnecting on this Mac.
    syncMenuButton.frame = NSRect(x: 492, y: 314, width: 30, height: 34)
    syncMenuButton.ink = AppPalette.success
    syncMenuButton.target = self
    syncMenuButton.action = #selector(showSyncMenu)
    syncMenuButton.toolTip = L("folders.settings.syncOptions")
    syncMenuButton.setAccessibilityLabel(L("folders.settings.syncOptions"))
    view.addSubview(syncMenuButton)
    syncCaption = designLabel("", NSRect(x: 536, y: 320, width: 336, height: 22), size: 11, color: AppPalette.secondary)
    view.addSubview(syncCaption)
    view.addSubview(DesignDivider(NSRect(x: 272, y: 296, width: 600, height: 1)))
    view.addSubview(sectionLabel(L("folders.settings.savingSessions"), NSRect(x: 272, y: 266, width: 600, height: 18)))
    mode.addItems(withTitles: [
      L("folders.settings.separateMarkdownFileEach"), L("folders.settings.allSessionsOneMarkdown"),
    ])
    mode.target = self
    mode.action = #selector(updateMode)
    inputShell(mode, frame: NSRect(x: 272, y: 224, width: 600, height: 36), in: view)
    templateButton = styledButton(
      L("folders.settings.markdownTemplateEllipsis"), symbol: "doc.text",
      frame: NSRect(x: 272, y: 98, width: 192, height: 34), target: self,
      action: #selector(editTemplate))
    view.addSubview(templateButton)
    askBeforeDelete.title = L("folders.settings.askBeforeDeletingCloud")
    askBeforeDelete.frame = NSRect(x: 272, y: 104, width: 600, height: 22)
    askBeforeDelete.target = self
    askBeforeDelete.action = #selector(toggleAskBeforeDelete)
    askBeforeDelete.isHidden = true
    view.addSubview(askBeforeDelete)
    fileLabel = sectionLabel(L("folders.settings.sharedFile"), NSRect(x: 272, y: 196, width: 600, height: 18))
    view.addSubview(fileLabel)
    inputShell(file, frame: NSRect(x: 272, y: 154, width: 600, height: 36), in: view)
    contextToggle.title = L("folders.settings.attachBrowserContext")
    contextToggle.frame = NSRect(x: 272, y: 120, width: 380, height: 22)
    contextToggle.target = self
    contextToggle.action = #selector(toggleContext)
    view.addSubview(contextToggle)
    contextCaption = designLabel(
      "", NSRect(x: 292, y: 138, width: 580, height: 16), size: 11, color: AppPalette.secondary)
    view.addSubview(contextCaption)
    contextCaption.lineBreakMode = .byTruncatingTail
    contextButton = styledButton(
      L("common.contextSettingsEllipsis"), symbol: "slider.horizontal.3",
      frame: NSRect(x: 476, y: 98, width: 192, height: 34),
      target: self, action: #selector(editContext))
    view.addSubview(contextButton)
    aiTitleToggle.title = L("folders.settings.suggestSessionTitlesAi")
    aiTitleToggle.frame = NSRect(x: 272, y: 122, width: 380, height: 22)
    aiTitleToggle.target = self
    aiTitleToggle.action = #selector(toggleAITitle)
    aiTitleToggle.isHidden = true
    view.addSubview(aiTitleToggle)
    aiTitleInfo.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: L("folders.settings.help"))
    aiTitleInfo.contentTintColor = AppPalette.secondary
    aiTitleInfo.toolTip = L("folders.settings.aiTitlesWorkOnly")
    aiTitleInfo.isHidden = true
    view.addSubview(aiTitleInfo)
    defaultTitleButton = styledButton(
      "", symbol: "textformat", role: .secondary, frame: NSRect(x: 680, y: 98, width: 192, height: 34), target: self,
      action: #selector(editTopicDefaultTitle))
    view.addSubview(defaultTitleButton)
    // The line at the same height as in the sidebar, the buttons spaced below it.
    view.addSubview(DesignDivider(NSRect(x: 272, y: 64, width: 600, height: 1)))
    deleteButton = styledButton(
      L("folders.settings.deleteFolderEllipsis"), symbol: "trash", role: .quiet,
      frame: NSRect(x: 524, y: 16, width: 166, height: 34),
      target: self, action: #selector(deleteTopic))
    view.addSubview(deleteButton)
    // Message vertically centered on the buttons.
    saveStatus.frame = NSRect(x: 272, y: 25, width: 244, height: 16)
    saveStatus.font = .systemFont(ofSize: 11)
    saveStatus.textColor = AppPalette.secondary
    saveStatus.lineBreakMode = .byTruncatingTail
    view.addSubview(saveStatus)
    saveButton = styledButton(
      L("folders.settings.saveFolder"), symbol: "checkmark", role: .primary,
      frame: NSRect(x: 700, y: 16, width: 172, height: 34),
      target: self, action: #selector(saveTopic))
    view.addSubview(saveButton)
    NotificationCenter.default.addObserver(
      self, selector: #selector(foldersChanged), name: .cloudFoldersChanged, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(syncWorkChanged), name: .folderSyncWorkChanged, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(globalContextChanged), name: .globalContextChanged, object: nil)
    // The top of the form goes up by lift; the context and default title at the bottom then have room above the line.
    for child in view.subviews + sidebar.subviews
    where child !== sidebar && child.frame.minY >= 150 && child.autoresizingMask.isEmpty {
      child.frame.origin.y += Self.lift
    }
    scroll.frame.size.height += Self.lift
    reloadFolders()
    if present { presentAppWindow(window) }
  }
  // Set while `createFolder` runs: only the new folder can be filled in, saving it ends the window.
  private var creating = false
  private var created: Topic?
  /// New folder for the session in progress, on a fresh instance: the open folder settings keep their form.
  /// Returns nil when the window was closed without saving.
  func createFolder() -> Topic? {
    creating = true
    show(present: false)
    addTopic()
    table.isEnabled = false
    for case let button as NSButton in addButton.superview?.subviews ?? [] { button.isEnabled = false }
    // Esc closes it like the other dialogs, unsaved values still ask first.
    ((window.contentView as? DesignRootSurface)?.closeControl as? NSButton)?.keyEquivalent = "\u{1b}"
    presentScreenshotPanel(window)
    NSApp.runModal(for: window)
    window.orderOut(nil)
    NotificationCenter.default.removeObserver(self)
    // The open folder settings would otherwise save their old list over the new folder.
    if created != nil { NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil) }
    return created
  }
  @objc func syncWorkChanged() {
    reloadTable()
    updateMode()
  }
  @objc func foldersChanged() {
    resetAITitleSettings()
    if !isExportingDesign { list = Topics.all }
    guard window?.isVisible == true else { return }
    // A new folder being created stays open even after the list changes.
    if editingID == nil, loadedForm != nil {
      table.reloadData()
      return
    }
    if let topic = list.first(where: { $0.id == editingID }) {
      // Not under a dialog: its answer would put the old values back into the reloaded form.
      if changedInCloud, !hasUnsavedChanges, NSApp.modalWindow == nil { load(topic) }
      reloadTable()
      updateMode()
    } else {
      reloadFolders()
    }
  }
  private func reloadTable() {
    table.reloadData()
    if let row = rows.firstIndex(where: { $0.id == editingID }) {
      table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }
  }
  func reloadFolders() {
    table.reloadData()
    let row = rows.firstIndex { $0.id == editingID } ?? (rows.isEmpty ? nil : 0)
    if let row {
      table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
      load(rows[row])
    } else {
      editingID = nil
      name.stringValue = ""
      detail.stringValue = ""
      folder.stringValue = ""
      detail.isEnabled = false
      saveButton?.isEnabled = false
      folder.isEnabled = false
      chooseFolderButton?.isEnabled = false
      layoutHeading()
      loadedForm = nil
    }
    updateMode()
  }
  func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
  func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { 58 }
  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { DesignTopicRow() }
  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    let topic = rows[row]
    let cell = NSView(frame: NSRect(x: 0, y: 0, width: 208, height: 58))
    let cloud = topic.cloudFolderID != nil
    let team = topic.cloudTeam == true
    let icon = NSImageView(frame: NSRect(x: 10, y: 18, width: 24, height: 22))
    let copy = topic.detachedCopy == true
    let moving = isMoving(topic)
    // While sync is being turned on: a spinner instead of the icon.
    if moving {
      let spinner = NSProgressIndicator(frame: NSRect(x: 13, y: 20, width: 18, height: 18))
      spinner.style = .spinning
      spinner.controlSize = .small
      spinner.startAnimation(nil)
      cell.addSubview(spinner)
      icon.isHidden = true
    }
    icon.image = NSImage(
      systemSymbolName: team ? "person.2" : cloud ? "icloud" : copy ? "person.2.slash" : "icloud.slash",
      accessibilityDescription: team
        ? L("common.teamFolder")
        : cloud
          ? L("folders.settings.cloudFolder")
          : copy ? L("folders.settings.detachedCopyTeamFolder") : L("folders.settings.localFolder"))?
      .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
    icon.contentTintColor = cloud ? .systemBlue : copy ? AppPalette.secondary : .systemRed
    cell.addSubview(icon)
    if topic.id == defaultID {
      let badge = NSImageView(frame: NSRect(x: 26, y: 11, width: 13, height: 13))
      badge.image = NSImage(systemSymbolName: "star.fill", accessibilityDescription: L("common.defaultFolder"))?
        .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
      badge.contentTintColor = .systemYellow
      cell.addSubview(badge)
    }
    cell.addSubview(
      designLabel(topic.displayName, NSRect(x: 46, y: 28, width: 152, height: 21), size: 13, weight: .medium))
    // An older nested folder has a warning instead of a description.
    let nested = Topics.overlapping(topic, among: list) != nil
    let secondary =
      moving
      ? L("folders.settings.turningSyncEllipsis")
      : nested
        ? L("folders.settings.nestedFolderChangeDirectory")
        : (cloud
          ? (topic.folder.isEmpty ? L("folders.settings.noLocalDirectory") : L("folders.settings.cloud"))
          : copy ? L("folders.settings.detachedCopy") : L("folders.onlyMac")) + " · "
          + (topic.combined ? L("folders.settings.sharedFile") : L("folders.settings.separateSessions"))
    cell.addSubview(
      designLabel(
        secondary, NSRect(x: 46, y: 9, width: 152, height: 18), size: 10,
        color: nested ? .systemOrange : AppPalette.secondary))
    cell.toolTip = topic.displayName + (topic.id == defaultID ? "\n" + L("common.defaultFolder") : "")
    return cell
  }
  // Selecting the same folder again after the list redraws must not overwrite the form in progress.
  func tableViewSelectionDidChange(_ notification: Notification) {
    let row = table.selectedRow
    if rows.indices.contains(row) {
      if rows[row].id != editingID { load(rows[row]) }
    }
    // Deselecting a saved folder restores the saved values, so the form does not show discarded changes.
    else if let saved = list.first(where: { $0.id == editingID }), hasUnsavedChanges {
      load(saved)
    }
  }
  /// Deselecting from code (New folder) does not ask about unsaved changes again.
  private var skipLeaveCheck = false
  func selectionShouldChange(in tableView: NSTableView) -> Bool { skipLeaveCheck || confirmLeave() }
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    guard confirmLeave() else { return false }
    if creating { NSApp.stopModal() }
    return true
  }
  /// Form values; for a cloud folder the context and default title save right away, so they are not counted.
  private func formState() -> [String] {
    let cloud = editingCloud
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let policy = cloud ? "" : ((try? encoder.encode(contextPolicy)).map { String(decoding: $0, as: UTF8.self) } ?? "")
    return [
      name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), detail.stringValue,
      folder.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), String(mode.indexOfSelectedItem),
      mode.indexOfSelectedItem == 1 ? file.stringValue : "", template, fileTemplate ?? "", commentTemplate ?? "",
      imageTemplate ?? "", policy, cloud ? "" : (defaultTitleValue ?? ""), pendingDefault ? "1" : "",
    ]
  }
  func markLoaded() {
    loadedForm = formState()
    loadedTopic = list.first { $0.id == editingID }
  }
  /// The cloud settings changed on another Mac or on the web since the form was loaded.
  var changedInCloud: Bool {
    func settings(_ topic: Topic?) -> [String?] {
      [
        topic?.name, topic?.detail, topic?.combined.description, topic?.combinedFile, topic?.markdownTemplate,
        topic?.combinedTemplate, topic?.commentTemplate, topic?.imageTemplate,
      ]
    }
    return editingCloud && settings(loadedTopic) != settings(list.first { $0.id == editingID })
  }
  var hasUnsavedChanges: Bool {
    guard !isExportingDesign, let loadedForm else { return false }
    return formState() != loadedForm
  }
  /// Unsaved changes: stay, or leave without saving.
  func confirmLeave() -> Bool {
    guard hasUnsavedChanges else { return true }
    // The baseline is reset only by loading another folder; a form that stayed open is still watched.
    return ask(
      editingID == nil ? L("folders.settings.newFolderIsntSaved") : L("folders.settings.folderUnsavedChanges"),
      L("folders.settings.leaveChangesDiscarded"),
      buttons: [L("folders.settings.stay"), L("folders.settings.leaveWithoutSaving")]) == 1
  }
  func load(_ topic: Topic) {
    saveStatus.stringValue = ""
    saveStatus.textColor = AppPalette.secondary
    editingID = topic.id
    pendingDefault = false
    template = topic.markdownTemplate ?? defaultMarkdownTemplate
    fileTemplate = topic.combinedTemplate
    commentTemplate = topic.commentTemplate
    imageTemplate = topic.imageTemplate
    contextPolicy =
      topic.cloudFolderID.map { CloudContextPolicies.policy($0) } ?? topic.contextPolicy ?? ContextPolicy()
    defaultTitleValue = topic.defaultTitle
    endNameEdit()
    name.stringValue = topic.name
    detail.stringValue = topic.detail
    folder.stringValue = topic.folder
    file.stringValue = topic.combinedFile
    mode.selectItem(at: topic.combined ? 1 : 0)
    detail.isEnabled = true
    folder.isEnabled = true
    chooseFolderButton?.isEnabled = true
    saveButton?.isEnabled = true
    showCombinedChoice(topic.combined)
    layoutHeading()
    updateMode()
    markLoaded()
    if let other = Topics.overlapping(topic, among: list) {
      showStatus(Topics.nestedError(other).message, warning: true)
    }
  }
  /// Only the owner or an admin may configure a team folder; a member changes only the local directory.
  var editingManaged: Bool { list.first { $0.id == editingID }?.canManageCloudFolder ?? true }
  func layoutHeading() {
    let editing = name.isEditable
    let text = name.stringValue.isEmpty ? (name.placeholderString ?? "") : name.stringValue
    let width = editing ? 440 : min(440, ceil((text as NSString).size(withAttributes: [.font: name.font!]).width) + 6)
    name.frame = NSRect(x: editing ? 282 : 272, y: 558 + Self.lift, width: width, height: 34)
    nameShell.frame = NSRect(x: 272, y: 556 + Self.lift, width: width + 20, height: 38)
    nameShell.isHidden = !editing
    nameClick.isEnabled = !editing
    pencil?.frame = NSRect(x: name.frame.maxX + (editing ? 16 : 6), y: 561 + Self.lift, width: 28, height: 28)
    pencil?.isHidden = editing || !editingManaged
    star.frame = NSRect(
      x: (editing ? nameShell.frame.maxX : pencil.frame.maxX) + 4, y: 561 + Self.lift, width: 30, height: 28)
    let isDefault = pendingDefault || (editingID != nil && editingID == defaultID)
    star.isOn = isDefault
    star.toolTip = isDefault ? L("folders.settings.defaultFolderNewSessions") : L("folders.settings.makeDefaultFolder")
    star.setAccessibilityLabel(star.toolTip)
  }
  @objc func beginNameEdit() {
    guard !name.isEditable, editingManaged else { return }
    name.isEditable = true
    name.isSelectable = true
    layoutHeading()
    window.makeFirstResponder(name)
    name.currentEditor()?.selectAll(nil)
  }
  func endNameEdit() {
    guard name.isEditable else { return }
    name.isEditable = false
    name.isSelectable = false
    if window?.firstResponder === name.currentEditor() { window.makeFirstResponder(nil) }
    layoutHeading()
  }
  func controlTextDidEndEditing(_ notification: Notification) {
    if !isExportingDesign, (notification.object as? NSTextField) === name {
      name.stringValue = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
      endNameEdit()
    }
  }
  func controlTextDidChange(_ notification: Notification) {
    if (notification.object as? NSTextField) === name { layoutHeading() }
  }
  @objc func toggleDefault() {
    guard editingID != nil, list.contains(where: { $0.id == editingID }) else {
      pendingDefault.toggle()
      layoutHeading()
      return
    }
    // The default folder can only be switched to another one, not removed.
    guard editingID != defaultID else { return }
    if isExportingDesign {
      previewDefaultID = editingID
    } else {
      UserDefaults.standard.set(editingID, forKey: "defaultTopic")
    }
    reloadTable()
    layoutHeading()
  }
  @objc func updateMode() {
    let cloud = editingCloud
    let combined = mode.indexOfSelectedItem == 1
    let saved = list.contains { $0.id == editingID }
    fileLabel?.isHidden = !combined
    file.superview?.isHidden = !combined
    file.isEnabled = combined
    guard let syncButton else { return }
    if cloud {
      syncButton.title = L("folders.settings.syncedCloud")
      syncButton.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
      syncButton.role = .success
      syncButton.isHidden = false
      syncButton.toolTip = L("folders.settings.folderSyncsCloudClick")
      syncCaption.stringValue = L("folders.settings.sessionsUploadCloudDownload")
      // Without a local directory there is nothing to keep; the missing directory dialog handles disconnecting.
      let mapped = list.first { $0.id == editingID }.map { !$0.folder.isEmpty } ?? false
      syncButton.trailingInset = mapped ? 30 : 0
      syncMenuButton.isHidden = !mapped
    } else {
      syncButton.trailingInset = 0
      syncMenuButton.isHidden = true
      syncButton.title = L("folders.settings.syncCloud")
      syncButton.image = NSImage(systemSymbolName: "icloud.and.arrow.up", accessibilityDescription: nil)
      syncButton.role = .secondary
      syncButton.isHidden = !signedIn || !saved
      syncButton.toolTip = L("folders.settings.uploadsSessionsCloudTurns")
      syncCaption.stringValue =
        signedIn
        ? (saved ? L("folders.settings.sessionsOnlyMacNow") : L("folders.settings.turnSyncAfterSaving"))
        : L("folders.settings.syncConnectMacCloud")
      // Without a plan the button leads to plans instead of the move.
      if signedIn, saved, !CloudFolders.shared.canMoveToCloud {
        syncButton.title = L("folders.settings.activateCloudEllipsis")
        syncButton.image = NSImage(systemSymbolName: "icloud", accessibilityDescription: nil)
        syncButton.toolTip = L("common.cloudRequiresActivePlan")
        syncCaption.stringValue = L("folders.settings.syncingNeedsPlanTrial")
      }
    }
    deleteButton?.isHidden = !saved || !editingManaged
    let current = list.first { $0.id == editingID }
    // A team member does not change the team folder settings, only the local directory.
    let managed = editingManaged
    if editingID != nil { detail.isEnabled = managed }
    mode.isEnabled = managed
    file.isEnabled = combined && managed
    templateButton?.isEnabled = managed
    pencil?.isHidden = name.isEditable || !managed
    if let current, current.detachedCopy == true, current.cloudFolderID == nil {
      syncCaption.stringValue = LF(
        "folders.settings.detachedCopyTeamNo",
        current.formerCloudOwnerName ?? L("common.team"))
      if signedIn, saved {
        syncButton.title = L("folders.settings.syncTeamAgain")
        syncButton.toolTip = L("folders.settings.reconnectsTeamFolderSessions")
      }
    }
    if let current, current.cloudTeam == true {
      syncCaption.stringValue =
        managed
        ? LF("folders.settings.folderTeamSessionsUpload", current.cloudOwnerName ?? L("common.team"))
        : L("folders.settings.teamOwnerAdminManages")
    }
    askBeforeDelete.isHidden = !(cloud && current?.confirmLocalDeletes == false) || combined
    askBeforeDelete.state = .off
    updateContext()
    // While sync is being turned on the button cannot be pressed again.
    let working = editingID.map { FolderDialogs.working.contains($0) } ?? false
    if working {
      syncButton.title = L("folders.settings.turningSyncEllipsis")
      syncButton.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)
      syncButton.role = .secondary
      syncButton.trailingInset = 0
      syncMenuButton.isHidden = true
      syncCaption.stringValue = L("folders.settings.sessionsBeingMatchedCloud")
    } else if let current, isMoving(current) {
      syncCaption.stringValue = L("folders.settings.moveContinues")
    }
    syncButton.isEnabled = !working
    syncCaption.frame.origin.x = syncButton.isHidden ? 272 : 536
    syncCaption.frame.size.width = syncButton.isHidden ? 600 : 336
    syncCaption.usesSingleLineMode = false
    syncCaption.cell?.wraps = true
    syncCaption.maximumNumberOfLines = 2
    syncCaption.lineBreakMode = .byWordWrapping
    syncCaption.frame.size.height = syncCaption.stringValue.count > 52 ? 30 : 22
    syncCaption.frame.origin.y = (syncCaption.stringValue.count > 52 ? 316 : 320) + Self.lift
    syncButton.needsDisplay = true
  }
  @objc func addTopic() {
    guard confirmLeave() else { return }
    saveStatus.stringValue = ""
    editingID = nil
    pendingDefault = false
    (template, fileTemplate) = defaults.newFolderTemplates
    commentTemplate = defaults.comment
    imageTemplate = defaults.image
    contextPolicy = ContextPolicy()
    defaultTitleValue = nil
    skipLeaveCheck = true
    table.deselectAll(nil)
    skipLeaveCheck = false
    detail.isEnabled = true
    folder.isEnabled = true
    chooseFolderButton.isEnabled = true
    saveButton.isEnabled = true
    name.stringValue = ""
    detail.stringValue = ""
    folder.stringValue = ""
    file.stringValue = defaultCombinedFile
    mode.selectItem(at: 0)
    showCombinedChoice(false)
    updateMode()
    markLoaded()
    beginNameEdit()
  }
  /// A single combined Markdown is hidden for now; a folder that already has it sees it and can switch back.
  private func showCombinedChoice(_ visible: Bool) { mode.superview?.isHidden = !visible }
  @objc func chooseFolder() {
    let start = folder.stringValue.isEmpty ? nil : URL(fileURLWithPath: folder.stringValue)
    if let url = chooseLibraryDirectory(prompt: nil, start: start) { folder.stringValue = url.path }
  }
  func showStatus(_ text: String, warning: Bool = false) {
    saveStatus.stringValue = text
    saveStatus.toolTip = text
    saveStatus.textColor = warning ? .systemOrange : AppPalette.secondary
    saveStatus.alphaValue = 0
    animateDesign { saveStatus.animator().alphaValue = 1 }
  }
  @objc func saveTopic() {
    window.makeFirstResponder(nil)
    endNameEdit()
    let title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    let path = folder.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty, path.hasPrefix("/") else {
      showError(L("folders.settings.enterConfigurationNameAbsolute"))
      return
    }
    let rawFile = (file.stringValue as NSString).deletingPathExtension
    let filename = (filenameFromTitle(rawFile) ?? filenameFromTitle(title) ?? "Screenshoty") + ".md"
    if editingCloud {
      guard let original = list.first(where: { $0.id == editingID }) else { return }
      // The context policy of a cloud folder is a local setting of this Mac.
      if let folder = original.cloudFolderID { CloudContextPolicies.set(contextPolicy, for: folder) }
      // A team member saves only the local directory; the folder settings are not sent to the server.
      if !original.canManageCloudFolder {
        do { if original.folder != path { try CloudFolders.shared.setFolder(original, path: path) } } catch {
          showError(error.localizedDescription)
          return
        }
        list = Topics.all
        reloadTable()
        markLoaded()
        showStatus(L("folders.settings.configurationSaved"))
        refreshCloud()
        return
      }
      func conflict(_ message: String) {
        list = Topics.all
        reloadFolders()
        showStatus(message, warning: true)
      }
      // The server cannot tell: the revision sent is the new one, the form has the old values.
      if changedInCloud { return conflict(L("cloud.folders.changedAnotherMacNew")) }
      var changed = original
      changed.name = title
      changed.detail = detail.stringValue
      changed.combined = mode.indexOfSelectedItem == 1
      changed.combinedFile = filename
      changed.markdownTemplate =
        original.markdownTemplate == nil && template == defaultMarkdownTemplate ? nil : template
      changed.combinedTemplate = fileTemplate
      changed.commentTemplate = commentTemplate
      changed.imageTemplate = imageTemplate
      guard
        confirmTemplateChange(
          original, template: changed.markdownTemplate, file: changed.combinedTemplate,
          comment: changed.commentTemplate, image: changed.imageTemplate)
      else { return }
      if changedInCloud { return conflict(L("cloud.folders.changedAnotherMacNew")) }
      do { if original.folder != path { try CloudFolders.shared.setFolder(original, path: path) } } catch {
        showError(error.localizedDescription)
        return
      }
      changed.folder = path
      guard
        changed
          != (list.first { $0.id == editingID }.map {
            var value = $0
            value.folder = path
            return value
          })
      else {
        list = Topics.all
        reloadTable()
        markLoaded()
        showStatus(L("folders.settings.configurationSaved"))
        refreshCloud()
        return
      }
      saveButton.isEnabled = false
      saveStatus.stringValue = L("folders.settings.savingCloudEllipsis")
      Task { @MainActor in
        defer { self.saveButton.isEnabled = true }
        do {
          let saved = try await CloudFolders.shared.update(changed)
          self.list = Topics.all
          self.editingID = saved.id
          self.reloadFolders()
          self.showStatus(L("folders.settings.configurationSaved"))
          self.refreshCloud()
        } catch let failure as CloudFailure where failure.code == .folderConflict {
          conflict(failure.message)
        } catch {
          self.saveStatus.stringValue = ""
          showError(error.localizedDescription)
        }
      }
      return
    }
    var topic = Topic(
      id: editingID ?? UUID().uuidString, name: title, detail: detail.stringValue, folder: path,
      combined: mode.indexOfSelectedItem == 1, combinedFile: filename, markdownTemplate: template,
      combinedTemplate: fileTemplate)
    topic.commentTemplate = commentTemplate
    topic.imageTemplate = imageTemplate
    topic.contextPolicy = contextPolicy == ContextPolicy() ? nil : contextPolicy
    topic.defaultTitle = defaultTitleValue
    let previous = list.first { $0.id == topic.id && $0.cloudFolderID == nil }
    if let previous {
      topic.formerCloudFolderID = previous.formerCloudFolderID
      topic.formerCloudOwnerID = previous.formerCloudOwnerID
      topic.formerCloudOrigin = previous.formerCloudOrigin
      topic.formerCloudOwnerName = previous.formerCloudOwnerName
      topic.detachedCopy = previous.detachedCopy
    }
    if let previous,
      !confirmTemplateChange(
        previous, template: topic.markdownTemplate, file: topic.combinedTemplate, comment: topic.commentTemplate,
        image: topic.imageTemplate)
    {
      return
    }
    var updated = list.filter { $0.cloudFolderID == nil }
    if let i = updated.firstIndex(where: { $0.id == topic.id }) { updated[i] = topic } else { updated.append(topic) }
    // A new or changed directory must not sit inside another folder; other folders save even with an older nesting.
    if previous?.folder != path {
      // A typed path gets the same check as the picker.
      guard Topics.isLibraryCandidate(topic.destination) else {
        showError(LF("folders.library.notEmpty", topic.destination.lastPathComponent))
        return
      }
      do {
        try Topics.validateDestination(topic, folder: topic.destination, among: updated + CloudFolders.shared.allTopics)
      } catch {
        showError(error.localizedDescription)
        return
      }
    }
    let defaultValue =
      pendingDefault ? topic.id : (UserDefaults.standard.string(forKey: "defaultTopic") ?? Topics.defaultTopic.id)
    do {
      try Topics.save(updated, defaultID: defaultValue)
      if creating {
        created = topic
        NSApp.stopModal()
        return
      }
      list = Topics.all
      editingID = topic.id
      reloadTable()
      load(topic)
      showStatus(L("folders.settings.configurationSaved"))
      // A changed template applies to all sessions of the folder.
      if let previous,
        previous.markdownTemplate != topic.markdownTemplate || previous.combinedTemplate != topic.combinedTemplate
          || previous.imageTemplate != topic.imageTemplate
          || (topic.combined && (previous.name != topic.name || previous.detail != topic.detail))
      {
        let result = rerenderFolder(topic, previous: previous)
        if result.edited > 0 {
          showStatus(
            LF("folders.settings.sessionsEditedHandNew", result.edited), warning: true)
        }
      }
    } catch { showError(error.localizedDescription) }
  }
  func refreshCloud() {
    Task { @MainActor in await CloudFolders.shared.refresh(CloudLibrary.shared.connection) }
  }
}
