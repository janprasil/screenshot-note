import AppKit

extension Composer {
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

}
