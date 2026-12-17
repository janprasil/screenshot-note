import AppKit
import Carbon
import ServiceManagement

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
  var contextSummaries: [String: ContextSummary?] = [:]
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
  var snapshotting = false, resolvingTitle = false, renamePending = false
  // Aplikace, ve které se relace po uložení otevře; nil = jen uložit.
  private var openAfterSave: FolderApp?
  // Relace za návrhy v seznamu, ve stejném pořadí.
  var suggestedSessions: [PreviousSession] = []
  // Relace, u kterých uživatel potvrdil přejmenování.
  var renameAllowed = Set<String>()
  /// Rámeček okna, které před snímkem odletělo k Docku; nil = okno zůstalo, jak bylo.
  var dockedFrame: NSRect?
  var departProxy: NSWindow?
  /// Po zrušení nebo „Hned uložit“ dostane okno klávesnici zpět jen, když ji mělo před snímkem.
  var dockedWasKey = false
  var returnProxy: NSWindow?
  var returnGeneration = 0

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
  func configureStopButton(_ button: AppButton) {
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
  var stopTitle: String { recordingState == .recording ? L("Zastavit záznam") : L("Zrušit záznam") }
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
  @objc func expandComment() {
    childEditorOpen = true
    defer { childEditorClosed() }
    window.makeFirstResponder(nil)
    let editor = MarkdownEditor()
    if let value = editor.run(comment.markdownText) { comment.markdownText = value }
    window.makeKeyAndOrderFront(nil)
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
