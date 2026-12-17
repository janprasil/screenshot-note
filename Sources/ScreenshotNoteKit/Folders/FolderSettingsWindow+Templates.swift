import AppKit

extension TopicSettings {
  @objc func showDefaultsMenu(_ sender: NSButton) {
    let menu = NSMenu()
    menu.autoenablesItems = false
    for (title, symbol, action) in [
      (L("Výchozí název…"), "textformat", #selector(editGlobalDefaultTitle)),
      (L("Výchozí šablony…"), "doc.on.doc", #selector(editDefaults)),
    ] {
      let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
      item.target = self
      item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
      menu.addItem(item)
    }
    // Nadřazená složka cloudu: nastavená = nové cloudové složky se mapují samy, jinak se appka ptá.
    menu.addItem(.separator())
    let root = NSMenuItem(title: L("Nadřazená složka cloudu…"), action: #selector(chooseCloudRoot), keyEquivalent: "")
    root.target = self
    root.image = NSImage(systemSymbolName: "externaldrive.badge.icloud", accessibilityDescription: nil)
    root.toolTip = L("Nové cloudové složky dostanou podsložku tady.")
    menu.addItem(root)
    if let current = FolderDialogs.cloudRoot {
      let path = NSMenuItem(
        title: (current.path as NSString).abbreviatingWithTildeInPath, action: nil, keyEquivalent: "")
      path.isEnabled = false
      path.indentationLevel = 1
      menu.addItem(path)
      let reset = NSMenuItem(
        title: L("Ptát se na složku u nové cloudové složky"), action: #selector(resetCloudRoot), keyEquivalent: "")
      reset.target = self
      reset.indentationLevel = 1
      menu.addItem(reset)
    } else {
      let none = NSMenuItem(title: L("Nenastaveno, u nové cloudové složky se zeptám."), action: nil, keyEquivalent: "")
      none.isEnabled = false
      none.indentationLevel = 1
      menu.addItem(none)
    }
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
  }
  /// Výchozí šablony pro nové složky; s účtem se ukládají na server.
  @objc func editDefaults() {
    var values = [
      defaults.effectiveSession, defaults.effectiveFile, defaults.comment ?? defaultCommentTemplate,
      defaults.image ?? defaultImageTemplate,
    ]
    var selected = 0
    // Šablona souboru (společný Markdown) je zatím schovaná; její hodnota se ukládá beze změny.
    let shown = [0, 3, 2]
    let titles = [
      (L("Šablona relace"), sessionTemplateHint), (L("Šablona souboru"), fileTemplateHint),
      (L("Komentář"), commentTemplateHint), (L("Obrázek"), imageTemplateHint),
    ]
    while let edited = MarkdownEditor().run(
      title: L("Výchozí šablony"), tabs: shown.map { (titles[$0].0, values[$0], titles[$0].1) }, selected: selected,
      apply: L("Uložit"))
    {
      for (position, index) in shown.enumerated() { values[index] = edited[position] }
      guard TemplateDefaults.valid(session: values[0], file: values[1]) else {
        selected = 0
        showError(
          L("Šablona relace musí obsahovat {title}, {screenshots} a {text}; šablona souboru {sessions} právě jednou."))
        continue
      }
      guard validTagLines(values[0]) else {
        selected = 0
        showError(tagLineProblem)
        continue
      }
      if let problem = itemTemplateProblem(values[2], values[3]) {
        selected = shown.firstIndex(of: problem.0) ?? 0
        showError(problem.1)
        continue
      }
      let chosen = values
      Task { @MainActor in
        do {
          try await self.defaults.save(session: chosen[0], file: chosen[1], comment: chosen[2], image: chosen[3])
          self.showStatus(L("Výchozí šablony byly uloženy."))
        } catch { showError(error.localizedDescription) }
      }
      break
    }
    window.makeKeyAndOrderFront(nil)
  }
  /// Chyba šablon položek pro editor: index záložky (komentář 2, obrázek 3) a text.
  private func itemTemplateProblem(_ comment: String, _ image: String) -> (Int, String)? {
    if !checkItemTemplate("comment", comment).valid {
      return (2, LF("Šablona komentáře musí mít 1–%ld znaků.", itemTemplateMaxLength))
    }
    if !checkItemTemplate("image", image).valid { return (3, L("Šablona obrázku musí obsahovat {image}.")) }
    return nil
  }
  /// Potvrzení změny šablony u existujících relací složky.
  func confirmTemplateChange(
    _ original: Topic, template: String?, file: String?, comment: String? = nil, image: String? = nil
  ) -> Bool {
    guard
      (original.markdownTemplate ?? defaultMarkdownTemplate) != (template ?? defaultMarkdownTemplate)
        || (original.combinedTemplate ?? defaultCombinedTemplate) != (file ?? defaultCombinedTemplate)
        || original.commentTemplate != comment || original.imageTemplate != image
    else { return true }
    let count = indexedSessionCount(original)
    guard count > 0, !isExportingDesign else { return true }
    return ask(
      LP(
        count, "Šablona se použije na %ld relaci ve složce %@.",
        "Šablona se použije na všechny %ld relace ve složce %@.",
        "Šablona se použije na všech %ld relací ve složce %@.",
        count, original.name), buttons: [L("Použít"), L("Zrušit")]) == 0
  }
  @objc func editTemplate() {
    let sessionError = L("Šablona musí obsahovat {title}, {screenshots} a {text}.")
    func validSession(_ value: String) -> Bool {
      ["{title}", "{screenshots}", "{text}"].allSatisfy { value.contains($0) }
    }
    // Záložky: relace, soubor (jen společný soubor), obrázek a komentář (stejně jako na webu).
    let combined = mode.indexOfSelectedItem == 1
    let offset = combined ? 1 : 0
    var values =
      [template] + (combined ? [fileTemplate ?? defaultCombinedTemplate] : []) + [
        imageTemplate ?? defaultImageTemplate, commentTemplate ?? defaultCommentTemplate,
      ]
    var selected = 0
    var tabs = [(L("Šablona relace"), values[0], sessionTemplateHint)]
    if combined { tabs.append((L("Šablona souboru"), values[1], fileTemplateHint)) }
    tabs += [
      (L("Obrázek"), values[1 + offset], imageTemplateHint), (L("Komentář"), values[2 + offset], commentTemplateHint),
    ]
    while let edited = MarkdownEditor().run(
      title: L("Šablona Markdownu"), tabs: tabs.enumerated().map { ($0.element.0, values[$0.offset], $0.element.2) },
      selected: selected, apply: L("Použít šablonu"))
    {
      values = edited
      if !validSession(values[0]) {
        selected = 0
        showError(sessionError)
        continue
      }
      if !validTagLines(values[0]) {
        selected = 0
        showError(tagLineProblem)
        continue
      }
      if combined, !validCombinedTemplate(values[1]) {
        selected = 1
        showError(L("Šablona souboru musí obsahovat {sessions} právě jednou."))
        continue
      }
      if let problem = itemTemplateProblem(values[2 + offset], values[1 + offset]) {
        selected = (problem.0 == 2 ? 2 : 1) + offset
        showError(problem.1)
        continue
      }
      template = values[0]
      if combined { fileTemplate = values[1] == defaultCombinedTemplate ? nil : values[1] }
      imageTemplate = values[1 + offset] == defaultImageTemplate ? nil : values[1 + offset]
      commentTemplate = values[2 + offset] == defaultCommentTemplate ? nil : values[2 + offset]
      break
    }
    window.makeKeyAndOrderFront(nil)
  }
}
