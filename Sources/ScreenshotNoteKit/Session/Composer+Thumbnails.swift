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
      button.toolTip = L("session.thumbnails.clickEnlargeAnnotate")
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
      // A click on the card opens the annotation and note editor; hover only outlines the card.
      button.setAccessibilityLabel(LF("session.thumbnails.screenshotAnnotationsNote", i + 1))
      let remove = styledButton(
        "", symbol: "xmark", role: .quiet, frame: NSRect(x: CGFloat(i) * 238 + 192, y: 194, width: 24, height: 24),
        target: self, action: #selector(removeImage(_:)))
      remove.tag = i
      remove.toolTip = L("session.thumbnails.removeScreenshotSession")
      thumbnails.addSubview(remove)
      let video = videoSidecars(root.appendingPathComponent(image))
      let info = fm.fileExists(atPath: video[0].path) ? readVideoInfo(video[1]) : nil
      // With a video the context badge gets less room; playback always has 84 points. An element sidecar without
      // page context (the capture failed) gets the badge too: its menu is the only way to remove the sidecar.
      let context =
        draft.contexts?[image] != nil
          || fm.fileExists(atPath: videoElementsSidecar(root.appendingPathComponent(image)).path)
        ? contextBadge(image, index: i, maxWidth: info == nil ? 180 : 92) : nil
      if let context { thumbnails.addSubview(context) }
      if let info {
        let x = CGFloat(i) * 238 + 8 + (context.map { $0.frame.width + 6 } ?? 0)
        let badge = styledButton(
          videoDuration(info.durationMs), symbol: "play.rectangle", frame: NSRect(x: x, y: 194, width: 84, height: 24),
          target: self, action: #selector(playVideo(_:)))
        badge.tag = i
        badge.toolTip = LF("session.thumbnails.videoPlay", videoDuration(info.durationMs))
        badge.setAccessibilityLabel(badge.toolTip)
        thumbnails.addSubview(badge)
      }
    }
    if draft.images.isEmpty {
      thumbnails.addSubview(
        label(
          L("session.thumbnails.noImageAddRegion"), NSRect(x: 8, y: 102, width: 720, height: 24)))
    }
    laterButton.isEnabled = true
    saveButton.isEnabled = !draft.images.isEmpty
    addShotButton.isEnabled = true
    updatePreviousAvailability()
    updateShotArrows()
    // Called after every change of the images, edits included.
    draft.prepareImageText(root: root)
  }
  /// Arrows only when the screenshots do not fit; the left one is off at the start, the right one at the end.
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
  /// Scrolls by as many whole screenshots as fit in the window, with a short animation.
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
  /// A removed screenshot from Photos releases its item's fingerprint when nothing of the item is left in the draft (video parts).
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
    // The title from a Shortcuts action only into an empty field: the text in the field decides, not the last saved draft.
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
  @objc func playVideo(_ sender: NSButton) {
    guard draft.images.indices.contains(sender.tag) else { return }
    let poster = root.appendingPathComponent(draft.images[sender.tag])
    let video = videoSidecars(poster)
    // The system player would show the MP4 without its annotation layer.
    var layer: VideoLayer?
    do { layer = try VideoLayer(poster: poster) } catch { showError(error.localizedDescription) }
    guard let layer, let info = readVideoInfo(video[1]) else {
      NSWorkspace.shared.open(video[0])
      return
    }
    childEditorOpen = true
    defer { childEditorClosed() }
    AnnotatedVideoDialog().run(poster: poster, layer: layer, info: info)
    window.makeKeyAndOrderFront(nil)
  }
  /// Context badge: just "Context", error counts in the tooltip, a click opens a menu with removal.
  private func contextBadge(_ image: String, index: Int, maxWidth: CGFloat = 188) -> AppButton {
    if contextSummaries[image] == nil {
      contextSummaries[image] =
        (try? boundedData(
          root.appendingPathComponent(image).appendingPathExtension("context.json"), max: maxContextBytes)).flatMap(
          ContextSummary.init)
    }
    let summary = contextSummaries[image] ?? nil
    let title = L("common.context")
    let width = min(
      maxWidth,
      (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]).width + 39)
    let badge = styledButton(
      title, symbol: "ladybug", frame: NSRect(x: CGFloat(index) * 238 + 8, y: 194, width: width, height: 24),
      target: self, action: #selector(showContextMenu(_:)))
    badge.tag = index
    badge.toolTip =
      summary?.mac.map { L("common.context") + ": " + $0 }
      ?? L("common.browserContext") + (summary.map { ": " + $0.counts } ?? "")
    badge.setAccessibilityLabel(badge.toolTip)
    return badge
  }
  @objc func showContextMenu(_ sender: NSButton) {
    guard draft.images.indices.contains(sender.tag) else { return }
    let menu = NSMenu()
    menu.autoenablesItems = false
    if let summary = contextSummaries[draft.images[sender.tag]] ?? nil {
      let info = NSMenuItem(
        title: summary.mac ?? (summary.url.isEmpty ? L("common.browserContext") : summary.url), action: nil,
        keyEquivalent: "")
      info.isEnabled = false
      if summary.mac == nil { info.toolTip = summary.counts }
      menu.addItem(info)
      menu.addItem(.separator())
    }
    let remove = NSMenuItem(
      title: L("session.thumbnails.removeContext"), action: #selector(removeContext(_:)), keyEquivalent: "")
    remove.target = self
    remove.tag = sender.tag
    remove.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
    menu.addItem(remove)
    menu.popUp(below: sender)
  }
  @objc func removeContext(_ sender: NSMenuItem) {
    guard draft.images.indices.contains(sender.tag) else { return }
    removeImageContext(draft.images[sender.tag])
  }
  /// Deletes the context files in the working folder; for a reopened session finish deletes them from assets/ too.
  func removeImageContext(_ image: String) {
    if !dropImageContext(image) { showError(L("session.thumbnails.contextNotRemoved")) }
    reloadThumbnails()
  }
  /// false when the element sidecar could not be deleted: it would still go out (export, upload), so the context stays.
  @discardableResult func dropImageContext(_ image: String) -> Bool {
    // Without the track the annotation layer has everything in its picture and no page data in its JSON.
    let poster = root.appendingPathComponent(image)
    if !bestEffort(
      "video layer without page data",
      {
        try VideoLayerFiles.read(poster: poster)?.outgoing(poster, pageData: false, names: false, track: false)
          .write(to: videoLayer(poster))
      })
    {
      return false
    }
    // The element sidecar of a video carries page selectors and texts; it goes with the context.
    let elements = videoElementsSidecar(root.appendingPathComponent(image))
    if fm.fileExists(atPath: elements.path),
      !bestEffort("element sidecar removal", { try fm.removeItem(at: elements) })
    {
      return false
    }
    // For an image from a saved session the draft remembers the original name, so the export deletes the files in assets/ too.
    if let original = draft.previous?.imported[image], draft.removedContexts?.contains(original) != true {
      draft.removedContexts = (draft.removedContexts ?? []) + [original]
    }
    draft.contexts?.removeValue(forKey: image)
    if draft.contexts?.isEmpty == true { draft.contexts = nil }
    contextSummaries[image] = nil
    for url in contextSidecars(root.appendingPathComponent(image)) { try? fm.removeItem(at: url) }
    return true
  }
  @objc func edit(_ sender: NSButton) {
    guard draft.images.indices.contains(sender.tag) else { return }
    let name = draft.images[sender.tag]
    childEditorOpen = true
    defer { childEditorClosed() }
    let editor = AnnotationEditor()
    // The editor also shows the screenshot note on the right; a changed note is saved together with the annotations.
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
