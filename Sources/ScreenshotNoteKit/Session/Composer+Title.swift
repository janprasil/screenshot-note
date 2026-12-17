import AppKit

// MARK: Session title and opening the folder
extension Composer {
  /// Saved sessions of the current folder by title, newest first.
  var sessionsByTitle: [PreviousSession] { previousChoices.sorted { $0.modified > $1.modified } }
  /// Another saved session with the same title in the same target directory (the one selected now does not count).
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
  /// The selected saved session as listed in the picker.
  var loadedSession: PreviousSession? {
    draft.previous.flatMap { target in previousChoices.first { $0.target.id == target.id } }
  }
  /// Taken-over screenshots with unsaved edits (content, annotations or note differ from the session).
  func editedCopies(_ copies: Set<String>) -> [String] {
    let origins = draft.imageOrigins
    let session = loadedSession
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
    // In a shared MD file the part number tells sessions apart.
    let shared = previousChoices.filter { $0.target.path == session.target.path }.count > 1
    return [
      session.place, URL(fileURLWithPath: session.target.path).lastPathComponent,
      shared ? LF("common.section", session.section) : nil,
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
    // An exact match as the only suggestion adds nothing.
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
      // The dialog only after the text edit finishes, not inside the field's callback.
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
    // Leaving the field (not a programmatic state save or our own dialog) checks whether a session with the title exists.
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

  /// The title matches another saved session. A new session may be added to it, a rename must pick another title. False stops the save.
  @discardableResult func confirmUniqueTitle(_ chosen: PreviousSession? = nil) -> Bool {
    guard !resolvingTitle else { return true }
    var typed = titleField.stringValue
    if draft.previous != nil {
      // Saved session: check only when the title changes; an empty title writes the default.
      if typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { typed = DefaultTitle.resolve(draft.topic) }
      if sessionTitleKey(typed) == sessionTitleKey(loadedSession?.title ?? "") { return true }
    }
    guard let match = chosen ?? existingSession(titled: typed) else { return true }
    resolvingTitle = true
    defer { resolvingTitle = false }
    titleSuggestions.hide()
    childEditorOpen = true
    defer { childEditorClosed() }
    if draft.previous == nil {
      // One dialog: add to the session, or enter another title (then just focus the field).
      let choice = ask(
        LF("session.title.sessionAlreadyExists", match.title),
        L("session.title.addCurrentScreenshotsSession") + "\n" + sessionPlace(match),
        buttons: [L("session.title.addSession"), L("session.title.enterAnotherName")], onTop: true)
      if choice == 0,
        let index = previousChoices.firstIndex(where: { $0.target.id == match.target.id })
      {
        // By ID; the popup merges identical labels.
        sessionPicker.selectItem(at: index + 1)
        applyPreviousSession(index + 1)
        window.makeKeyAndOrderFront(nil)
        return false
      }
    } else {
      // Renaming to another session's title: a single dialog with an explanation.
      ask(
        LF("session.title.sessionAlreadyExists", match.title),
        L("session.title.enterDifferentSessionName") + "\n" + sessionPlace(match),
        buttons: [L("session.title.ok")], onTop: true)
    }
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(titleField)
    titleField.currentEditor()?.selectAll(nil)
    return false
  }

  /// First title edit of the selected session: rename it, or start a new session from the new screenshots.
  func askRenameOrNew(_ target: PreviousSessionTarget) {
    let typed = titleField.stringValue
    let caret = titleField.currentEditor()?.selectedRange
    let original = draft.title ?? ""
    let copies = copiedFromSession
    let fresh = draft.images.filter { !copies.contains($0) }
    var info =
      fresh.isEmpty
      ? L("session.title.renameSelectedSessionNew")
      : L("session.title.renameSelectedSessionCreate")
    // Edits to the original session's screenshots are discarded when a new one starts; the user must know beforehand.
    let edited = fresh.isEmpty ? [] : editedCopies(copies)
    if !edited.isEmpty {
      info +=
        "\n\n" + LF("session.title.unsavedEditsScreenshotsSelected", edited.count)
    }
    childEditorOpen = true
    let choice = ask(
      L("session.title.changeNameSelectedSession"), info,
      buttons: [L("session.title.renameSession")] + (fresh.isEmpty ? [] : [L("session.title.createNewSession")]) + [
        L("common.cancel")
      ],
      escape: true, onTop: true)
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
    case 0:
      renameAllowed.insert(target.id)
      restoreCaret(typed)
    case 1 where !fresh.isEmpty:
      startNewSessionWithFreshImages(title: typed, copies: copies)
      restoreCaret(typed)
      updateTitleSuggestions()
    default: restoreCaret(original)
    }
  }
  /// Screenshots taken over from saved sessions; those taken in the window are not among them.
  var copiedFromSession: Set<String> {
    let origins = draft.imageOrigins
    return Set(draft.images.filter { origins[$0] != nil })
  }
  /// A new session with only the screenshots taken now; the saved session's taken-over screenshots leave.
  func startNewSessionWithFreshImages(title: String, copies: Set<String>) {
    guard let target = draft.previous else { return }
    // The origins are read before switching; an older draft derives them from the selected session.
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
    // The abandoned session does not remember the title typed for the new one.
    draft.title = title
    titleField.stringValue = title
    selectionText["new"] = nil
    selectionText[target.cacheKey] = nil
    reloadThumbnails()
  }

}
