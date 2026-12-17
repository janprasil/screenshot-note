import AppKit

extension Composer {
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
}
