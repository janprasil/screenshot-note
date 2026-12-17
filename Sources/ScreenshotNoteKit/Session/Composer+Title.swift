import AppKit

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
      let choice = ask(
        LF("Relace „%@“ už existuje", match.title),
        L("Přidat aktuální snímky k této relaci? Jinak zadej jiný název.") + "\n" + sessionPlace(match),
        buttons: [L("Přidat k relaci"), L("Zadat jiný název")], onTop: true)
      if choice == 0,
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
      ask(
        LF("Relace „%@“ už existuje", match.title), L("Zadej jiný název relace.") + "\n" + sessionPlace(match),
        buttons: [L("OK")], onTop: true)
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
    var info =
      fresh.isEmpty
      ? L("Můžeš přejmenovat vybranou relaci. Novou relaci nejde založit, žádný nový snímek tu není.")
      : L("Můžeš přejmenovat vybranou relaci, nebo s tímto názvem založit novou relaci jen s novými snímky.")
    // Úpravy snímků původní relace se při založení nové zahodí; uživatel to musí vědět předem.
    let edited = fresh.isEmpty ? [] : editedCopies(copies)
    if !edited.isEmpty {
      info +=
        "\n\n" + LF("Neuložené úpravy %ld snímků vybrané relace se při založení nové relace zahodí.", edited.count)
    }
    childEditorOpen = true
    let choice = ask(
      L("Změnit název vybrané relace?"), info,
      buttons: [L("Přejmenovat relaci")] + (fresh.isEmpty ? [] : [L("Vytvořit novou relaci")]) + [L("Zrušit")],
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

}
