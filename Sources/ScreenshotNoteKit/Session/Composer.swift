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
      toolTip = multilineSource == nil ? nil : L("session.multilineCommentClickOpen")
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
  // What the badge of each image shows and for which folder rules; read once, the file can be tens of MiB.
  var contextSummaries: [String: (policy: ContextPolicy?, saved: Bool, summary: ContextSummary?)] = [:]
  let thumbnails = NSView()
  let thumbnailScroll = NSScrollView()
  let previousShots = ShotArrowButton()
  let nextShots = ShotArrowButton()
  let topicLink = ContextLinkButton()
  let sessionLink = ContextLinkButton()
  let topicPicker = NSPopUpButton()
  let topicDescription = NSTextField(labelWithString: "")
  let laterButton = AppButton()
  /// Delete of the loaded saved session; nil hides the button (a new session, someone else's in a team folder).
  var deletion: ((Draft) -> (info: String, run: () async throws -> Void)?)?
  var deleteButton: AppButton?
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
  /// While recording: a Stop button instead of capturing (also in the collapsed window); AppDelegate handles the stop.
  var onStopRecording: (() -> Void)?
  private(set) var recordingState: RecordingController.State = .idle
  let stopRecordingButton = AppButton()
  let imageCount = NSTextField(labelWithString: "")
  var childEditorOpen = false
  var subfolderCheck: SubfolderNameCheck?
  // A screenshot taken while a nested editor is open collapses the window; it expands again when the editor closes.
  func childEditorClosed() {
    childEditorOpen = false
    if isCompact && recordingState == .idle { expandCompact() }
  }
  let sessionPicker = NSPopUpButton()
  var previousChoices: [PreviousSession] = []
  var selectionText: [String: (String, String)] = [:]
  // Subfolder of the new session next to the folder picker.
  let subfolderLink = ContextLinkButton()
  private var subfolderTopicID: String?
  // Open the folder in an app: the icon opens in the last choice, the arrow offers others.
  // ⋯ after the subfolder: open the folder in an app; the arrow on Save: save and open.
  let folderMoreButton = AppButton()
  let saveMenuButton = SplitChevronButton()
  var folderPopover: NSPopover?
  // Suggestions of existing titles under the title field.
  let titleSuggestions = SuggestionList()
  var snapshotting = false, resolvingTitle = false, renamePending = false
  // App the session opens in after saving; nil = save only.
  private var openAfterSave: FolderApp?
  // Sessions behind the suggestions in the list, in the same order.
  var suggestedSessions: [PreviousSession] = []
  // Sessions for which the user confirmed the rename.
  var renameAllowed = Set<String>()
  /// Frame of the window that flew to the Dock before the screenshot; nil = the window stayed as it was.
  var dockedFrame: NSRect?
  var departProxy: NSWindow?
  /// After cancel or "Save right away" the window gets the keyboard back only if it had it before the screenshot.
  var dockedWasKey = false
  var returnProxy: NSWindow?
  var returnGeneration = 0

  init(draft: Draft, root: URL) {
    self.draft = draft
    self.root = root
    if self.draft.topic == nil { self.draft.topic = Topics.initialTopic }
    // Older draft: screenshot origins are derived right away; switching to a new session would lose them.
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
    titleField.placeholderString = L("session.noteTitle")
    titleField.stringValue = draft.title ?? ""
    titleField.delegate = self
    view.addSubview(titleField)
    titleSuggestions.onPick = { [weak self] index in self?.pickSuggestion(index) }
    let collapse = styledButton(
      "", symbol: "arrow.down.right.and.arrow.up.left", role: .quiet,
      frame: NSRect(x: 736, y: 506, width: 36, height: 34), target: self, action: #selector(toggleCompact))
    collapse.toolTip = L("session.collapseNoteSeeWindow")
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
    folderMoreButton.toolTip = L("session.moreFolderActions")
    folderMoreButton.setAccessibilityLabel(L("session.moreFolderActions"))
    view.addSubview(folderMoreButton)
    let add = addShotButton
    add.title = L("session.addRegion")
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
    captureOptions.toolTip = L("session.moreCaptureOptions")
    captureOptions.setAccessibilityLabel(L("session.moreCaptureOptions"))
    captureGroup.addSubview(captureOptions)
    configureStopButton(stopRecordingButton)
    view.addSubview(stopRecordingButton)
    updateRecordingControls()
    refreshTopics()
    // Screenshots scroll with arrows (by page, smoothly); the scroller is hidden. A layer speeds up drawing while scrolling.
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
    NotificationCenter.default.addObserver(
      self, selector: #selector(refreshBadges), name: .globalContextChanged, object: nil)
    for (arrow, symbol, label, x) in [
      (previousShots, "chevron.left", L("session.previousScreenshots"), CGFloat(14)),
      (nextShots, "chevron.right", L("session.nextScreenshots"), CGFloat(750)),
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
    comment.placeholderString = L("session.addCommentEllipsis")
    comment.markdownText = draft.comment
    comment.onExpand = { [weak self] in self?.expandComment() }
    input.addSubview(comment)
    let expand = styledButton(
      "", symbol: "line.3.horizontal", role: .quiet, frame: NSRect(x: 702, y: 4, width: 34, height: 32), target: self,
      action: #selector(expandComment))
    expand.toolTip = L("common.openMarkdownEditor")
    input.addSubview(expand)
    view.addSubview(DesignDivider(NSRect(x: 28, y: 78, width: 744, height: 1)))
    let cancel = styledButton(
      L("common.cancel"), role: .quiet, frame: NSRect(x: 28, y: 22, width: 90, height: 34), target: self,
      action: #selector(cancel))
    cancel.keyEquivalent = "\u{1b}"
    view.addSubview(cancel)
    let delete = styledButton(
      L("session.deleteSession"), symbol: "trash", role: .quiet, frame: NSRect(x: 126, y: 22, width: 160, height: 34),
      target: self, action: #selector(deleteSession(_:)))
    deleteButton = delete
    view.addSubview(delete)
    updateDeleteButton()
    let save = saveButton
    save.title = L("common.save")
    save.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
    save.imagePosition = .imageLeading
    save.role = .primary
    save.target = self
    save.action = #selector(self.save)
    save.frame = NSRect(x: 644, y: 22, width: 128, height: 34)
    save.trailingInset = 30
    save.keyEquivalent = "\r"
    view.addSubview(save)
    // Save as a split button: the arrow offers save and open.
    saveMenuButton.target = self
    saveMenuButton.action = #selector(showSaveMenu)
    saveMenuButton.frame = NSRect(x: 742, y: 22, width: 30, height: 34)
    saveMenuButton.toolTip = L("session.moreSaveOptions")
    saveMenuButton.setAccessibilityLabel(L("session.moreSaveOptions"))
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
    // A team folder has a team icon.
    for (item, topic) in zip(topicPicker.itemArray, availableTopics) where topic.cloudTeam == true {
      item.image = NSImage(systemSymbolName: "person.2", accessibilityDescription: L("common.teamFolder"))
      item.image?.isTemplate = true
    }
    if let i = availableTopics.firstIndex(where: { $0.id == draft.topic?.id }) { topicPicker.selectItem(at: i) }
    changeTopic()
  }
  /// Folder from a Shortcuts action only for an empty new session; a filled-in or saved one keeps its own.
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
      + (topic.combined ? L("session.oneSharedMarkdownFile") : L("session.markdownFileEachSession"))
    topicLink.title = topic.displayName
    topicLink.toolTip = topic.displayName + "\n" + topic.storageKind + (topic.detail.isEmpty ? "" : "\n" + topic.detail)
    topicLink.image = NSImage(systemSymbolName: topic.storageSymbol, accessibilityDescription: topic.storageKind)
    // Another folder: that folder's last chosen subfolder.
    if subfolderTopicID != topic.id {
      if subfolderTopicID != nil || draft.subfolder == nil { draft.subfolder = LastSubfolder.get(topic) }
      subfolderTopicID = topic.id
    }
    refreshSubfolder()
    refreshPreviousSessions()
    refreshBadges()
  }
  /// The folder's current state (subfolder tree from the server), not the copy saved in the draft.
  var liveTopic: Topic? {
    draft.topic.map { topic in
      topic.cloudFolderID == nil ? topic : (CloudFolders.shared.topics.first { $0.id == topic.id } ?? topic)
    }
  }
  func layoutContextRow() {
    let available = max(0, (topicLink.superview?.bounds.width ?? window?.contentView?.bounds.width ?? 800) - 56)
    // Sharing has a fixed text and gets its full width; the links split the rest left of the capture buttons.
    let copyWidth = copyLinkButton.isHidden ? 0 : copyLinkWidth(maximum: 240)
    let showsSession = sessionLink.superview != nil && !sessionLink.isHidden
    let links = CGFloat(1 + (subfolderLink.isHidden ? 0 : 1) + (showsSession ? 1 : 0))
    let moreWidth: CGFloat = folderMoreButton.isHidden ? 0 : 32
    let cap = max(0, (available - 174 - 8 - 32 - copyWidth - moreWidth - 4) / links)
    topicLink.frame = NSRect(x: 28, y: 430, width: topicLink.fittingWidth(maximum: cap), height: 36)
    // Subfolder right after the folder; when hidden it takes no space.
    subfolderLink.frame = NSRect(
      x: topicLink.frame.maxX + 4, y: 430, width: subfolderLink.isHidden ? 0 : subfolderLink.fittingWidth(maximum: cap),
      height: 36)
    let folderEnd = subfolderLink.isHidden ? topicLink.frame.maxX : subfolderLink.frame.maxX
    // The "open folder" link right after the folder, separated by a dot.
    folderMoreButton.frame = NSRect(x: folderEnd + 4, y: 432, width: moreWidth, height: 32)
    let rowEnd = folderMoreButton.isHidden ? folderEnd : folderMoreButton.frame.maxX
    sessionLink.frame = NSRect(x: rowEnd + 16, y: 430, width: sessionLink.fittingWidth(maximum: cap), height: 36)
    // The session link is not shown in the window; if it were, the button would go after it.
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
  /// Recording state from AppDelegate: capturing hides, Stop appears instead (Cancel during setup and countdown).
  func setRecordingState(_ state: RecordingController.State) {
    recordingState = state
    updateRecordingControls()
  }
  var stopTitle: String { recordingState == .recording ? L("common.stopRecording") : L("common.cancelRecording") }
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
  // The only place where the Share link button's look changes.
  func setCopyLinkState(copied: Bool) {
    let title = L("session.shareLinkEllipsis")
    copyLinkButton.title = title
    copyLinkButton.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
    copyLinkButton.imagePosition = .imageLeading
    copyLinkButton.role = .quiet
    copyLinkButton.toolTip = L("session.setUpCopyLink")
    copyLinkButton.setAccessibilityLabel(title)
    copyLinkButton.needsDisplay = true
    layoutContextRow()
  }
  // Share link opens a dialog like on the web: audience, address, copying and revoking.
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
  /// Starts a video recording from the panel (opens the recording setup).
  var onRecord: (() -> Void)?
  /// Whether a recording can start now (no other recording or capture is running).
  var recordingAvailable: () -> Bool = { true }
  /// Menu under Add region: full-screen screenshot and video recording.
  func captureOptionsMenu() -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    let fullscreen = NSMenuItem(
      title: L("session.addFullscreenScreenshot"), action: #selector(addFullscreenScreenshot), keyEquivalent: "")
    fullscreen.target = self
    fullscreen.image = NSImage(systemSymbolName: "display", accessibilityDescription: nil)
    menu.addItem(fullscreen)
    let record = NSMenuItem(title: L("common.recordVideoEllipsis"), action: #selector(recordVideo), keyEquivalent: "")
    record.target = self
    record.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: nil)
    record.isEnabled = onRecord != nil && recordingAvailable()
    menu.addItem(record)
    return menu
  }
  @objc func recordVideo() { onRecord?() }
  @objc func showCaptureOptions() {
    let menu = captureOptionsMenu()
    menu.popUp(below: captureOptions)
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
  // Returns true when Cancel would lose unsaved work.
  var hasUnsavedWork: (() -> Bool)?
  enum CancelChoice { case keep, later, discard }
  /// Cancel with unsaved work asks first; nil means keep editing.
  /// 0 closes without changes and keeps the parked draft, 3 explicitly discards it.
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
    alert.messageText = L("session.discardDraftNote")
    alert.informativeText = L("session.unsavedScreenshotsTextLost")
    alert.addButton(withTitle: L("session.keepLater"))
    let discard = alert.addButton(withTitle: L("common.discard"))
    discard.hasDestructiveAction = true
    let keep = alert.addButton(withTitle: L("session.keepEditing"))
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
  func updateDeleteButton() { deleteButton?.isHidden = deletion?(draft) == nil }
  /// Asks first; the window closes (discarding its working copy) only after the delete succeeded.
  @objc func deleteSession(_ sender: NSButton) {
    snapshotFields()
    guard let operation = deletion?(draft),
      ask(L("session.deleteSessionConfirm"), operation.info, buttons: [L("common.delete"), L("common.cancel")]) == 0
    else { return }
    sender.isEnabled = false
    Task { @MainActor [weak self] in
      do {
        try await operation.run()
        self?.end(3)
      } catch {
        sender.isEnabled = true
        showError(error.localizedDescription)
      }
    }
  }
  @objc func save() {
    openAfterSave = nil
    performSave()
  }
  @objc func saveAndOpen(_ sender: NSMenuItem) {
    openAfterSave = app(for: sender)
    performSave()
  }
  func performSave() {
    // Enter with a selected suggestion picks the suggestion; clicking Save saves.
    if titleSuggestions.isVisible, isKeyEvent, let index = titleSuggestions.selected {
      pickSuggestion(index)
      return
    }
    titleSuggestions.hide()
    guard !renamePending else { return }
    // A fresh session list only for a new session or a changed title; a normal save does not walk the library.
    if draft.previous == nil || sessionTitleKey(titleField.stringValue) != sessionTitleKey(loadedSession?.title ?? "") {
      refreshPreviousSessions()
    }
    guard confirmUniqueTitle() else { return }
    // A new untitled session gets the time, so sessions with the same default title are not mixed up; an AI title leaves it empty.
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
    // Open after saving: the target is found before saving, the new session's file after it.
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
