import AppKit
import Carbon
import ServiceManagement

/// Šipka posunu snímků: klik ani hover neprojdou na snímek pod ní, ani když je vypnutá.
final class ShotArrowButton: AppButton {
  override func hitTest(_ point: NSPoint) -> NSView? { isHidden ? nil : (frame.contains(point) ? self : nil) }
  override func mouseDown(with event: NSEvent) { if isEnabled { super.mouseDown(with: event) } }
}

final class ScreenshotThumbnailButton: NSButton {
  /// Atributy čísla karty jednou: font vytvářený při každém kreslení se při posunu řady (macOS 26) vrátil jako nil a CoreText spadl.
  static let numberAttributes: [NSAttributedString.Key: Any] = [
    .font: nonNilFont(NSFont.monospacedSystemFont(ofSize: 10, weight: .medium), fallback: 10),
    .foregroundColor: AppPalette.secondary,
  ]
  let notePreview = NSTextField(labelWithString: "")
  var imageDisplayRect: NSRect {
    // Nahoře odebrání a odznaky videa či kontextu, dole číslo a poznámka.
    let space = NSRect(x: 7, y: 34, width: bounds.width - 14, height: bounds.height - 68)
    guard let image, image.size.width > 0, image.size.height > 0 else { return space }
    let scale = min(space.width / image.size.width, space.height / image.size.height)
    let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
    return NSRect(
      x: space.midX - size.width / 2, y: space.midY - size.height / 2, width: size.width, height: size.height)
  }
  private var hover = false
  private var hoverTracking: NSTrackingArea?
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let area = hoverTracking { removeTrackingArea(area) }
    let area = NSTrackingArea(
      rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate],
      owner: self, userInfo: nil)
    addTrackingArea(area)
    hoverTracking = area
  }
  // Odebraný náhled si sledování myši smaže, aby AppKit neposílal události uvolněnému objektu.
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    if newWindow == nil, let area = hoverTracking {
      removeTrackingArea(area)
      hoverTracking = nil
    }
  }
  func setHovered(_ value: Bool) {
    hover = value
    needsDisplay = true
  }
  /// Hover jen když kurzor míří na kartu, ne na šipku nebo křížek nad ní.
  private func covered(_ event: NSEvent) -> Bool {
    guard let content = window?.contentView,
      let hit = content.hitTest(content.convert(event.locationInWindow, from: nil))
    else { return true }
    return !hit.isDescendant(of: self)
  }
  override func mouseEntered(with event: NSEvent) { setHovered(!covered(event)) }
  override func mouseMoved(with event: NSEvent) {
    let value = !covered(event)
    if value != hover { setHovered(value) }
  }
  /// Klik otevře editor; podržení a tažení do strany posouvá řadu snímků jako skrytý posuvník.
  override func mouseDown(with event: NSEvent) {
    guard let scroll = enclosingScrollView, let window else {
      super.mouseDown(with: event)
      return
    }
    let clip = scroll.contentView
    let start = event.locationInWindow.x
    let origin = clip.bounds.origin.x
    let limit = max(0, (scroll.documentView?.frame.width ?? 0) - clip.bounds.width)
    var dragging = false
    while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
      if next.type == .leftMouseUp {
        if !dragging { sendAction(action, to: target) }
        break
      }
      let dx = next.locationInWindow.x - start
      if !dragging, abs(dx) > 4, limit > 0 {
        dragging = true
        NSCursor.closedHand.push()
      }
      if dragging {
        clip.scroll(to: NSPoint(x: min(limit, max(0, origin - dx)), y: clip.bounds.origin.y))
        scroll.reflectScrolledClipView(clip)
      }
    }
    if dragging { NSCursor.pop() }
  }
  override func cursorUpdate(with event: NSEvent) { (covered(event) ? NSCursor.arrow : NSCursor.pointingHand).set() }
  override func mouseExited(with event: NSEvent) { setHovered(false) }
  override func draw(_ dirtyRect: NSRect) {
    let card = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
    AppPalette.raised.setFill()
    card.fill()
    if let image { image.draw(in: imageDisplayRect) }
    // Číslo sedí na účaří poznámky vedle něj.
    let font = Self.numberAttributes[.font] as? NSFont
    let baseline =
      notePreview.superview === self
      ? notePreview.frame.minY + notePreview.firstBaselineOffsetFromTop : bounds.height - 11
    (String(format: "%02d", tag + 1) as NSString).draw(
      at: NSPoint(x: 10, y: baseline - (font?.ascender ?? 9)), withAttributes: Self.numberAttributes)
    if hover {
      AppPalette.accent.withAlphaComponent(0.8).setStroke()
      card.lineWidth = 1.5
      card.stroke()
    }
  }

}

final class SessionCommentField: CenteredTextField {
  private var multilineSource: String?
  var onExpand: (() -> Void)?
  var markdownText: String {
    get { multilineSource ?? stringValue }
    set {
      multilineSource = newValue.rangeOfCharacter(from: .newlines) == nil ? nil : newValue
      stringValue = newValue.components(separatedBy: .newlines).joined(separator: " ")
      isEditable = multilineSource == nil
      toolTip = multilineSource == nil ? nil : L("Víceřádkový komentář · kliknutím otevřít Markdown editor")
    }
  }
  override func mouseDown(with event: NSEvent) {
    if multilineSource != nil { onExpand?() } else { super.mouseDown(with: event) }
  }
}

final class Composer: NSObject, NSWindowDelegate, NSTextFieldDelegate {
  var window: NSWindow!
  var draft: Draft
  let root: URL
  var complete: ((Int, Draft) -> Void)?
  let titleField = CenteredTextField()
  let comment = SessionCommentField()
  var buttons: [NSButton] = []
  // Souhrn kontextu podle obrázku; čte se jednou, soubor může mít desítky MiB.
  private var contextSummaries: [String: ContextSummary?] = [:]
  let thumbnails = NSView()
  let thumbnailScroll = NSScrollView()
  let previousShots = ShotArrowButton()
  let nextShots = ShotArrowButton()
  let topicLink = ContextLinkButton()
  let sessionLink = ContextLinkButton()
  let topicPicker = NSPopUpButton()
  let topicDescription = NSTextField(labelWithString: "")
  let laterButton = AppButton()
  let saveButton = AppButton()
  var availableTopics: [Topic] = []
  let copyLinkButton = AppButton()
  var sharing = false
  let addShotButton = AppButton()
  let captureOptions = AppButton()
  let captureGroup = DesignSurface(frame: .zero, fill: AppPalette.raised, radius: 8)
  var onCapture: ((Bool) -> Void)?
  private var screenTimer: Timer?
  private var pointerScreenFrame: NSRect?
  deinit { screenTimer?.invalidate() }
  var expandedContent: NSView?
  var expandedFrame: NSRect?
  var isCompact = false
  /// Během záznamu: místo snímání tlačítko Zastavit (i ve sbaleném okně); zastavení obslouží AppDelegate.
  var onStopRecording: (() -> Void)?
  private(set) var recordingState: RecordingController.State = .idle
  let stopRecordingButton = AppButton()
  let imageCount = NSTextField(labelWithString: "")
  var childEditorOpen = false
  var subfolderCheck: SubfolderNameCheck?
  // Snímek pořízený nad vnořeným editorem okno sbalí; po zavření editoru se zase rozbalí.
  func childEditorClosed() {
    childEditorOpen = false
    if isCompact && recordingState == .idle { expandCompact() }
  }
  let sessionPicker = NSPopUpButton()
  var previousChoices: [PreviousSession] = []
  var selectionText: [String: (String, String)] = [:]
  // Podsložka nové relace vedle výběru složky.
  let subfolderLink = ContextLinkButton()
  private var subfolderTopicID: String?
  // Otevřít složku v aplikaci: ikona otevře v poslední volbě, šipka nabídne další.
  // ⋯ za podsložkou: otevřít složku v aplikaci; šipka u Uložit: uložit a otevřít.
  let folderMoreButton = AppButton()
  let saveMenuButton = SplitChevronButton()
  var folderPopover: NSPopover?
  // Návrhy existujících názvů pod polem názvu.
  let titleSuggestions = SuggestionList()
  private var snapshotting = false, resolvingTitle = false, renamePending = false
  // Aplikace, ve které se relace po uložení otevře; nil = jen uložit.
  private var openAfterSave: FolderApp?
  // Relace za návrhy v seznamu, ve stejném pořadí.
  private var suggestedSessions: [PreviousSession] = []
  // Relace, u kterých uživatel potvrdil přejmenování.
  private var renameAllowed = Set<String>()

  init(draft: Draft, root: URL) {
    self.draft = draft
    self.root = root
    if self.draft.topic == nil { self.draft.topic = Topics.initialTopic }
    // Starší koncept: původ snímků se odvodí hned, přepnutí na novou relaci by ho ztratilo.
    if self.draft.origins == nil { self.draft.origins = self.draft.imageOrigins }
  }
  func show(present: Bool = true) {
    window = ScreenshotPanel(
      contentRect: NSRect(x: 0, y: 0, width: 800, height: 586), styleMask: [.titled, .closable, .nonactivatingPanel],
      backing: .buffered, defer: false)
    window.title = ""
    window.titleVisibility = .hidden
    window.isReleasedWhenClosed = false
    window.delegate = self
    let view = installDesignRoot(window, headerHeight: 108, showClose: false)
    titleField.frame = NSRect(x: 26, y: 500, width: 692, height: 44)
    titleField.isBordered = false
    titleField.drawsBackground = false
    titleField.font = .systemFont(ofSize: 27, weight: .semibold)
    titleField.textColor = .labelColor
    titleField.placeholderString = L("Nadpis poznámky")
    titleField.stringValue = draft.title ?? ""
    titleField.delegate = self
    view.addSubview(titleField)
    titleSuggestions.onPick = { [weak self] index in self?.pickSuggestion(index) }
    let collapse = styledButton(
      "", symbol: "arrow.down.right.and.arrow.up.left", role: .quiet,
      frame: NSRect(x: 736, y: 506, width: 36, height: 34), target: self, action: #selector(toggleCompact))
    collapse.toolTip = L("Sbalit poznámku a prohlédnout si okno pod ní")
    view.addSubview(collapse)
    for (button, symbol, x, width, action) in [
      (topicLink, "folder", CGFloat(28), CGFloat(400), #selector(chooseConfiguration)),
      (subfolderLink, "arrow.turn.down.right", CGFloat(0), CGFloat(200), #selector(chooseSubfolder)),
    ] {
      button.role = .quiet
      button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
      button.imagePosition = .imageLeading
      button.target = self
      button.action = action
      button.frame = NSRect(x: x, y: 430, width: width, height: 36)
      view.addSubview(button)
    }
    folderMoreButton.role = .quiet
    folderMoreButton.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil)
    folderMoreButton.imagePosition = .imageOnly
    folderMoreButton.target = self
    folderMoreButton.action = #selector(showFolderMenu)
    folderMoreButton.toolTip = L("Další akce se složkou")
    folderMoreButton.setAccessibilityLabel(L("Další akce se složkou"))
    view.addSubview(folderMoreButton)
    let add = addShotButton
    add.title = L("Přidat výřez")
    add.image = NSImage(systemSymbolName: "plus.viewfinder", accessibilityDescription: nil)
    add.imagePosition = .imageLeading
    add.target = self
    add.action = #selector(addScreenshot)
    let share = copyLinkButton
    share.role = .quiet
    share.target = self
    share.action = #selector(copyLink)
    share.isHidden = true
    view.addSubview(share)
    setCopyLinkState(copied: false)
    view.addSubview(captureGroup)
    add.role = .quiet
    captureGroup.addSubview(add)
    captureGroup.addSubview(DesignDivider(NSRect(x: 140, y: 7, width: 1, height: 18)))
    captureOptions.role = .quiet
    captureOptions.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
    captureOptions.imagePosition = .imageOnly
    captureOptions.target = self
    captureOptions.action = #selector(showCaptureOptions)
    captureOptions.toolTip = L("Další možnosti snímání")
    captureOptions.setAccessibilityLabel(L("Další možnosti snímání"))
    captureGroup.addSubview(captureOptions)
    configureStopButton(stopRecordingButton)
    view.addSubview(stopRecordingButton)
    updateRecordingControls()
    refreshTopics()
    // Snímky se posouvají šipkami (po stránkách, plynule); posuvník je skrytý. Vrstva zrychlí kreslení při posunu.
    thumbnailScroll.frame = NSRect(x: 28, y: 180, width: 744, height: 244)
    thumbnailScroll.hasHorizontalScroller = false
    thumbnailScroll.drawsBackground = false
    thumbnailScroll.wantsLayer = true
    thumbnailScroll.documentView = thumbnails
    view.addSubview(thumbnailScroll)
    thumbnailScroll.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(updateShotArrows), name: NSView.boundsDidChangeNotification,
      object: thumbnailScroll.contentView)
    for (arrow, symbol, label, x) in [
      (previousShots, "chevron.left", L("Předchozí snímky"), CGFloat(14)),
      (nextShots, "chevron.right", L("Další snímky"), CGFloat(750)),
    ] {
      arrow.frame = NSRect(x: x, y: 276, width: 36, height: 36)
      arrow.role = .secondary
      arrow.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
      arrow.imagePosition = .imageOnly
      arrow.target = self
      arrow.action = #selector(scrollShots(_:))
      arrow.toolTip = label
      arrow.setAccessibilityLabel(label)
      view.addSubview(arrow)
    }
    let input = AdaptiveInputBackground(frame: NSRect(x: 28, y: 98, width: 744, height: 40))
    view.addSubview(input)
    comment.frame = NSRect(x: 12, y: 8, width: 682, height: 24)
    comment.isBordered = false
    comment.drawsBackground = false
    comment.textColor = .textColor
    comment.font = .systemFont(ofSize: 14)
    comment.usesSingleLineMode = true
    comment.lineBreakMode = .byTruncatingTail
    comment.placeholderString = L("Přidat komentář…")
    comment.markdownText = draft.comment
    comment.onExpand = { [weak self] in self?.expandComment() }
    input.addSubview(comment)
    let expand = styledButton(
      "", symbol: "line.3.horizontal", role: .quiet, frame: NSRect(x: 702, y: 4, width: 34, height: 32), target: self,
      action: #selector(expandComment))
    expand.toolTip = L("Otevřít Markdown editor")
    input.addSubview(expand)
    view.addSubview(DesignDivider(NSRect(x: 28, y: 78, width: 744, height: 1)))
    let cancel = styledButton(
      L("Zrušit"), role: .quiet, frame: NSRect(x: 28, y: 22, width: 90, height: 34), target: self,
      action: #selector(cancel))
    cancel.keyEquivalent = "\u{1b}"
    view.addSubview(cancel)
    let save = saveButton
    save.title = L("Uložit")
    save.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
    save.imagePosition = .imageLeading
    save.role = .primary
    save.target = self
    save.action = #selector(self.save)
    save.frame = NSRect(x: 644, y: 22, width: 128, height: 34)
    save.trailingInset = 30
    save.keyEquivalent = "\r"
    view.addSubview(save)
    // Uložit jako rozdělené tlačítko: šipka nabídne uložit a otevřít.
    saveMenuButton.target = self
    saveMenuButton.action = #selector(showSaveMenu)
    saveMenuButton.frame = NSRect(x: 742, y: 22, width: 30, height: 34)
    saveMenuButton.toolTip = L("Další možnosti uložení")
    saveMenuButton.setAccessibilityLabel(L("Další možnosti uložení"))
    view.addSubview(saveMenuButton)
    reloadThumbnails()
    if present { presentScreenshotPanel(window) }
    window.makeFirstResponder(titleField)
    if present && !isExportingDesign {
      pointerScreenFrame = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }?.frame
      let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in self?.followPointerScreen() }
      screenTimer = timer
      RunLoop.main.add(timer, forMode: .default)
    }
  }
  func refreshTopics() {
    availableTopics = Topics.all
    if let fallback = fallbackFromHiddenFolder(draft) { draft = fallback }
    if let saved = draft.topic {
      if let i = availableTopics.firstIndex(where: { $0.id == saved.id }) {
        availableTopics[i] = saved
      } else {
        availableTopics.append(saved)
      }
    }
    topicPicker.removeAllItems()
    topicPicker.addItems(withTitles: availableTopics.map { $0.displayName })
    // Týmová složka má ikonu týmu.
    for (item, topic) in zip(topicPicker.itemArray, availableTopics) where topic.cloudTeam == true {
      item.image = NSImage(systemSymbolName: "person.2", accessibilityDescription: L("Týmová složka"))
      item.image?.isTemplate = true
    }
    if let i = availableTopics.firstIndex(where: { $0.id == draft.topic?.id }) { topicPicker.selectItem(at: i) }
    changeTopic()
  }
  /// Složka z akce Zkratek jen pro prázdnou novou relaci; vyplněná nebo uložená si svou ponechá.
  func useRequestedTopic(_ topic: Topic) {
    guard draft.images.isEmpty, draft.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      (draft.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, draft.previous == nil,
      draft.topic?.id != topic.id
    else { return }
    draft.topic = topic
    refreshTopics()
  }
  @objc func changeTopic() {
    let i = topicPicker.indexOfSelectedItem
    guard availableTopics.indices.contains(i) else { return }
    guard draft.previous == nil || draft.topic?.id == availableTopics[i].id else { return }
    draft.topic = availableTopics[i]
    let topic = availableTopics[i]
    topicDescription.stringValue =
      topic.detail + (topic.detail.isEmpty ? "" : " · ")
      + (topic.combined ? L("Jeden společný MD") : L("MD pro každou relaci"))
    topicLink.title = topic.displayName
    topicLink.toolTip = topic.displayName + "\n" + topic.storageKind + (topic.detail.isEmpty ? "" : "\n" + topic.detail)
    topicLink.image = NSImage(systemSymbolName: topic.storageSymbol, accessibilityDescription: topic.storageKind)
    // Jiná složka: naposledy zvolená podsložka té složky.
    if subfolderTopicID != topic.id {
      if subfolderTopicID != nil || draft.subfolder == nil { draft.subfolder = LastSubfolder.get(topic) }
      subfolderTopicID = topic.id
    }
    refreshSubfolder()
    refreshPreviousSessions()
  }
  /// Aktuální stav složky (strom podsložek ze serveru), ne kopie uložená v konceptu.
  var liveTopic: Topic? {
    draft.topic.map { topic in
      topic.cloudFolderID == nil ? topic : (CloudFolders.shared.topics.first { $0.id == topic.id } ?? topic)
    }
  }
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
  @objc func refreshSavedSessions() { refreshPreviousSessions() }
  func refreshPreviousSessions() {
    do {
      let topic = draft.topic ?? Topics.defaultTopic
      previousChoices = try previousSessions(for: topic)
      sessionPicker.toolTip = L("Přidat k uložené relaci nebo vytvořit novou")
    } catch {
      previousChoices = []
      sessionPicker.toolTip = error.localizedDescription
    }
    sessionPicker.removeAllItems()
    sessionPicker.addItem(withTitle: L("Nová relace"))
    sessionPicker.addItems(withTitles: previousChoices.map { $0.display })
    if let target = draft.previous, let index = previousChoices.firstIndex(where: { $0.target.id == target.id }) {
      sessionPicker.selectItem(at: index + 1)
    } else {
      sessionPicker.selectItem(at: 0)
    }
    updatePreviousAvailability()
  }
  func updatePreviousAvailability() {
    sessionLink.title =
      draft.previous.flatMap { target in previousChoices.first { $0.target.id == target.id }?.title } ?? draft.remote?
      .title ?? L("Nová relace")
    sessionLink.toolTip = sessionLink.title
    // Relace z dočasné složky (odkaz z webu) zůstává svou relací; jiná na Macu k výběru není.
    sessionLink.isEnabled = draft.topic?.savesLocally != false && draft.remote == nil
    topicLink.isEnabled = draft.previous == nil
    topicLink.needsDisplay = true
    subfolderLink.isEnabled = draft.previous == nil
    subfolderLink.needsDisplay = true
    topicLink.toolTip =
      draft.previous == nil
      ? draft.topic.map { $0.displayName + ($0.detail.isEmpty ? "" : "\n" + $0.detail) }
      : L("Konfiguraci uložené relace nelze změnit.")
    copyLinkButton.isHidden = shareableSessionID() == nil
    refreshOpenIn()
    layoutContextRow()
  }
  func layoutContextRow() {
    let available = max(0, (topicLink.superview?.bounds.width ?? window?.contentView?.bounds.width ?? 800) - 56)
    // Sdílení má pevný text a dostane celou šířku; odkazy si rozdělí zbytek před snímáním.
    let copyWidth = copyLinkButton.isHidden ? 0 : copyLinkWidth(maximum: 240)
    let showsSession = sessionLink.superview != nil && !sessionLink.isHidden
    let links = CGFloat(1 + (subfolderLink.isHidden ? 0 : 1) + (showsSession ? 1 : 0))
    let moreWidth: CGFloat = folderMoreButton.isHidden ? 0 : 32
    let cap = max(0, (available - 174 - 8 - 32 - copyWidth - moreWidth - 4) / links)
    topicLink.frame = NSRect(x: 28, y: 430, width: topicLink.fittingWidth(maximum: cap), height: 36)
    // Podsložka hned za složkou; skrytá nezabírá místo.
    subfolderLink.frame = NSRect(
      x: topicLink.frame.maxX + 4, y: 430, width: subfolderLink.isHidden ? 0 : subfolderLink.fittingWidth(maximum: cap),
      height: 36)
    let folderEnd = subfolderLink.isHidden ? topicLink.frame.maxX : subfolderLink.frame.maxX
    // Odkaz „otevřít složku“ hned za složkou, oddělený tečkou.
    folderMoreButton.frame = NSRect(x: folderEnd + 4, y: 432, width: moreWidth, height: 32)
    let rowEnd = folderMoreButton.isHidden ? folderEnd : folderMoreButton.frame.maxX
    sessionLink.frame = NSRect(x: rowEnd + 16, y: 430, width: sessionLink.fittingWidth(maximum: cap), height: 36)
    // Odkaz relace se v okně nezobrazuje; kdyby ano, tlačítko jde až za něj.
    let anchor = sessionLink.superview == nil || sessionLink.isHidden ? rowEnd : sessionLink.frame.maxX
    copyLinkButton.frame = NSRect(x: anchor + 8, y: 432, width: copyWidth, height: 32)
    let trailing = 28 + available
    captureGroup.frame = NSRect(x: trailing - 174, y: 432, width: 174, height: 32)
    addShotButton.frame = NSRect(x: 0, y: 0, width: 140, height: 32)
    captureOptions.frame = NSRect(x: 141, y: 0, width: 33, height: 32)
    stopRecordingButton.frame = captureGroup.frame
  }
  private func configureStopButton(_ button: AppButton) {
    button.role = .primary
    button.image = NSImage(systemSymbolName: "stop.circle", accessibilityDescription: nil)
    button.imagePosition = .imageLeading
    button.target = self
    button.action = #selector(stopRecording)
  }
  @objc func stopRecording() { onStopRecording?() }
  /// Stav záznamu z AppDelegate: snímání se skryje, místo něj Zastavit (při nastavení a odpočtu Zrušit).
  func setRecordingState(_ state: RecordingController.State) {
    recordingState = state
    updateRecordingControls()
  }
  private var stopTitle: String { recordingState == .recording ? L("Zastavit záznam") : L("Zrušit záznam") }
  private func updateRecordingControls() {
    let active = recordingState != .idle
    captureGroup.isHidden = active
    stopRecordingButton.isHidden = !active
    stopRecordingButton.title = stopTitle
    stopRecordingButton.isEnabled = recordingState != .finishing
    stopRecordingButton.needsDisplay = true
    if isCompact, let window { layoutCompact(window, animate: false) }
  }
  func shareableSessionID() -> UUID? {
    CloudLibrary.shared.shareableSessionID(
      draft, index: SessionIndex.shared, serverImages: CloudFolders.shared.serverImages)
  }
  func copyLinkWidth(maximum: CGFloat) -> CGFloat {
    min(
      maximum,
      ceil(
        (copyLinkButton.title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)])
          .width) + 47)
  }
  // Jediné místo, kde se mění vzhled tlačítka Sdílet odkaz.
  func setCopyLinkState(copied: Bool) {
    let title = L("Sdílet odkaz…")
    copyLinkButton.title = title
    copyLinkButton.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
    copyLinkButton.imagePosition = .imageLeading
    copyLinkButton.role = .quiet
    copyLinkButton.toolTip = L("Nastavit a zkopírovat odkaz na relaci")
    copyLinkButton.setAccessibilityLabel(title)
    copyLinkButton.needsDisplay = true
    layoutContextRow()
  }
  // Sdílet odkaz otevře dialog jako na webu: publikum, adresa, kopírování a zrušení.
  @objc func copyLink() {
    guard !sharing, let id = shareableSessionID() else { return }
    sharing = true
    defer { sharing = false }
    childEditorOpen = true
    defer { childEditorClosed() }
    snapshotFields()
    let title = draft.title ?? ""
    let team = draft.topic?.cloudTeam == true
    MainActor.assumeIsolated { ShareDialog().run(id: id, title: title, team: team) }
    window.makeKeyAndOrderFront(nil)
  }
  @objc func chooseConfiguration() {
    guard draft.previous == nil else { return }
    childEditorOpen = true
    defer { childEditorClosed() }
    snapshotFields()
    let choices = Topics.all
    let picker = SessionChoiceDialog()
    if let index = picker.run(
      title: L("Vybrat konfiguraci"),
      choices: choices.map { SessionChoice(title: $0.displayName, detail: $0.choiceDetail) },
      current: choices.firstIndex { $0.id == draft.topic?.id } ?? 0)
    {
      var chosen = choices[index]
      // Cloudová složka bez místního adresáře: nejdřív výběr adresáře, jinak se složka nezmění.
      if Topics.hasNoLocalDirectory(chosen) {
        guard let fixed = MainActor.assumeIsolated({ FolderDialogs.askUnmapped(chosen) }), !fixed.folder.isEmpty else {
          window.makeKeyAndOrderFront(nil)
          return
        }
        chosen = fixed
      }
      if draft.previous != nil && draft.topic?.id != chosen.id { switchToNewSession() }
      draft.topic = chosen
      refreshTopics()
    }
    window.makeKeyAndOrderFront(nil)
  }
  @objc func chooseSession() {
    guard draft.topic?.savesLocally != false else { return }
    childEditorOpen = true
    defer { childEditorClosed() }
    snapshotFields()
    refreshPreviousSessions()
    var rows = [SessionChoice(title: L("Nová relace"), detail: L("Vytvořit novou poznámku z aktuálních snímků."))]
    rows += previousChoices.map { session in
      let assets = URL(fileURLWithPath: session.target.path).deletingLastPathComponent().appendingPathComponent(
        "assets")
      return SessionChoice(
        title: session.title, detail: session.display + (session.comment.isEmpty ? "" : " · " + session.comment),
        images: session.images.map { assets.appendingPathComponent($0) })
    }
    let picker = SessionChoiceDialog()
    if let index = picker.run(title: L("Vybrat relaci"), choices: rows, current: sessionPicker.indexOfSelectedItem) {
      let id = index == 0 ? nil : previousChoices[index - 1].target.id
      if id != draft.previous?.id && !draft.images.isEmpty {
        let alert = NSAlert()
        alert.messageText = L("Přesunout všechny snímky do vybrané relace?")
        alert.informativeText = L("Aktuální snímky se přidají do vybrané relace. Změny se zapíší až po uložení.")
        alert.addButton(withTitle: L("Přesunout snímky"))
        alert.addButton(withTitle: L("Zrušit"))
        guard alert.runModal() == .alertFirstButtonReturn else {
          window.makeKeyAndOrderFront(nil)
          return
        }
      }
      sessionPicker.selectItem(at: index)
      changePreviousSession()
    }
    window.makeKeyAndOrderFront(nil)
  }
  func switchToNewSession() {
    snapshotFields()
    if let target = draft.previous { selectionText[target.cacheKey] = (draft.title ?? "", draft.comment) }
    draft.previous = nil
    draft.removedContexts = nil
    let text = selectionText["new"] ?? (draft.title ?? "", draft.comment)
    draft.title = text.0
    draft.comment = text.1
    titleField.stringValue = text.0
    comment.markdownText = text.1
    sessionPicker.selectItem(at: 0)
    reloadThumbnails()
  }
  @objc func changePreviousSession() { applyPreviousSession(sessionPicker.indexOfSelectedItem) }
  /// Index 0 je nová relace, další odpovídají `previousChoices`.
  func applyPreviousSession(_ selected: Int) {
    if selected == 0 {
      if draft.previous != nil { switchToNewSession() }
      return
    }
    guard previousChoices.indices.contains(selected - 1) else { return }
    let chosen = previousChoices[selected - 1]
    if chosen.target.id == draft.previous?.id && chosen.target.fingerprint == draft.previous?.fingerprint { return }
    snapshotFields()
    selectionText[draft.previous?.cacheKey ?? "new"] = (draft.title ?? "", draft.comment)
    let fresh = draft.images
    var notes = draft.imageNotes ?? [:]
    var reused = Set<String>()
    var contexts = draft.contexts ?? [:]
    var imported: [String: String] = [:]
    var importedNames: [String] = []
    var origins = draft.imageOrigins
    var sessionOrder: [String] = []
    do {
      _ = try checkedPreviousFile(chosen.target)
      let assets = URL(fileURLWithPath: chosen.target.path).deletingLastPathComponent().appendingPathComponent("assets")
      for image in chosen.images {
        // Snímek této relace už v konceptu je (podle původu, ne obsahu): použije se, i s úpravami.
        let source = assets.appendingPathComponent(image)
        if let existing = fresh.first(where: { !reused.contains($0) && origins[$0] == source.path }) {
          reused.insert(existing)
          sessionOrder.append(existing)
          imported[existing] = image
          if notes[existing] == nil { notes[existing] = chosen.imageNotes[image] }
          continue
        }
        let data = try Data(contentsOf: source)
        let name = UUID().uuidString + ".png"
        let target = root.appendingPathComponent(name)
        try data.write(to: target, options: .withoutOverwriting)
        importedNames.append(name)
        sessionOrder.append(name)
        origins[name] = source.path
        try copyAnnotationSidecar(from: source, to: target)
        imported[name] = image
        notes[name] = chosen.imageNotes[image]
        if try importAssetContext(assets: assets, image: image, to: target) { contexts[name] = name + ".context.json" }
        // Video zůstane u položky i po úpravě posteru.
        try importAssetVideo(assets: assets, image: image, to: target)
      }
    } catch {
      for name in importedNames { removeAnnotatedImage(root.appendingPathComponent(name)) }
      showError(error.localizedDescription)
      restorePreviousSelection()
      return
    }
    // Snímky relace v jejím pořadí na začátku (cloud očekává originály první), ostatní za nimi.
    draft.images = sessionOrder + fresh.filter { !reused.contains($0) }
    draft.imageNotes = notes
    draft.contexts = contexts.isEmpty ? nil : contexts
    var target = chosen.target
    target.imported = imported
    draft.previous = target
    draft.origins = origins
    draft.removedContexts = nil
    let addedComment = draft.comment
    let text =
      selectionText[target.cacheKey] ?? (
        chosen.title,
        chosen.comment + (addedComment.isEmpty || addedComment == chosen.comment ? "" : "\n\n" + addedComment)
      )
    draft.title = text.0
    draft.comment = text.1
    titleField.stringValue = text.0
    comment.markdownText = text.1
    reloadThumbnails()
  }
  func restorePreviousSelection() {
    if let previous = draft.previous, let i = previousChoices.firstIndex(where: { $0.target.id == previous.id }) {
      sessionPicker.selectItem(at: i + 1)
    } else {
      sessionPicker.selectItem(at: 0)
    }
  }
  func reloadThumbnails() {
    for view in thumbnails.subviews { view.removeFromSuperview() }
    buttons = []
    thumbnails.frame = NSRect(x: 0, y: 0, width: max(744, CGFloat(draft.images.count) * 238 - 14), height: 226)
    for (i, image) in draft.images.enumerated() {
      let button = ScreenshotThumbnailButton(frame: NSRect(x: CGFloat(i) * 238, y: 0, width: 224, height: 226))
      button.image = thumbnailImage(root.appendingPathComponent(image))
      button.imageScaling = .scaleProportionallyUpOrDown
      button.imagePosition = .imageOnly
      button.tag = i
      button.target = self
      button.action = #selector(edit)
      button.toolTip = L("Kliknutím zvětšit a upravit")
      thumbnails.addSubview(button)
      buttons.append(button)
      let text = draft.imageNotes?[image] ?? ""
      let preview = button.notePreview
      preview.stringValue = text.components(separatedBy: .newlines).joined(separator: " ")
      preview.toolTip = text
      preview.frame = NSRect(x: 34, y: button.bounds.height - 24, width: 180, height: 18)
      preview.font = .systemFont(ofSize: 11)
      preview.textColor = AppPalette.secondary
      preview.usesSingleLineMode = true
      preview.maximumNumberOfLines = 1
      preview.lineBreakMode = .byTruncatingTail
      button.addSubview(preview)
      // Klik na kartu otevře editor anotací a poznámky; hover jen ohraničí kartu.
      button.setAccessibilityLabel(LF("Snímek %ld · anotace a poznámka", i + 1))
      let remove = styledButton(
        "", symbol: "xmark", role: .quiet, frame: NSRect(x: CGFloat(i) * 238 + 196, y: 198, width: 24, height: 24),
        target: self, action: #selector(removeImage(_:)))
      remove.tag = i
      remove.toolTip = L("Odebrat tento obrázek z relace")
      thumbnails.addSubview(remove)
      let video = videoSidecars(root.appendingPathComponent(image))
      let info = fm.fileExists(atPath: video[0].path) ? readVideoInfo(video[1]) : nil
      // S videem dostane odznak kontextu užší místo, přehrání má vždy 84 bodů.
      let context =
        draft.contexts?[image] != nil ? contextBadge(image, index: i, maxWidth: info == nil ? 188 : 96) : nil
      if let context { thumbnails.addSubview(context) }
      if let info {
        let x = CGFloat(i) * 238 + 4 + (context.map { $0.frame.width + 6 } ?? 0)
        let badge = styledButton(
          videoDuration(info.durationMs), symbol: "play.rectangle", frame: NSRect(x: x, y: 198, width: 84, height: 24),
          target: self, action: #selector(playVideo(_:)))
        badge.tag = i
        badge.toolTip = LF("Video %@ – přehrát", videoDuration(info.durationMs))
        badge.setAccessibilityLabel(badge.toolTip)
        thumbnails.addSubview(badge)
      }
    }
    if draft.images.isEmpty {
      thumbnails.addSubview(
        label(
          L("Žádný obrázek. Přidej výřez nebo snímek celé obrazovky."), NSRect(x: 8, y: 102, width: 720, height: 24)))
    }
    laterButton.isEnabled = true
    saveButton.isEnabled = !draft.images.isEmpty
    addShotButton.isEnabled = true
    updatePreviousAvailability()
    updateShotArrows()
  }
  /// Šipky jen když se snímky nevejdou; levá je na začátku vypnutá, pravá na konci.
  @objc func updateShotArrows() {
    let offset = thumbnailScroll.contentView.bounds.origin.x
    let visible = thumbnailScroll.contentView.bounds.width
    let total = thumbnails.frame.width
    let overflow = total > visible + 1
    previousShots.isHidden = !overflow
    nextShots.isHidden = !overflow
    previousShots.isEnabled = offset > 1
    nextShots.isEnabled = offset + visible < total - 1
    previousShots.needsDisplay = true
    nextShots.needsDisplay = true
  }
  /// Posun o tolik celých snímků, kolik se vejde do okna, s krátkou animací.
  @objc func scrollShots(_ sender: NSButton) {
    let clip = thumbnailScroll.contentView
    let step = max(238, floor(clip.bounds.width / 238) * 238)
    let maxX = max(0, thumbnails.frame.width - clip.bounds.width)
    let target = min(
      maxX, max(0, (sender === previousShots ? clip.bounds.origin.x - step : clip.bounds.origin.x + step)))
    NSAnimationContext.runAnimationGroup(
      { context in
        context.duration = 0.25
        context.allowsImplicitAnimation = true
        clip.animator().setBoundsOrigin(NSPoint(x: target, y: 0))
      },
      completionHandler: { [weak self] in
        guard let self else { return }
        MainActor.assumeIsolated {
          self.thumbnailScroll.reflectScrolledClipView(clip)
          self.updateShotArrows()
        }
      })
  }
  func snapshotFields() {
    guard window != nil else { return }
    snapshotting = true
    defer { snapshotting = false }
    titleSuggestions.hide()
    window.makeFirstResponder(nil)
    draft.title = titleField.stringValue
    draft.comment = comment.markdownText
  }
  @objc func addScreenshot() { captureScreenshot(full: false) }
  @objc func addFullscreenScreenshot() { captureScreenshot(full: true) }
  /// Spuštění záznamu videa z panelu (otevře nastavení záznamu).
  var onRecord: (() -> Void)?
  /// Zda jde záznam právě spustit (neběží jiný záznam ani snímání).
  var recordingAvailable: () -> Bool = { true }
  /// Menu pod Přidat výřez: snímek celé obrazovky a záznam videa.
  func captureOptionsMenu() -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    let fullscreen = NSMenuItem(
      title: L("Přidat snímek celé obrazovky"), action: #selector(addFullscreenScreenshot), keyEquivalent: "")
    fullscreen.target = self
    fullscreen.image = NSImage(systemSymbolName: "display", accessibilityDescription: nil)
    menu.addItem(fullscreen)
    let record = NSMenuItem(title: L("Nahrát video…"), action: #selector(recordVideo), keyEquivalent: "")
    record.target = self
    record.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: nil)
    record.isEnabled = onRecord != nil && recordingAvailable()
    menu.addItem(record)
    return menu
  }
  @objc func recordVideo() { onRecord?() }
  @objc func showCaptureOptions() {
    let menu = captureOptionsMenu()
    menu.popUp(
      positioning: nil,
      at: NSPoint(x: 0, y: captureOptions.isFlipped ? captureOptions.bounds.maxY + 4 : captureOptions.bounds.minY - 4),
      in: captureOptions)
  }
  private func captureScreenshot(full: Bool) {
    guard let onCapture else { return }
    onCapture(full)
  }
  private func followPointerScreen() {
    guard let window, window.isVisible, !childEditorOpen, NSApp.modalWindow == nil, NSEvent.pressedMouseButtons == 0,
      let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
    else { return }
    guard screen.frame != pointerScreenFrame else { return }
    pointerScreenFrame = screen.frame
    guard window.screen?.frame != screen.frame else { return }
    let size = expandedFrame?.size ?? window.frame.size
    let visible = screen.visibleFrame
    let origin = NSPoint(
      x: max(visible.minX, visible.midX - size.width / 2),
      y: min(visible.maxY - size.height, max(visible.minY, visible.midY - size.height / 2)))
    let destination =
      isCompact
      ? NSPoint(x: origin.x + size.width - window.frame.width, y: origin.y + size.height - window.frame.height) : origin
    window.setFrameOrigin(destination)
  }
  @objc func toggleCompact() { if isCompact { expandCompact() } else { collapseCompact() } }
  func collapseCompact() {
    guard !isCompact, let window = window else { return }
    snapshotFields()
    expandedFrame = window.frame
    expandedContent = window.contentView
    isCompact = true
    layoutCompact(
      window,
      animate: window.isVisible && !isExportingDesign && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    // Sbalené okno se nesdílí do snímků obrazovky (záznam vlastní aplikaci vynechává i tak).
    window.sharingType = .none
  }
  /// Obsah sbaleného okna: Rozbalit, během záznamu navíc Zastavit; pravý horní roh zůstává na místě.
  private func layoutCompact(_ window: NSWindow, animate: Bool) {
    let recording = recordingState != .idle
    let width: CGFloat = recording ? 230 + 150 : 230
    let compact = DesignSurface(frame: NSRect(x: 0, y: 0, width: width, height: 42))
    let restore = styledButton(
      L("Rozbalit poznámku"), symbol: "arrow.up.left.and.arrow.down.right", role: .quiet,
      frame: NSRect(x: 6, y: 5, width: 218, height: 32), target: self, action: #selector(toggleCompact))
    restore.toolTip = L("Vrátit snímky, nadpis a komentář")
    compact.addSubview(restore)
    if recording {
      let stop = AppButton(title: stopTitle, target: nil, action: nil)
      configureStopButton(stop)
      stop.frame = NSRect(x: 230, y: 5, width: 144, height: 32)
      stop.isEnabled = recordingState != .finishing
      compact.addSubview(stop)
    }
    let old = window.frame
    window.contentView = compact
    let size = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: 42)).size
    window.setFrame(
      NSRect(x: old.maxX - size.width, y: old.maxY - size.height, width: size.width, height: size.height),
      display: true, animate: animate)
  }
  func expandCompact() {
    guard isCompact, let content = expandedContent, let frame = expandedFrame else { return }
    window.sharingType = .readOnly
    let visible = window.isVisible
    let current = window.frame
    let destination = NSRect(
      x: current.maxX - frame.width, y: current.maxY - frame.height, width: frame.width, height: frame.height)
    window.contentView = content
    window.setFrame(
      destination, display: true,
      animate: visible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && !isExportingDesign)
    isCompact = false
    expandedContent = nil
    expandedFrame = nil
    if visible { window.makeKeyAndOrderFront(nil) }
  }
  func reveal() {
    cancelDockReturn()
    departProxy?.orderOut(nil)
    departProxy = nil
    dockedFrame = nil
    expandCompact()
    presentScreenshotPanel(window)
  }
  /// Okno se ukazuje rovnou (Otevřít relaci): rozjetá animace k Docku i z něj skončí bez kopie navíc a snímek okno už nevrací.
  func cancelDockReturn() {
    guard returnProxy != nil else { return }
    returnGeneration += 1
    returnProxy?.orderOut(nil)
    returnProxy = nil
  }
  /// Rámeček okna, které před snímkem odletělo k Docku; nil = okno zůstalo, jak bylo.
  private var dockedFrame: NSRect?
  private var dockAnimated: Bool { !isExportingDesign && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
  /// Před snímkem: okno se zmenší a zprůhlední k Docku, pak zmizí. Ne miniaturize (zdržel by snímek a nechal dlaždici v Docku).
  func departToDock(_ done: @escaping () -> Void) {
    guard let window else {
      done()
      return
    }
    // Další snímek během návratu z Docku: návrat se zruší a okno zůstane schované.
    if returnProxy != nil {
      cancelDockReturn()
      window.orderOut(nil)
      dockedFrame = window.frame
      done()
      return
    }
    guard window.isVisible, dockedFrame == nil else {
      done()
      return
    }
    // Pole se neukládají tady: běžný snímek je uloží v AppDelegate, „Hned uložit“ rozepsaný text nesmí přerušit.
    let frame = window.frame
    dockedFrame = frame
    dockedWasKey = window.isKeyWindow
    let image = dockAnimated ? DockTransition.snapshot(window) : nil
    window.orderOut(nil)
    guard let image else {
      done()
      return
    }
    var proxy: NSWindow?
    proxy = DockTransition.run(
      image: image, from: frame, to: DockTransition.target(for: frame), appearing: false, like: window
    ) { [weak self] in
      if self?.departProxy === proxy { self?.departProxy = nil }
      done()
    }
    departProxy = proxy
  }
  private var departProxy: NSWindow?
  /// Po zrušení nebo „Hned uložit“ dostane okno klávesnici zpět jen, když ji mělo před snímkem.
  private var dockedWasKey = false
  private var returnProxy: NSWindow?
  private var returnGeneration = 0
  /// Okno právě roste z Docku (skutečné okno je ještě schované).
  var isReturningFromDock: Bool { returnProxy != nil }
  /// Po snímku (expand) vyroste z Docku na plnou velikost; po zrušení se vrátí ve stavu před focením.
  func returnFromDock(expand: Bool) {
    guard let window else { return }
    let docked = dockedFrame != nil
    dockedFrame = nil
    // Zrušení během odletu: odlétající kopie zmizí hned, ať nejsou vidět dvě.
    departProxy?.orderOut(nil)
    departProxy = nil
    if expand { expandCompact() }
    guard docked else {
      if expand { window.makeKeyAndOrderFront(nil) }
      return
    }
    let focus = expand || dockedWasKey
    // Okno, které má klávesnici (Nastavení, nastavení záznamu), zůstane nahoře a s klávesnicí.
    let show = {
      if let key = NSApp.keyWindow, key !== window, key.isVisible {
        window.order(.below, relativeTo: key.windowNumber)
      } else if focus {
        window.makeKeyAndOrderFront(nil)
      } else {
        window.orderFront(nil)
      }
    }
    guard dockAnimated, let image = DockTransition.snapshot(window) else {
      show()
      return
    }
    returnGeneration += 1
    let generation = returnGeneration
    returnProxy = DockTransition.run(
      image: image, from: DockTransition.target(for: window.frame), to: window.frame, appearing: true, like: window
    ) { [weak self] in
      guard let self, self.returnGeneration == generation else { return }
      self.returnProxy = nil
      show()
    }
  }

  /// Odebraný snímek z Fotek uvolní otisk své položky, když po ní v konceptu nic nezůstalo (části videa).
  private func releaseRemoteItem(_ name: String) {
    guard let key = draft.remoteFileKeys?.removeValue(forKey: name),
      !(draft.remoteFileKeys?.values.contains(key) ?? false)
    else { return }
    if let index = draft.remoteKeys?.firstIndex(of: key) { draft.remoteKeys?.remove(at: index) }
    RemoteCaptureService.shared.batches.release([key])
  }
  @discardableResult func appendCapturedImage(_ filename: String, context: Bool = false, request: CaptureRequest? = nil)
    -> Bool
  {
    // Nadpis z akce Zkratek jen do prázdného pole: rozhoduje text v poli, ne poslední uložený koncept.
    var next = draft
    if request?.title != nil { next.title = titleField.stringValue }
    guard (try? next.appendShot(filename, root: root, context: context, request: request)) != nil else { return false }
    if request?.title != nil, next.title != titleField.stringValue { titleField.stringValue = next.title ?? "" }
    draft = next
    reloadThumbnails()
    thumbnails.scroll(NSPoint(x: max(0, thumbnails.bounds.width - thumbnailScroll.contentSize.width), y: 0))
    return true
  }
  @objc func removeImage(_ sender: NSButton) {
    guard draft.images.indices.contains(sender.tag) else { return }
    let name = draft.images.remove(at: sender.tag)
    releaseRemoteItem(name)
    draft.previous?.imported.removeValue(forKey: name)
    draft.origins?.removeValue(forKey: name)
    draft.imageNotes?.removeValue(forKey: name)
    draft.contexts?.removeValue(forKey: name)
    contextSummaries[name] = nil
    removeAnnotatedImage(root.appendingPathComponent(name))
    reloadThumbnails()
  }
  /// Odznak kontextu z prohlížeče: jen „Kontext“, počty chyb v tooltipu, kliknutím nabídka s odebráním.
  @objc func playVideo(_ sender: NSButton) {
    guard draft.images.indices.contains(sender.tag) else { return }
    NSWorkspace.shared.open(videoSidecars(root.appendingPathComponent(draft.images[sender.tag]))[0])
  }
  private func contextBadge(_ image: String, index: Int, maxWidth: CGFloat = 188) -> AppButton {
    if contextSummaries[image] == nil {
      contextSummaries[image] =
        (try? boundedData(
          root.appendingPathComponent(image).appendingPathExtension("context.json"), max: maxContextBytes)).flatMap(
          ContextSummary.init)
    }
    let summary = contextSummaries[image] ?? nil
    let title = L("Kontext")
    let width = min(
      maxWidth,
      (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]).width + 39)
    let badge = styledButton(
      title, symbol: "ladybug", frame: NSRect(x: CGFloat(index) * 238 + 4, y: 198, width: width, height: 24),
      target: self, action: #selector(showContextMenu(_:)))
    badge.tag = index
    badge.toolTip = L("Kontext z prohlížeče") + (summary.map { ": " + $0.counts } ?? "")
    badge.setAccessibilityLabel(badge.toolTip)
    return badge
  }
  @objc func showContextMenu(_ sender: NSButton) {
    guard draft.images.indices.contains(sender.tag) else { return }
    let menu = NSMenu()
    menu.autoenablesItems = false
    if let summary = contextSummaries[draft.images[sender.tag]] ?? nil {
      let info = NSMenuItem(
        title: (summary.url.isEmpty ? L("Kontext z prohlížeče") : summary.url), action: nil, keyEquivalent: "")
      info.isEnabled = false
      info.toolTip = summary.counts
      menu.addItem(info)
      menu.addItem(.separator())
    }
    let remove = NSMenuItem(title: L("Odebrat kontext"), action: #selector(removeContext(_:)), keyEquivalent: "")
    remove.target = self
    remove.tag = sender.tag
    remove.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
    menu.addItem(remove)
    menu.popUp(
      positioning: nil, at: NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.maxY + 4 : sender.bounds.minY - 4),
      in: sender)
  }
  @objc func removeContext(_ sender: NSMenuItem) {
    guard draft.images.indices.contains(sender.tag) else { return }
    removeImageContext(draft.images[sender.tag])
  }
  /// Smaže soubory kontextu v pracovní složce; u znovuotevřené relace je finish smaže i z assets/.
  func removeImageContext(_ image: String) {
    dropImageContext(image)
    reloadThumbnails()
  }
  func dropImageContext(_ image: String) {
    // U obrázku z uložené relace si draft pamatuje původní název, aby export smazal i soubory v assets/.
    if let original = draft.previous?.imported[image], draft.removedContexts?.contains(original) != true {
      draft.removedContexts = (draft.removedContexts ?? []) + [original]
    }
    draft.contexts?.removeValue(forKey: image)
    if draft.contexts?.isEmpty == true { draft.contexts = nil }
    contextSummaries[image] = nil
    for url in contextSidecars(root.appendingPathComponent(image)) { try? fm.removeItem(at: url) }
  }
  @objc func expandComment() {
    childEditorOpen = true
    defer { childEditorClosed() }
    window.makeFirstResponder(nil)
    let editor = MarkdownEditor()
    if let value = editor.run(comment.markdownText) { comment.markdownText = value }
    window.makeKeyAndOrderFront(nil)
  }
  @objc func edit(_ sender: NSButton) {
    guard draft.images.indices.contains(sender.tag) else { return }
    let name = draft.images[sender.tag]
    childEditorOpen = true
    defer { childEditorClosed() }
    let editor = AnnotationEditor()
    // Editor ukáže vpravo i poznámku ke snímku; změněná poznámka se uloží spolu s anotacemi.
    if editor.run(url: root.appendingPathComponent(name), caption: draft.imageNotes?[name] ?? "", note: true) {
      if let note = editor.noteResult { setImageNote(note, for: name) } else { reloadThumbnails() }
    }
    window.makeKeyAndOrderFront(nil)
  }

  func setImageNote(_ value: String, for image: String) {
    guard draft.images.contains(image) else { return }
    if draft.imageNotes == nil { draft.imageNotes = [:] }
    if value.isEmpty { draft.imageNotes?.removeValue(forKey: image) } else { draft.imageNotes?[image] = value }
    reloadThumbnails()
  }

  func end(_ result: Int) {
    snapshotFields()
    titleSuggestions.hide()
    window.orderOut(nil)
    complete?(result, draft)
  }
  // Vrací true, když by Zrušit ztratilo neuloženou práci.
  var hasUnsavedWork: (() -> Bool)?
  enum CancelChoice { case keep, later, discard }
  /// Zrušit s neuloženou prací se nejdřív zeptá; nil znamená pokračovat v úpravách.
  /// 0 zavře bez změn a odložený koncept nechá, 3 ho výslovně zahodí.
  func requestedCancel(confirm: () -> CancelChoice) -> Int? {
    snapshotFields()
    guard hasUnsavedWork?() ?? false else { return 0 }
    switch confirm() {
    case .discard: return 3
    case .later: return 1
    case .keep: return nil
    }
  }
  static func confirmDiscard() -> CancelChoice {
    let alert = NSAlert()
    alert.messageText = L("Zahodit rozpracovanou poznámku?")
    alert.informativeText = L("Neuložené snímky a text se ztratí. Můžeš je odložit a později otevřít z menu.")
    alert.addButton(withTitle: L("Odložit na později"))
    let discard = alert.addButton(withTitle: L("Zahodit"))
    discard.hasDestructiveAction = true
    let keep = alert.addButton(withTitle: L("Pokračovat v úpravách"))
    keep.keyEquivalent = "\u{1b}"
    alert.window.level = .modalPanel
    switch alert.runModal() {
    case .alertFirstButtonReturn: return .later
    case .alertSecondButtonReturn: return .discard
    default: return .keep
    }
  }
  @objc func cancel() {
    if titleSuggestions.isVisible && isKeyEvent {
      titleSuggestions.hide()
      return
    }
    if let result = requestedCancel(confirm: Self.confirmDiscard) { end(result) }
  }
  @objc func later() { end(1) }
  @objc func save() {
    openAfterSave = nil
    performSave()
  }
  @objc func saveAndOpen(_ sender: NSMenuItem) {
    openAfterSave = app(for: sender)
    performSave()
  }
  func performSave() {
    // Enter s vybraným návrhem vybere návrh; kliknutí na Uložit ukládá.
    if titleSuggestions.isVisible, isKeyEvent, let index = titleSuggestions.selected {
      pickSuggestion(index)
      return
    }
    titleSuggestions.hide()
    guard !renamePending else { return }
    // Čerstvý seznam relací jen u nové relace nebo změněného názvu; běžné uložení knihovnu neprochází.
    if draft.previous == nil || sessionTitleKey(titleField.stringValue) != sessionTitleKey(loadedSessionTitle ?? "") {
      refreshPreviousSessions()
    }
    guard confirmUniqueTitle() else { return }
    // Nová relace bez názvu dostane čas, ať se relace stejného výchozího názvu nepletou; AI název nechá prázdný.
    if draft.previous == nil, titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      draft.topic?.aiTitle != true
    {
      let base = timestampedSessionTitle(DefaultTitle.resolve(draft.topic))
      var title = base
      var n = 2
      while existingSession(titled: title) != nil {
        title = base + " (\(n))"
        n += 1
      }
      titleField.stringValue = title
    }
    // Po uložení otevřít: cíl se zjistí před uložením, soubor nové relace až po něm.
    let app = openAfterSave
    let openAfter = app == nil ? nil : openInTarget()
    let started = Date()
    end(2)
    guard let app, let openAfter, window?.isVisible != true else { return }
    let file = openAfter.file ?? newestMarkdown(in: openAfter.folder, since: started)
    OpenIn.open(openAfter.folder, file: file, in: app) { message in showError(message) }
  }
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    cancel()
    return false
  }
}

// MARK: Název relace a otevření složky
extension Composer {
  /// Uložené relace aktuální složky podle názvu, nejnovější první.
  var sessionsByTitle: [PreviousSession] { previousChoices.sorted { $0.modified > $1.modified } }
  /// Jiná uložená relace se stejným názvem ve stejném cílovém adresáři (aktuálně vybraná se nepočítá).
  func existingSession(titled value: String) -> PreviousSession? {
    let key = sessionTitleKey(value)
    guard !key.isEmpty else { return nil }
    let destination =
      (draft.previous.map { URL(fileURLWithPath: $0.path).deletingLastPathComponent() } ?? openInTarget()?.folder)?
      .standardizedFileURL.path
    return sessionsByTitle.first {
      sessionTitleKey($0.title) == key && $0.target.id != draft.previous?.id
        && URL(fileURLWithPath: $0.target.path).deletingLastPathComponent().standardizedFileURL.path == destination
    }
  }
  /// Název vybrané relace, jak je uložený.
  var loadedSessionTitle: String? {
    draft.previous.flatMap { target in previousChoices.first { $0.target.id == target.id }?.title }
  }
  /// Převzaté snímky s neuloženými úpravami (obsah, anotace nebo poznámka se liší od relace).
  func editedCopies(_ copies: Set<String>) -> [String] {
    let origins = draft.imageOrigins
    let session = draft.previous.flatMap { target in previousChoices.first { $0.target.id == target.id } }
    return draft.images.filter { name in
      guard copies.contains(name), let origin = origins[name] else { return false }
      let copy = root.appendingPathComponent(name)
      let source = URL(fileURLWithPath: origin)
      if (try? Data(contentsOf: copy)) != (try? Data(contentsOf: source)) { return true }
      if (try? Data(contentsOf: annotationSidecar(copy))) != (try? Data(contentsOf: annotationSidecar(source))) {
        return true
      }
      return (draft.imageNotes?[name] ?? "") != (session?.imageNotes[source.lastPathComponent] ?? "")
    }
  }
  var isKeyEvent: Bool { NSApp.currentEvent?.type == .keyDown }
  func sessionPlace(_ session: PreviousSession) -> String {
    // Ve společném MD souboru rozliší relace číslo části.
    let shared = previousChoices.filter { $0.target.path == session.target.path }.count > 1
    return [
      session.place, URL(fileURLWithPath: session.target.path).lastPathComponent,
      shared ? LF("Část %ld", session.section) : nil,
    ].compactMap { $0 }.joined(separator: " · ")
  }
  func updateTitleSuggestions() {
    let key = sessionTitleKey(titleField.stringValue)
    guard draft.previous == nil, !key.isEmpty else {
      titleSuggestions.hide()
      return
    }
    var prefix: [PreviousSession] = []
    var other: [PreviousSession] = []
    for session in sessionsByTitle {
      let candidate = sessionTitleKey(session.title)
      guard !candidate.isEmpty, candidate.contains(key) else { continue }
      if candidate.hasPrefix(key) { prefix.append(session) } else { other.append(session) }
    }
    let sessions = Array((prefix + other).prefix(SuggestionList.limit))
    // Přesná shoda jako jediný návrh nic nepřidá.
    if sessions.count == 1, sessionTitleKey(sessions[0].title) == key {
      titleSuggestions.hide()
      return
    }
    suggestedSessions = sessions
    titleSuggestions.show(
      sessions.map { ($0.title, sessionPlace($0)) }, below: titleField, query: titleField.stringValue)
  }
  func pickSuggestion(_ index: Int) {
    guard suggestedSessions.indices.contains(index) else { return }
    let session = suggestedSessions[index]
    titleSuggestions.hide()
    titleField.stringValue = session.title
    if let editor = titleField.currentEditor() {
      editor.selectedRange = NSRange(location: (session.title as NSString).length, length: 0)
    }
    _ = confirmUniqueTitle(session)
  }

  func controlTextDidChange(_ notification: Notification) {
    guard notification.object as? NSTextField === titleField else { return }
    if let target = draft.previous, !renameAllowed.contains(target.id) {
      // Dialog až po dokončení úpravy textu, ne uvnitř zpětného volání pole.
      guard !renamePending else { return }
      renamePending = true
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        defer { self.renamePending = false }
        guard self.window?.isVisible == true, self.draft.previous?.id == target.id else { return }
        self.askRenameOrNew(target)
      }
      return
    }
    updateTitleSuggestions()
  }
  func controlTextDidEndEditing(_ notification: Notification) {
    guard notification.object as? NSTextField === titleField else { return }
    titleSuggestions.hide()
    // Odchod z pole (ne programové uložení stavu ani vlastní dialog) zkontroluje, jestli relace s názvem už existuje.
    guard !snapshotting, !resolvingTitle, !childEditorOpen, !renamePending else { return }
    let title = titleField.stringValue
    DispatchQueue.main.async { [weak self] in
      guard let self, self.window?.isVisible == true, !self.isCompact, !self.childEditorOpen,
        self.titleField.stringValue == title
      else { return }
      _ = self.confirmUniqueTitle()
    }
  }
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard control === titleField, titleSuggestions.isVisible else { return false }
    switch selector {
    case #selector(NSResponder.moveDown(_:)):
      titleSuggestions.move(1)
      return true
    case #selector(NSResponder.moveUp(_:)):
      titleSuggestions.move(-1)
      return true
    case #selector(NSResponder.insertNewline(_:)):
      if let title = titleSuggestions.selected {
        pickSuggestion(title)
        return true
      }
      return false
    case #selector(NSResponder.cancelOperation(_:)):
      titleSuggestions.hide()
      return true
    default: return false
    }
  }

  /// Název se shoduje s jinou uloženou relací. Nová relace se k ní může přidat, přejmenování musí zvolit jiný název. False zastaví uložení.
  @discardableResult func confirmUniqueTitle(_ chosen: PreviousSession? = nil) -> Bool {
    guard !resolvingTitle else { return true }
    var typed = titleField.stringValue
    if let target = draft.previous {
      // Uložená relace: kontrola jen při změně názvu; prázdný název zapíše výchozí.
      if typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { typed = DefaultTitle.resolve(draft.topic) }
      let loaded = previousChoices.first { $0.target.id == target.id }?.title ?? ""
      if sessionTitleKey(typed) == sessionTitleKey(loaded) { return true }
    }
    guard let match = chosen ?? existingSession(titled: typed) else { return true }
    resolvingTitle = true
    defer { resolvingTitle = false }
    titleSuggestions.hide()
    childEditorOpen = true
    defer { childEditorClosed() }
    if draft.previous == nil {
      // Jeden dialog: přidat k relaci, nebo zadat jiný název (pak jen fokus do pole).
      let alert = NSAlert()
      alert.messageText = LF("Relace „%@“ už existuje", match.title)
      alert.informativeText =
        L("Přidat aktuální snímky k této relaci? Jinak zadej jiný název.") + "\n" + sessionPlace(match)
      alert.addButton(withTitle: L("Přidat k relaci"))
      alert.addButton(withTitle: L("Zadat jiný název"))
      alert.window.level = .modalPanel
      if alert.runModal() == .alertFirstButtonReturn,
        let index = previousChoices.firstIndex(where: { $0.target.id == match.target.id })
      {
        // Podle ID, popup slučuje stejné popisky.
        sessionPicker.selectItem(at: index + 1)
        applyPreviousSession(index + 1)
        window.makeKeyAndOrderFront(nil)
        return false
      }
    } else {
      // Přejmenování na název jiné relace: jediný dialog s vysvětlením.
      let retry = NSAlert()
      retry.messageText = LF("Relace „%@“ už existuje", match.title)
      retry.informativeText = L("Zadej jiný název relace.") + "\n" + sessionPlace(match)
      retry.addButton(withTitle: L("OK"))
      retry.window.level = .modalPanel
      retry.runModal()
    }
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(titleField)
    titleField.currentEditor()?.selectAll(nil)
    return false
  }

  /// První úprava názvu vybrané relace: přejmenovat ji, nebo z nových snímků založit novou relaci.
  func askRenameOrNew(_ target: PreviousSessionTarget) {
    let typed = titleField.stringValue
    let caret = titleField.currentEditor()?.selectedRange
    let original = draft.title ?? ""
    let copies = copiedFromSession
    let fresh = draft.images.filter { !copies.contains($0) }
    let alert = NSAlert()
    alert.messageText = L("Změnit název vybrané relace?")
    alert.informativeText =
      fresh.isEmpty
      ? L("Můžeš přejmenovat vybranou relaci. Novou relaci nejde založit, žádný nový snímek tu není.")
      : L("Můžeš přejmenovat vybranou relaci, nebo s tímto názvem založit novou relaci jen s novými snímky.")
    // Úpravy snímků původní relace se při založení nové zahodí; uživatel to musí vědět předem.
    let edited = fresh.isEmpty ? [] : editedCopies(copies)
    if !edited.isEmpty {
      alert.informativeText +=
        "\n\n" + LF("Neuložené úpravy %ld snímků vybrané relace se při založení nové relace zahodí.", edited.count)
    }
    alert.addButton(withTitle: L("Přejmenovat relaci"))
    if !fresh.isEmpty { alert.addButton(withTitle: L("Vytvořit novou relaci")) }
    let cancel = alert.addButton(withTitle: L("Zrušit"))
    cancel.keyEquivalent = "\u{1b}"
    alert.window.level = .modalPanel
    childEditorOpen = true
    let choice = alert.runModal()
    childEditorOpen = false
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(titleField)
    func restoreCaret(_ text: String) {
      titleField.stringValue = text
      window.makeFirstResponder(titleField)
      titleField.currentEditor()?.selectedRange =
        caret.map { NSRange(location: min($0.location, (text as NSString).length), length: 0) }
        ?? NSRange(location: (text as NSString).length, length: 0)
    }
    switch choice {
    case .alertFirstButtonReturn:
      renameAllowed.insert(target.id)
      restoreCaret(typed)
    case .alertSecondButtonReturn where !fresh.isEmpty:
      startNewSessionWithFreshImages(title: typed, copies: copies)
      restoreCaret(typed)
      updateTitleSuggestions()
    default: restoreCaret(original)
    }
  }
  /// Snímky převzaté z uložených relací; pořízené v okně mezi ně nepatří.
  var copiedFromSession: Set<String> {
    let origins = draft.imageOrigins
    return Set(draft.images.filter { origins[$0] != nil })
  }
  /// Nová relace jen se snímky pořízenými teď; převzaté snímky uložené relace odejdou.
  func startNewSessionWithFreshImages(title: String, copies: Set<String>) {
    guard let target = draft.previous else { return }
    // Původ se čte před přepnutím, starší koncept ho odvozuje z vybrané relace.
    let origins = draft.imageOrigins
    switchToNewSession()
    for name in draft.images where copies.contains(name) {
      draft.imageNotes?.removeValue(forKey: name)
      draft.contexts?.removeValue(forKey: name)
      contextSummaries[name] = nil
      removeAnnotatedImage(root.appendingPathComponent(name))
    }
    draft.images.removeAll { copies.contains($0) }
    draft.origins = origins.filter { !copies.contains($0.key) }
    if draft.contexts?.isEmpty == true { draft.contexts = nil }
    // Opuštěná relace si nepamatuje název napsaný pro novou.
    draft.title = title
    titleField.stringValue = title
    selectionText["new"] = nil
    selectionText[target.cacheKey] = nil
    reloadThumbnails()
  }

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
  @objc func openFolderInApp() { open(in: OpenIn.current) }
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

/// Zmenšená kopie snímku pro pruh náhledů; velké PNG by při posunu zpomalovaly kreslení.
func thumbnailImage(_ url: URL, maxPixel: Int = 480) -> NSImage? {
  guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
    let image = CGImageSourceCreateThumbnailAtIndex(
      source, 0,
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        kCGImageSourceCreateThumbnailWithTransform: true,
      ] as CFDictionary)
  else { return NSImage(contentsOf: url) }
  return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
}

/// Systémové API fontů je anotované jako nenulové, ale může vrátit nil; nil ve slovníku atributů shodí CoreText.
func nonNilFont(_ font: NSFont, fallback size: CGFloat) -> NSFont {
  unsafeBitCast(font, to: Int.self) == 0 ? (NSFont(name: "Menlo", size: size) ?? NSFont.systemFont(ofSize: size)) : font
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
