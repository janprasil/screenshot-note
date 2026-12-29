import AppKit

extension Composer {
  func refreshPreviousSessions() {
    do {
      let topic = draft.topic ?? Topics.defaultTopic
      previousChoices = try previousSessions(for: topic)
      sessionPicker.toolTip = L("session.previous.addSavedSessionCreate")
    } catch {
      previousChoices = []
      sessionPicker.toolTip = error.localizedDescription
    }
    sessionPicker.removeAllItems()
    sessionPicker.addItem(withTitle: L("common.newSession"))
    sessionPicker.addItems(withTitles: previousChoices.map { $0.display })
    restorePreviousSelection()
    updatePreviousAvailability()
  }
  func updatePreviousAvailability() {
    sessionLink.title =
      loadedSession?.title ?? draft.remote?.title ?? L("common.newSession")
    sessionLink.toolTip = sessionLink.title
    // The cloud deleted this session after the plan ended: say that saving stays on this Mac.
    if SessionIndex.shared.isRetained(draft.previous) {
      sessionLink.title += " · " + L("session.previous.localOnly")
      sessionLink.toolTip = L("session.previous.keptLocallyAfterPlan")
    }
    // A session from a temporary folder (link from the web) stays its own session; no other one on the Mac can be picked.
    sessionLink.isEnabled = draft.topic?.savesLocally != false && draft.remote == nil
    topicLink.isEnabled = draft.previous == nil
    topicLink.needsDisplay = true
    subfolderLink.isEnabled = draft.previous == nil
    subfolderLink.needsDisplay = true
    topicLink.toolTip =
      draft.previous == nil
      ? draft.topic.map { $0.displayName + ($0.detail.isEmpty ? "" : "\n" + $0.detail) }
      : L("session.previous.savedSessionsConfigurationCannot")
    copyLinkButton.isHidden = shareableSessionID() == nil
    refreshOpenIn()
    layoutContextRow()
  }
  @objc func chooseConfiguration() {
    guard draft.previous == nil else { return }
    childEditorOpen = true
    defer { childEditorClosed() }
    snapshotFields()
    let choices = Topics.all
    let picker = SessionChoiceDialog()
    picker.offersNewFolder = true
    let index = picker.run(
      title: L("common.chooseConfiguration"),
      choices: choices.map { SessionChoice(title: $0.displayName, detail: $0.choiceDetail) },
      current: choices.firstIndex { $0.id == draft.topic?.id } ?? 0)
    if var chosen = picker.wantsNewFolder ? TopicSettings().createFolder() : index.map({ choices[$0] }) {
      // A cloud folder without a local directory: pick a directory first, otherwise the folder does not change.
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
  func switchToNewSession() {
    snapshotFields()
    if let target = draft.previous { selectionText[target.cacheKey] = (draft.title ?? "", draft.comment) }
    draft.previous = nil
    updateDeleteButton()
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
  /// Index 0 is a new session, the others match `previousChoices`.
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
        // This session's screenshot is already in the draft (by origin, not content): it is used, edits included.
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
        // The video stays with the item even after the poster is edited.
        try importAssetVideo(assets: assets, image: image, to: target)
      }
    } catch {
      for name in importedNames { removeAnnotatedImage(root.appendingPathComponent(name)) }
      showError(error.localizedDescription)
      restorePreviousSelection()
      return
    }
    // The session's screenshots in its order at the start (the cloud expects the originals first), the others after them.
    draft.images = sessionOrder + fresh.filter { !reused.contains($0) }
    draft.imageNotes = notes
    draft.contexts = contexts.isEmpty ? nil : contexts
    var target = chosen.target
    target.imported = imported
    draft.previous = target
    updateDeleteButton()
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
}
