import AppKit
import Carbon

@testable import ScreenshotNoteKit

// --self-test: composer window, capture controls, cancel/recovery and panels.

func composerImageTests(topic: Topic, topicRoot: URL) throws -> (compose: Composer, deleteRoot: URL, remove: NSButton) {
  let deleteRoot = topicRoot.appendingPathComponent("deletion")
  try fm.createDirectory(at: deleteRoot, withIntermediateDirectories: true)
  for name in ["a.png", "b.png"] {
    try Data([1]).write(to: deleteRoot.appendingPathComponent(name))
    try Data([2]).write(to: annotationSidecar(deleteRoot.appendingPathComponent(name)))
  }
  let compose = Composer(
    draft: Draft(images: ["a.png", "b.png"], comment: "Zachovat", title: "Nadpis", topic: topic), root: deleteRoot)
  let remove = NSButton()
  remove.tag = 0
  compose.removeImage(remove)
  assert(compose.draft.images == ["b.png"] && compose.draft.topic == topic && compose.draft.comment == "Zachovat")
  assert(
    !fm.fileExists(atPath: deleteRoot.appendingPathComponent("a.png").path)
      && !fm.fileExists(atPath: annotationSidecar(deleteRoot.appendingPathComponent("a.png")).path))
  let imageBeforeNote = try Data(contentsOf: deleteRoot.appendingPathComponent("b.png"))
  compose.setImageNote("# Per-image note\n**Detail**", for: "b.png")
  assert(compose.draft.imageNotes?["b.png"] == "# Per-image note\n**Detail**")
  let imageAfterNote = try Data(contentsOf: deleteRoot.appendingPathComponent("b.png"))
  assert(imageBeforeNote == imageAfterNote)
  let thumbnail = compose.buttons[0] as! ScreenshotThumbnailButton
  // No overlay actions: clicking a card opens the editor, the note is below the screenshot.
  assert(thumbnail.action == #selector(Composer.edit) && thumbnail.subviews.allSatisfy { !($0 is NSButton) })
  assert(
    thumbnail.notePreview.stringValue == "# Per-image note **Detail**"
      && thumbnail.notePreview.lineBreakMode == .byTruncatingTail && thumbnail.notePreview.maximumNumberOfLines == 1)
  assert(thumbnail.notePreview.frame.minY > thumbnail.imageDisplayRect.maxY)
  compose.setImageNote("", for: "b.png")
  assert(compose.draft.imageNotes?["b.png"] == nil)
  print("PASS: thumbnail card opens the editor, note below the image, per-image notes independent of PNG editing")
  // A video's element sidecar without page context (the context capture failed) still gets the context badge,
  // whose menu is the only way to remove it.
  try Data([1]).write(to: deleteRoot.appendingPathComponent("v.png"))
  try Data("{}".utf8).write(to: videoElementsSidecar(deleteRoot.appendingPathComponent("v.png")))
  let orphan = Composer(draft: Draft(images: ["v.png"], comment: "", title: "", topic: topic), root: deleteRoot)
  func hasContextBadge() -> Bool {
    orphan.reloadThumbnails()
    return orphan.thumbnails.subviews.contains { ($0 as? NSButton)?.action == #selector(Composer.showContextMenu(_:)) }
  }
  assert(hasContextBadge(), "no context badge for an element sidecar without context")
  orphan.removeImageContext("v.png")
  assert(
    !fm.fileExists(atPath: videoElementsSidecar(deleteRoot.appendingPathComponent("v.png")).path) && !hasContextBadge())
  print("PASS: an element sidecar without page context has the context badge that removes it")
  try contextBadgeTests(root: topicRoot.appendingPathComponent("badges"))
  return (compose, deleteRoot, remove)
}

/// The badge says what the chosen folder would get of the context of each image.
private func contextBadgeTests(root: URL) throws {
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  let bundle = CaptureContextFiles(
    bundle: Data(
      #"{"format":"screenshot-note-context","version":1,"policy":{},"page":{"url":"https://a.test/"},"summary":{"consoleErrors":2}}"#
        .utf8))!
  let mac = ["app": ["name": "Preview"]]
  let text = textPNG(["Visible message"])
  let files: [(String, CaptureContextFiles?)] = [
    ("page.png", .combining(bundle, mac: mac, text: true)), ("app.png", .combining(nil, mac: mac, text: false)),
    ("text.png", .combining(nil, mac: [:], text: true)), ("none.png", nil),
  ]
  for (name, context) in files {
    let image = root.appendingPathComponent(name)
    try (name == "text.png" ? text : Data([1])).write(to: image)
    try context?.write(besides: image)
  }
  func folder(_ change: (inout ContextPolicy) -> Void) -> Topic {
    let id = UUID().uuidString
    var topic = Topic(
      id: id, name: id, detail: "", folder: root.appendingPathComponent(id).path, combined: false, combinedFile: "N.md")
    var policy = ContextPolicy()
    change(&policy)
    topic.contextPolicy = policy
    return topic
  }
  let all = folder { _ in }
  let note = Composer(
    draft: Draft(
      images: files.map(\.0), comment: "", title: "", topic: all,
      contexts: Dictionary(uniqueKeysWithValues: files.compactMap { $1 == nil ? nil : ($0, $0 + ".context.json") })),
    root: root)
  note.show(present: false)
  func badges() -> [Int: String] {
    let found = note.thumbnails.subviews.compactMap { $0 as? NSButton }.filter {
      $0.action == #selector(Composer.showContextMenu(_:))
    }
    return Dictionary(uniqueKeysWithValues: found.map { ($0.tag, $0.toolTip ?? "") })
  }
  /// The badges after the folder is chosen in the window.
  func choose(_ topic: Topic) -> [Int: String] {
    note.availableTopics = [topic]
    note.topicPicker.removeAllItems()
    note.topicPicker.addItem(withTitle: topic.name)
    note.changeTopic()
    return badges()
  }
  // Text that nobody has read yet does not hold the window up; here it is read.
  _ = ImageText.shared.text(of: text, by: .now() + 60)
  let errors = LF("browser.errors", 2)
  var shown = choose(all)
  assert(Set(shown.keys) == [0, 1, 2] && shown[0]!.contains(errors) && shown[1]!.contains("Preview"), "\(shown)")
  shown = choose(folder { $0.enabled = false })
  assert(shown.isEmpty, "a folder with the context off: \(shown)")
  shown = choose(folder { $0.includeApp = false })
  assert(Set(shown.keys) == [0, 2], "app off: \(shown)")
  shown = choose(
    folder { ($0.includeImageText, $0.includeConsole) = (false, false) })
  assert(Set(shown.keys) == [0, 1] && !shown[0]!.contains(errors), "text and console off: \(shown)")
  assert(choose(all).count == 3, "back in the first folder")
  // The global setting limits the folder; the open window follows it.
  func global(_ change: (inout ContextPolicy) -> Void) -> [Int: String] {
    var setting = everyPart
    change(&setting)
    setGlobalContext(setting)
    NotificationCenter.default.post(name: .globalContextChanged, object: nil)
    return badges()
  }
  defer { setGlobalContext(everyPart) }
  shown = global { ($0.includeApp, $0.includeConsole) = (false, false) }
  assert(Set(shown.keys) == [0, 2] && !shown[0]!.contains(errors), "app and console off globally: \(shown)")
  shown = global { $0.redactHeaders = ["X-Added-Later"] }
  assert(Set(shown.keys) == [1, 2], "browser context without the redaction: \(shown)")
  assert(global { _ in }.count == 3, "everything on again")
  print(
    "PASS: the context badge shows what the chosen folder would get and changes with the folder and the global setting"
  )
}

func captureControlTests(compose: Composer, remove: NSButton, topic: Topic, deleteRoot: URL) {
  compose.removeImage(remove)
  assert(compose.draft.images.isEmpty && !compose.saveButton.isEnabled && compose.addShotButton.isEnabled)
  let shortcut = Shortcut(key: 21, modifiers: UInt32(controlKey | optionKey | shiftKey), name: "4")
  func shortcutEvent(_ key: UInt16, _ flags: NSEvent.ModifierFlags) -> NSEvent {
    NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
      characters: "4", charactersIgnoringModifiers: "4", isARepeat: false, keyCode: key)!
  }
  assert(shortcut.matches(shortcutEvent(21, [.control, .option, .shift, .capsLock])))
  assert(!shortcut.matches(shortcutEvent(21, [.control, .option])))
  assert(!shortcut.matches(shortcutEvent(21, [.control, .option, .shift, .command])))
  assert(!shortcut.matches(shortcutEvent(20, [.control, .option, .shift])))
  let hotkeyProbe = Hotkeys()
  var triggered: [Int] = []
  hotkeyProbe.callback = { triggered.append($0) }
  assert(hotkeyProbe.trigger(1, at: 10))
  assert(!hotkeyProbe.trigger(1, at: 10.05))
  assert(hotkeyProbe.trigger(2, at: 10.1))
  assert(hotkeyProbe.trigger(1, at: 10.4))
  assert(triggered == [1, 2, 1])
  let captureProbe = Composer(draft: Draft(images: [], comment: "", title: "", topic: topic), root: deleteRoot)
  captureProbe.show(present: false)
  assert(captureProbe.topicLink.superview != nil && captureProbe.addShotButton.superview != nil)
  assert(captureProbe.sessionLink.superview == nil && captureProbe.laterButton.superview == nil)
  assert(
    captureProbe.copyLinkButton.superview != nil && captureProbe.copyLinkButton.isHidden
      && captureProbe.shareableSessionID() == nil)
  // The visible button does not overlap the configuration, the session link or capturing.
  captureProbe.copyLinkButton.isHidden = false
  captureProbe.layoutContextRow()
  assert(
    !captureProbe.copyLinkButton.frame.intersects(captureProbe.topicLink.frame)
      && !captureProbe.copyLinkButton.frame.intersects(captureProbe.captureGroup.frame))
  captureProbe.window.contentView!.addSubview(captureProbe.sessionLink)
  captureProbe.layoutContextRow()
  assert(
    !captureProbe.copyLinkButton.frame.intersects(captureProbe.sessionLink.frame)
      && !captureProbe.copyLinkButton.frame.intersects(captureProbe.captureGroup.frame))
  captureProbe.sessionLink.removeFromSuperview()
  // Menu under Add region: full screen and Record video (no submenu, opens the recording settings); without a handler it is disabled.
  let options = captureProbe.captureOptionsMenu()
  assert(options.items.count == 2 && options.items[1].submenu == nil && !options.items[1].isEnabled)
  var recorded = 0
  captureProbe.onRecord = { recorded += 1 }
  let recordItem = captureProbe.captureOptionsMenu().items[1]
  assert(recordItem.isEnabled && recordItem.action == #selector(Composer.recordVideo))
  captureProbe.recordVideo()
  assert(recorded == 1)
  captureProbe.onRecord = nil
  // While recording, capturing is hidden; Stop is in the window and in the collapsed state, and stops the recording.
  var stops = 0
  captureProbe.onStopRecording = { stops += 1 }
  captureProbe.setRecordingState(.recording)
  assert(
    captureProbe.captureGroup.isHidden && !captureProbe.stopRecordingButton.isHidden
      && captureProbe.stopRecordingButton.title == L("common.stopRecording"))
  captureProbe.stopRecording()
  assert(stops == 1)
  captureProbe.collapseCompact()
  let compactStop = captureProbe.window.contentView!.subviews.compactMap { $0 as? AppButton }.first {
    $0.action == #selector(Composer.stopRecording)
  }
  assert(compactStop != nil && captureProbe.window.sharingType == .none)
  captureProbe.setRecordingState(.idle)
  assert(
    !captureProbe.window.contentView!.subviews.contains {
      ($0 as? AppButton)?.action == #selector(Composer.stopRecording)
    })
  captureProbe.expandCompact()
  assert(
    !captureProbe.captureGroup.isHidden && captureProbe.stopRecordingButton.isHidden
      && captureProbe.window.sharingType == .readOnly)
  captureProbe.onStopRecording = nil
  assert(captureProbe.addShotButton.isEnabled && !captureProbe.saveButton.isEnabled)
  captureProbe.window.close()
  print("PASS: capture controls without session picker, exact shortcut matching and duplicate hotkey suppression")
}

func cancelAndRecoveryTests(root: URL, topic: Topic) throws {
  // Cancel with unsaved work asks; Keep for Later saves a draft, Discard discards, Continue keeps the window open.
  let cancelRoot = root.appendingPathComponent("cancel")
  try fm.createDirectory(at: cancelRoot, withIntermediateDirectories: true)
  try Data([9]).write(to: cancelRoot.appendingPathComponent("c.png"))
  let unsaved = Draft(images: ["c.png"], comment: "Text", title: "Neuloženo", topic: topic)
  let cancelProbe = Composer(draft: unsaved, root: cancelRoot)
  cancelProbe.show(present: false)
  let pristine = draftSignature(Draft(images: [], comment: "", topic: topic), root: cancelRoot)
  cancelProbe.hasUnsavedWork = { draftSignature(cancelProbe.draft, root: cancelRoot) != pristine }
  assert(
    cancelProbe.requestedCancel(confirm: { .keep }) == nil && cancelProbe.requestedCancel(confirm: { .later }) == 1
      && cancelProbe.requestedCancel(confirm: { .discard }) == 3)
  let openedSignature = draftSignature(unsaved, root: cancelRoot)
  cancelProbe.hasUnsavedWork = { draftSignature(cancelProbe.draft, root: cancelRoot) != openedSignature }
  assert(
    cancelProbe.requestedCancel(confirm: {
      assertionFailure("Unchanged draft asked")
      return .keep
    }) == 0)
  try Data([10]).write(to: cancelRoot.appendingPathComponent("c.png"))
  assert(cancelProbe.requestedCancel(confirm: { .keep }) == nil)
  cancelProbe.window.close()
  // The backup after a screenshot comes back as an unfinished note on the next launch.
  let recoveryProbe = AppDelegate()
  let recovered = root.appendingPathComponent("recovery")
  let storage = root.appendingPathComponent("storage")
  try recoveryProbe.persist(unsaved, root: cancelRoot, to: recovered)
  let didRestore = try recoveryProbe.restoreRecoveredDraft(from: recovered, to: storage)
  assert(didRestore && !fm.fileExists(atPath: recovered.path))
  let restoredDraft = try readDraft(storage)
  assert(restoredDraft.images.count == 1 && restoredDraft.title == "Neuloženo" && restoredDraft.comment == "Text")
  let again = try recoveryProbe.restoreRecoveredDraft(from: recovered, to: storage)
  assert(!again)
  // A newer saved draft takes precedence over an older backup; the backup is discarded.
  var newer = unsaved
  newer.title = "Novější"
  try recoveryProbe.persist(unsaved, root: cancelRoot, to: recovered)
  try recoveryProbe.persist(newer, root: cancelRoot, to: storage)
  try fm.setAttributes(
    [.modificationDate: Date(timeIntervalSinceNow: -60)],
    ofItemAtPath: recovered.appendingPathComponent("draft.json").path)
  let staleBackup = try recoveryProbe.restoreRecoveredDraft(from: recovered, to: storage)
  assert(!staleBackup && (try! readDraft(storage)).title == "Novější" && !fm.fileExists(atPath: recovered.path))
  try recoveryProbe.persist(unsaved, root: cancelRoot, to: recovered)
  try fm.setAttributes(
    [.modificationDate: Date(timeIntervalSinceNow: -120)],
    ofItemAtPath: storage.appendingPathComponent("draft.json").path)
  let fresher = try recoveryProbe.restoreRecoveredDraft(from: recovered, to: storage)
  assert(fresher && (try! readDraft(storage)).title == "Neuloženo")
  // Discard deletes the parked draft and its screenshots; the next screenshot no longer opens it.
  let parkedImages = (try readDraft(storage)).images
  recoveryProbe.discardParkedDraft(at: storage)
  assert(
    (try! readDraft(storage)).images.isEmpty
      && parkedImages.allSatisfy { !fm.fileExists(atPath: storage.appendingPathComponent($0).path) })
  // Keep for later ends in Unsaved sessions; the draft slot is empty again, an empty draft is not parked, text alone is listed.
  let unsavedList = root.appendingPathComponent("unsaved-list")
  try recoveryProbe.persist(unsaved, root: cancelRoot, to: storage)
  try recoveryProbe.parkDraftInUnsaved(from: storage, into: unsavedList)
  assert(!fm.fileExists(atPath: storage.path))
  try recoveryProbe.parkDraftInUnsaved(from: storage, into: unsavedList)
  let textOnly = Draft(images: [], comment: "Jen text", topic: topic)
  try recoveryProbe.persist(textOnly, root: cancelRoot, to: storage)
  try recoveryProbe.parkDraftInUnsaved(from: storage, into: unsavedList)
  let listed = recoveryProbe.unsavedQuickSessions(in: unsavedList)
  assert(
    listed.count == 2 && listed.contains { $0.draft.title == "Neuloženo" && $0.draft.images.count == 1 }
      && listed.contains { $0.draft.comment == "Jen text" })
  // Search: every word must match, title beats note beats image note beats annotation note, diacritics ignored.
  let found = [
    SessionChoice(title: "Nová relace", detail: ""),
    SessionChoice(title: "A", detail: "", search: ["Jiné", "", "", "přihlášení"]),
    SessionChoice(title: "B", detail: "", search: ["Jiné", "", "Přihlášení selhalo", ""]),
    SessionChoice(title: "C", detail: "", search: ["Přihlášení", "", "", ""]),
    SessionChoice(title: "D", detail: "", search: ["Jiné", "prihlaseni", "", ""]),
    SessionChoice(title: "E", detail: "", search: ["Nic", "", "", ""]),
  ]
  assert(sessionSearch(found, query: "PRIHLASENI") == [0, 3, 4, 2, 1])
  assert(sessionSearch(found, query: "přihlášení selhalo") == [0, 2])
  assert(sessionSearch(found, query: "  ") == [0, 1, 2, 3, 4, 5])
  print(
    "PASS: cancel/close with unsaved work asks (keep/later/discard), unchanged drafts close directly, autosaved draft is recovered on next launch, kept drafts land in Unsaved sessions, session search ranks by field"
  )
}

/// The note has the recording, but its backup may fail. Here because the window needs the main thread.
func recordingBackupTests(root: URL) throws {
  final class HiddenWindow: NSWindow { override func makeKeyAndOrderFront(_ sender: Any?) {} }
  let app = AppDelegate()
  let recordings = root.appendingPathComponent("recordings")
  let backups = root.appendingPathComponent("backups")
  app.draftBackup = backups.appendingPathComponent("recovery")
  let image = CGContext(
    data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
  for writable in [false, true] {
    let note = root.appendingPathComponent("note-\(writable)")
    for folder in [note, backups, recordings] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let composer = Composer(draft: Draft(images: [], comment: ""), root: note)
    composer.window = HiddenWindow()
    app.composer = composer
    let video = recordings.appendingPathComponent(UUID().uuidString + ".mp4")
    try Data([1]).write(to: video)
    try fm.setAttributes([.posixPermissions: writable ? 0o700 : 0o500], ofItemAtPath: backups.path)
    app.recordingMac = ["app": ["name": "Recorded"]]
    app.deliverRecording(
      .success(RecordingResult(video: video, durationMs: 1000, width: 8, height: 8, poster: image, frames: [])),
      storage: note, recordings: recordings
    ) { _, error in assertionFailure("not delivered: \(error)") }
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backups.path)
    let held = try fm.contentsOfDirectory(atPath: recordings.path)
    assert(composer.draft.images.count == 1, "the note gets the recording")
    // Without a browser the context has the recorded app.
    let context = note.appendingPathComponent(composer.draft.contexts?.values.first ?? "missing")
    let mac = json((try? Data(contentsOf: context)) ?? Data())["mac"] as? [String: [String: String]]
    assert(
      mac == ["app": ["name": "Recorded"]] && app.recordingMac.isEmpty, "recording context: \(String(describing: mac))")
    assert(held.count == (writable ? 0 : 1), "holding goes only after a backup, written \(writable): \(held)")
    try fm.removeItem(at: recordings)
  }

  // Next to an open note, a quick session that could not be saved goes to Unsaved.
  let unsaved = root.appendingPathComponent("unsaved")
  try fm.createDirectory(at: unsaved, withIntermediateDirectories: true)
  for writable in [false, true] {
    let quick = root.appendingPathComponent("quick-\(writable)")
    try fm.createDirectory(at: quick, withIntermediateDirectories: true)
    try Data([1]).write(to: quick.appendingPathComponent("a.png"))
    try fm.setAttributes([.posixPermissions: writable ? 0o700 : 0o500], ofItemAtPath: unsaved.path)
    var shown: [URL] = []
    let stored = app.keepUnsavedQuickSession(
      Draft(images: ["a.png"], comment: ""), root: quick, error: CocoaError(.fileWriteUnknown), into: unsaved
    ) { shown.append($1) }
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: unsaved.path)
    assert(stored == writable && app.unsavedQuickSessions(in: unsaved).count == (writable ? 1 : 0))
    assert(
      shown.count == 1 && fm.fileExists(atPath: shown[0].appendingPathComponent("a.png").path),
      "the files stay and are shown: \(shown)")
  }
  app.composer = nil
  print("PASS: a recording leaves its holding folder only when the note has a permanent copy")
}

func panelTests() -> ScreenshotPanel {
  let panel = ScreenshotPanel(
    contentRect: NSRect(x: 50, y: 50, width: 740, height: 450), styleMask: [.titled, .nonactivatingPanel],
    backing: .buffered, defer: false)
  prepareScreenshotPanel(panel)
  assert(
    panel.collectionBehavior.contains(.canJoinAllSpaces) && panel.collectionBehavior.contains(.fullScreenAuxiliary))
  assert(panel.collectionBehavior.contains(.canJoinAllApplications))
  assert(!panel.collectionBehavior.contains(.moveToActiveSpace) && panel.level == .floating && !panel.hidesOnDeactivate)
  assert(
    !panel.styleMask.contains(.titled) && panel.frame.size == panel.contentView!.bounds.size
      && panel.isMovableByWindowBackground)
  // Check the live AppKit field editor as well as the inactive text layout.
  for (height, size) in [(24.0, 13.0), (42.0, 27.0)] {
    let field = CenteredTextField(frame: NSRect(x: 20, y: 20, width: 300, height: height))
    field.isBordered = false
    field.drawsBackground = false
    field.font = .systemFont(ofSize: size)
    field.stringValue = "Test čgj"
    field.usesSingleLineMode = true
    panel.contentView!.addSubview(field)
    let rect = field.cell!.drawingRect(forBounds: field.bounds)
    assert(abs(rect.midY - field.bounds.midY) < 0.5)
    panel.makeFirstResponder(field)
    field.selectText(nil)
    assert(field.currentEditor() != nil)
    if let editor = field.currentEditor() {
      let editorRect = field.convert(editor.bounds, from: editor)
      assert(abs(editorRect.midY - field.bounds.midY) < 2)
    }
    panel.makeFirstResponder(nil)
    field.removeFromSuperview()
  }
  print("PASS: centered inactive and editing text fields, frameless movable panels")
  return panel
}

func compactComposerTests(panel: ScreenshotPanel, compose: Composer, deleteRoot: URL, topic: Topic) throws {
  panel.isReleasedWhenClosed = false
  compose.window = panel
  compose.titleField.stringValue = "Rozepsaný nadpis"
  compose.comment.stringValue = "# Markdown\nKomentář"
  let originalContent = panel.contentView
  let originalFrame = panel.frame
  compose.collapseCompact()
  assert(compose.isCompact && panel.frame.width < 300 && panel.frame.height < 100)
  compose.expandCompact()
  assert(!compose.isCompact && panel.contentView === originalContent && panel.frame == originalFrame)
  assert(
    compose.titleField.stringValue == "Rozepsaný nadpis" && compose.comment.stringValue == "# Markdown\nKomentář"
      && compose.draft.topic == topic)
  for i in 0..<6 {
    let name = "extra-\(i).png"
    try Data([1]).write(to: deleteRoot.appendingPathComponent(name))
    let added = compose.appendCapturedImage(name)
    assert(added)
  }
  assert(
    compose.draft.images.count == 6 && compose.titleField.stringValue == "Rozepsaný nadpis"
      && compose.comment.stringValue == "# Markdown\nKomentář")
  assert(!compose.appendCapturedImage("extra-0.png"))
  func backgroundLuminance(_ name: NSAppearance.Name) -> CGFloat {
    let view = AdaptiveInputBackground(frame: NSRect(x: 0, y: 0, width: 120, height: 34))
    view.appearance = NSAppearance(named: name)
    let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.cacheDisplay(in: view.bounds, to: rep)
    let color = rep.colorAt(x: 60, y: 16)!.usingColorSpace(.sRGB)!
    return 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
  }
  let light = backgroundLuminance(.aqua)
  let dark = backgroundLuminance(.darkAqua)
  assert(light > 0.7 && dark < 0.4)
  func iconMaximumLuminance(_ name: NSAppearance.Name) -> CGFloat {
    let button = AnnotationToolButton(frame: NSRect(x: 0, y: 0, width: 34, height: 28))
    button.appearance = NSAppearance(named: name)
    button.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
    button.state = .off
    let rep = button.bitmapImageRepForCachingDisplay(in: button.bounds)!
    button.cacheDisplay(in: button.bounds, to: rep)
    var brightest: CGFloat = 0
    for x in Int(Double(rep.pixelsWide) * 0.3)..<Int(Double(rep.pixelsWide) * 0.7) {
      for y in Int(Double(rep.pixelsHigh) * 0.3)..<Int(Double(rep.pixelsHigh) * 0.7) {
        let c = rep.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
        brightest = max(brightest, 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent)
      }
    }
    return brightest
  }
  assert(iconMaximumLuminance(.darkAqua) > 0.6)
  print(
    "PASS: light/dark input rendering, compact/expand state preservation, adding screenshots to open session and unlimited screenshots"
  )
}

func imageNoteRemovalTests(loadedMany: Draft, manyRoot: URL) {
  let removeNote = NSButton()
  removeNote.tag = 0
  let noteComposer = Composer(draft: loadedMany, root: manyRoot)
  noteComposer.removeImage(removeNote)
  assert(noteComposer.draft.imageNotes?["image-0.png"] == nil && noteComposer.draft.images.count == 11)
  print(
    "PASS: 12 screenshots, per-image notes, draft remapping, custom template roundtrip, literal tokens and mixed legacy/new sessions"
  )
}
