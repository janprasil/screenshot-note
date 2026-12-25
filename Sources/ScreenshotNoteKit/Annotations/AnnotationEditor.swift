import AppKit

// Explicit modal support is required by the editor's modal event loop.
final class ModalColorWell: NSColorWell {
  override func activate(_ exclusive: Bool) {
    let panel = NSColorPanel.shared
    panel.worksWhenModal = true
    prepareScreenshotPanel(panel)
    super.activate(exclusive)
    panel.orderFrontRegardless()
  }
}
final class AnnotationToolButton: NSButton {
  // Hover: lighter background and a thin border; the active tool stays purple.
  private var hovered = false
  private var hoverArea: NSTrackingArea?
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let area = hoverArea { removeTrackingArea(area) }
    let area = NSTrackingArea(
      rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
    addTrackingArea(area)
    hoverArea = area
  }
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    if newWindow == nil, let area = hoverArea {
      removeTrackingArea(area)
      hoverArea = nil
      hovered = false
    }
  }
  override func mouseEntered(with event: NSEvent) {
    hovered = true
    needsDisplay = true
  }
  override func mouseExited(with event: NSEvent) {
    hovered = false
    needsDisplay = true
  }
  override func resetCursorRects() {
    super.resetCursorRects()
    if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
  }
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }
  /// Caption next to the icon; nil = icon only.
  var caption: String? { didSet { needsDisplay = true } }
  static let captionFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
  /// Width of a button with a caption: margin, icon, gap, text, margin.
  static func labeledWidth(_ text: String) -> CGFloat {
    ceil(10 + 18 + 6 + (text as NSString).size(withAttributes: [.font: captionFont]).width + 12)
  }
  override func draw(_ dirtyRect: NSRect) {
    let active = state == .on
    let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
    (active
      ? AppPalette.action.withAlphaComponent(hovered ? 0.88 : 1)
      : (hovered ? AppPalette.accent.withAlphaComponent(0.16) : AppPalette.raised)).setFill()
    path.fill()
    if hovered && !active {
      AppPalette.accent.withAlphaComponent(0.45).setStroke()
      path.lineWidth = 1
      path.stroke()
    }
    let color = active ? NSColor.white : NSColor.labelColor
    if let caption {
      drawAdaptiveSymbol(image, in: NSRect(x: 10, y: bounds.midY - 9, width: 18, height: 18), color: color)
      let attributes: [NSAttributedString.Key: Any] = [.font: Self.captionFont, .foregroundColor: color]
      let size = (caption as NSString).size(withAttributes: attributes)
      (caption as NSString).draw(at: NSPoint(x: 34, y: bounds.midY - size.height / 2), withAttributes: attributes)
      return
    }
    let glyph = NSRect(x: bounds.midX - 10, y: bounds.midY - 10, width: 20, height: 20)
    drawAdaptiveSymbol(image, in: glyph, color: color)
  }
}
// 131 = bottom bar 65 + header 62 + gap 4; the image must not reach into the header.
func annotationWindowSize(image: NSSize, available: NSSize) -> NSSize {
  let maxW = max(400, available.width - 60)
  let maxH = max(300, available.height - 85)
  let factor = min(1, (maxW - 32) / image.width, (maxH - 131) / image.height)
  return NSSize(
    width: min(maxW, max(740, image.width * factor + 32)), height: min(maxH, max(340, image.height * factor + 131)))
}

final class AnnotationEditor: ModalDialog {
  var canvas: DrawingView!
  var accepted = false
  /// Note panel for the screenshot on the right (~20 % of the width); `noteResult` is the new value, nil = unchanged.
  private var noteView: NSTextView?
  private var initialNote = ""
  private(set) var noteResult: String?
  var baseData = Data()
  var workingURL: URL?
  var initialMarks: Data?
  var initialCrop: NSRect?
  /// The last save of a video ended in the middle; the item is saved again even without a change.
  var interrupted = false
  var tools: [Tool] = [.select, .pen, .arrow, .ellipse, .rectangle, .text, .crop]
  var toolButtons: [NSButton] = []
  /// Short tool captions and the divider after them; `layoutToolbar` lays out the bar.
  var toolLabels: [String] = []
  var toolDivider: NSView?
  var onValuePickerPresented: ((NSWindow, [NSButton]) -> Void)?
  /// Video item: annotations are drawn over the player and saved as a layer, the MP4 does not change (ADR 0009).
  var isVideo = false
  var videoPlayer: VideoAnnotationPlayer?
  private var underView: VideoLayerView?
  /// Clicks of the recording; nil = the video has none and no switch.
  var clicks: [VideoAnnotations.Click]?
  var showsClicks = false
  private var initialShowsClicks = false
  private var ringsView: VideoLayerView?
  var saving = false
  let saveProgress = NSProgressIndicator()
  let colors = ModalColorWell()
  var width: NSButton!
  var fill: NSButton?
  private(set) var fillWarning: NSView?
  var size: NSButton!
  var textControls: [NSView] = []
  var styleButtons: [NSButton] = []
  func icon(_ symbol: String, _ help: String, _ action: Selector, _ frame: NSRect) -> NSButton {
    let b = AnnotationToolButton(
      image: NSImage(systemSymbolName: symbol, accessibilityDescription: help) ?? NSImage(), target: self,
      action: action)
    b.frame = frame
    b.toolTip = help
    b.bezelStyle = .texturedRounded
    b.autoresizingMask = [.minYMargin]
    window.contentView!.addSubview(b)
    return b
  }
  /// `caption` is the image caption; numbers of new Element annotations continue its lines.
  func run(url: URL, caption: String = "", note: Bool = false) -> Bool {
    workingURL = url
    initialNote = caption
    do { baseData = try Data(contentsOf: url) } catch { return false }
    var document: AnnotationDocument?
    if FileManager.default.fileExists(atPath: annotationSidecar(url).path) {
      do {
        document = try JSONDecoder().decode(AnnotationDocument.self, from: Data(contentsOf: annotationSidecar(url)))
        baseData = document!.base
      } catch {
        showError(L("annotations.unableLoadEditableAnnotations") + error.localizedDescription)
        return false
      }
    }
    guard let image = NSImage(data: baseData) else { return false }
    if let rep = image.representations.first { image.size = NSSize(width: rep.pixelsWide, height: rep.pixelsHigh) }
    let video = videoSidecars(url)
    let info = fm.fileExists(atPath: video[0].path) ? readVideoInfo(video[1]) : nil
    isVideo = info != nil
    // Without an annotation document the current video is the base; a parked original would delete the burned-in annotations.
    if isVideo, document == nil { try? fm.removeItem(at: videoOriginals(url)) }
    interrupted = isVideo && isVideoSaveInterrupted(url)
    // Annotations of a reopened session: they stay under the new ones.
    var under: VideoLayerFiles?
    if isVideo {
      do {
        under = try VideoLayerFiles.under(url)
        clicks = try videoClicks(url)
        showsClicks = try shownVideoClicks(url) != nil
      } catch {
        showError(L("annotations.unableLoadEditableAnnotations") + error.localizedDescription)
        return false
      }
    }
    // Video is not cropped; an older poster crop is not used for video.
    if isVideo { document?.crop = NSRect(origin: .zero, size: image.size) }
    let screen =
      NSApp.keyWindow?.screen?.visibleFrame ?? capturePresentationScreen?.visibleFrame ?? NSScreen.main?.visibleFrame
      ?? NSRect(x: 0, y: 0, width: 1200, height: 850)
    let dimensions = annotationWindowSize(image: document?.crop.size ?? image.size, available: screen.size)
    // With a note the window grows by a panel on the right; the image gets about 80 % of the width.
    let notePanel: CGFloat = note ? min(320, max(240, round(dimensions.width * 0.25))) : 0
    // The panel needs height for the note and the comment list.
    let w = min(dimensions.width + notePanel, screen.width - 40)
    let h = note ? min(max(dimensions.height, 540), screen.height - 40) : dimensions.height
    makeWindow(width: w, height: h, style: .resizable)
    window.title = isVideo ? L("annotations.editVideo") : L("annotations.editScreenshot")
    window.minSize = NSSize(width: min(max(740, notePanel + 460), w), height: min(note ? 540 : 340, h))
    _ = installDesignRoot(window, headerHeight: 62, showClose: false)
    var labels = [
      L("annotations.select"), L("annotations.draw"), L("annotations.arrow"), L("annotations.ellipse"),
      L("annotations.rectangle"), L("annotations.text"), L("annotations.crop"),
    ]
    var symbols = ["cursorarrow", "pencil.tip", "arrow.up.right", "circle", "rectangle", "textformat", "crop"]
    var helps = [
      L("annotations.selectDragMoveDouble"), L("annotations.drawTooltip"),
      L("annotations.arrow"), L("annotations.circleEllipse"), L("annotations.rectangle"),
      L("annotations.typeDirectlyImage"),
      L("annotations.cropDragSelectArea"),
    ]
    // Video is not cropped; annotations apply to the whole recording.
    if isVideo {
      tools.removeAll { $0 == .crop }
      symbols.removeLast()
      helps.removeLast()
      labels.removeLast()
    }
    // The Element tool only for an image with an element map from the browser.
    let elements = elementTargets(
      mapElements(contextFile: contextSidecars(url)[0], imageSize: image.size), imageHeight: image.size.height)
    // Video: elements over time from the sidecar (ADR 0007); without it the video works as before.
    let videoElements = isVideo ? VideoElementSidecar.load(poster: url) : nil
    if !elements.isEmpty || videoElements != nil {
      tools.append(.element)
      symbols.append("cursorarrow.and.square.on.square.dashed")
      helps.append(L("annotations.pageElementClickSelect"))
      labels.append(L("annotations.element"))
    }
    toolLabels = labels
    let shift = CGFloat(tools.count - 7) * 44
    _ = icon(
      "arrow.counterclockwise", L("annotations.undoLastEdit"), #selector(undoMark),
      NSRect(x: 16, y: h - 48, width: 36, height: 34))
    for x in [CGFloat(64), 390 + shift] {
      let divider = DesignDivider(NSRect(x: x, y: h - 43, width: 1, height: 24))
      divider.autoresizingMask = [.minYMargin]
      window.contentView!.addSubview(divider)
      if x > 64 { toolDivider = divider }
    }
    for i in tools.indices {
      let b = icon(
        symbols[i], helps[i], #selector(selectTool(_:)),
        NSRect(x: 78 + CGFloat(i) * 44, y: h - 48, width: 36, height: 34))
      b.tag = i
      b.setButtonType(.toggle)
      toolButtons.append(b)
    }
    colors.frame = NSRect(x: 406 + shift, y: h - 48, width: 38, height: 34)
    colors.toolTip = L("annotations.colorSelectedObjectNew")
    colors.color = .systemRed
    colors.target = self
    colors.action = #selector(changeColor)
    colors.autoresizingMask = [.minYMargin]
    window.contentView!.addSubview(colors)
    width = icon(
      "lineweight", L("annotations.lineWidth"), #selector(widthMenu),
      NSRect(x: 460 + shift, y: h - 48, width: 36, height: 34))
    // In the place of the text styles, which a shape does not have.
    fill = icon(
      "drop.fill", L("annotations.fill"), #selector(toggleFill),
      NSRect(x: 504 + shift, y: h - 48, width: 36, height: 34))
    fill?.setButtonType(.toggle)
    size = icon(
      "textformat.size", L("annotations.textSize"), #selector(sizeMenu),
      NSRect(x: 460 + shift, y: h - 48, width: 36, height: 34))
    textControls.append(size)
    for (i, pair) in [
      ("bold", L("common.bold")), ("italic", L("common.italic")), ("underline", L("annotations.underline")),
    ].enumerated() {
      let b = icon(
        pair.0, pair.1, #selector(changeText(_:)),
        NSRect(x: 504 + shift + CGFloat(i) * 44, y: h - 48, width: 36, height: 34))
      b.setButtonType(.toggle)
      b.tag = i
      styleButtons.append(b)
      textControls.append(b)
    }
    layoutToolbar()
    let close = icon(
      "xmark", L("common.closeWindow"), #selector(cancel), NSRect(x: w - 56, y: h - 48, width: 36, height: 34))
    close.autoresizingMask = [.minXMargin, .minYMargin]
    canvas = DrawingView(
      image: image, frame: NSRect(x: 16, y: 65, width: w - 32 - (note ? notePanel + 12 : 0), height: h - 131))
    canvas.density = annotationDensity(baseData)
    canvas.autoresizingMask = [.width, .height]
    canvas.elementMap = elements
    canvas.videoElements = videoElements
    canvas.firstElementNumber =
      max(highestElementNumber(in: caption), under?.annotations?.annotations.compactMap(\.number).max() ?? 0) + 1
    if let doc = document {
      canvas.marks = doc.marks
      canvas.viewport = doc.crop
    }
    canvas.changed = { [weak self] in self?.sync() }
    window.contentView!.addSubview(canvas)
    if isVideo { addFillWarning() }
    if note {
      addNotePanel(frame: NSRect(x: w - 16 - notePanel, y: 65, width: notePanel, height: h - 131), text: caption)
    }
    if let info {
      // The player shows the clean recording, otherwise earlier annotations would show twice.
      let player = VideoAnnotationPlayer(source: cleanVideo(url), durationMs: info.durationMs)
      player.onTime = { [weak self] ms in
        self?.canvas.videoTime = ms
        self?.underView?.time = ms
        self?.ringsView?.time = ms
      }
      videoPlayer = player
      canvas.drawsImage = false
      window.contentView!.addSubview(player.view, positioned: .below, relativeTo: canvas)
      if let under {
        var layer = VideoLayer(under, poster: url)
        layer.rings = nil
        let view = VideoLayerView(layer)
        window.contentView!.addSubview(view, positioned: .below, relativeTo: canvas)
        underView = view
      }
      var layer = VideoLayer(overlay: nil)
      layer.rings = clicks.flatMap {
        VideoClickRings(VideoAnnotations(video: info.video, annotations: [], clicks: $0))
      }
      // The width left for the timeline.
      var free = w - 420
      if layer.rings != nil {
        let view = VideoLayerView(layer)
        view.setAccessibilityElement(false)
        view.isHidden = !showsClicks
        window.contentView!.addSubview(view, positioned: .above, relativeTo: canvas)
        ringsView = view
        let button = NSButton(
          checkboxWithTitle: L("annotations.video.showClicks"), target: self, action: #selector(toggleClicks(_:)))
        button.state = showsClicks ? .on : .off
        let width = ceil(button.fittingSize.width)
        button.frame = NSRect(x: w - 232 - width, y: 25, width: width, height: 20)
        button.autoresizingMask = [.minXMargin]
        window.contentView!.addSubview(button)
        free -= width + 4
      }
      canvas.layoutChanged = { [weak self] in self?.layoutPlayer() }
      layoutPlayer()
      player.playButton.frame = NSRect(x: 132, y: 18, width: 36, height: 34)
      window.contentView!.addSubview(player.playButton)
      player.timeline.frame = NSRect(x: 178, y: 24, width: max(40, free), height: 22)
      player.timeline.autoresizingMask = [.width]
      window.contentView!.addSubview(player.timeline)
      saveProgress.style = .spinning
      saveProgress.controlSize = .small
      saveProgress.isDisplayedWhenStopped = false
      saveProgress.frame = NSRect(x: w - 220, y: 27, width: 16, height: 16)
      saveProgress.autoresizingMask = [.minXMargin]
      saveProgress.setAccessibilityLabel(L("annotations.addingAnnotationsVideoEllipsis"))
      window.contentView!.addSubview(saveProgress)
    }
    let cancel = styledButton(
      L("common.cancel"), role: .quiet, frame: NSRect(x: 20, y: 18, width: 100, height: 34), target: self,
      action: #selector(cancel))
    cancel.keyEquivalent = "\u{1b}"
    window.contentView!.addSubview(cancel)
    let apply = styledButton(
      L("annotations.applyChanges"), symbol: "checkmark", role: .primary,
      frame: NSRect(x: w - 190, y: 18, width: 170, height: 34),
      target: self, action: #selector(apply))
    apply.autoresizingMask = [.minXMargin]
    apply.keyEquivalent = "\r"
    window.contentView!.addSubview(apply)
    recordInitialState()
    defer { videoPlayer?.stop() }
    sync()
    presentScreenshotPanel(window)
    window.makeFirstResponder(canvas)
    return runModal(export: "annotations") && accepted
  }
  /// Tools with captions when the bar fits the window width; otherwise icons only, with a tooltip.
  func layoutToolbar() {
    guard let content = window?.contentView, toolButtons.count == toolLabels.count else { return }
    let y = content.bounds.height - 48
    let widths = toolLabels.map { AnnotationToolButton.labeledWidth($0) }
    // After the tools: divider, color, width and three text styles; close on the right.
    let labeled = 78 + widths.reduce(0, +) + CGFloat(widths.count - 1) * 6 + 12 + 250 + 60 <= content.bounds.width
    var x: CGFloat = 78
    for (i, button) in toolButtons.enumerated() {
      let w = labeled ? widths[i] : 36
      (button as? AnnotationToolButton)?.caption = labeled ? toolLabels[i] : nil
      button.frame = NSRect(x: x, y: y, width: w, height: 34)
      x += w + (labeled ? 6 : 8)
    }
    let end = x - (labeled ? 6 : 8) + 12
    toolDivider?.frame.origin.x = end
    colors.frame.origin.x = end + 16
    width?.frame.origin.x = end + 70
    fill?.frame.origin.x = end + 114
    size?.frame.origin.x = end + 70
    for (i, b) in styleButtons.enumerated() { b.frame.origin.x = end + 114 + CGFloat(i) * 44 }
  }
  func windowDidResize(_ notification: Notification) { layoutToolbar() }
  func layoutPlayer() {
    guard let player = videoPlayer, let content = window?.contentView else { return }
    player.view.frame = canvas.convert(canvas.imageRect, to: content)
    underView?.frame = player.view.frame
    ringsView?.frame = player.view.frame
  }
  @objc private func toggleClicks(_ sender: NSButton) {
    showsClicks = sender.state == .on
    ringsView?.isHidden = !showsClicks
  }
  func encodedMarks() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(canvas.marks)
  }
  func recordInitialState() {
    initialMarks = try? encodedMarks()
    initialCrop = canvas.viewport
    initialShowsClicks = showsClicks
  }
  var hasUnsavedChanges: Bool { showsClicks != initialShowsClicks || hasChangedDrawing }
  private var hasChangedDrawing: Bool {
    interrupted || initialMarks != (try? encodedMarks()) || initialCrop != canvas.viewport
  }
  func requestedCloseChoice(confirm: () -> AnnotationCloseChoice) -> AnnotationCloseChoice {
    hasUnsavedChanges || noteChanged ? confirm() : .discard
  }
  var noteChanged: Bool { noteView.map { $0.string != initialNote } ?? false }
  /// Right panel: the screenshot note and annotation comments; the comment field opens in it.
  func addNotePanel(frame: NSRect, text: String) {
    guard let content = window.contentView else { return }
    let panel = AnnotationCommentPanel(frame: frame, note: text)
    panel.autoresizingMask = [.minXMargin, .height]
    panel.canvas = canvas
    canvas.noteHost = panel
    noteView = panel.noteView
    content.addSubview(panel)
    panel.refresh()
  }
  func saveWorkingImage() throws {
    guard hasUnsavedChanges else { return }
    guard let url = workingURL, let data = canvas.png() else {
      throw NSError(
        domain: "ScreenshotNote", code: 6, userInfo: [NSLocalizedDescriptionKey: L("annotations.notSaveAnnotations")])
    }
    let switched = showsClicks != initialShowsClicks
    if switched { try switchVideoClicks(showsClicks ? clicks : nil, poster: url) }
    // The rings are neither in the poster nor in the key frames.
    guard hasChangedDrawing else { return }
    do { try saveDrawing(data, to: url) } catch {
      if switched {
        bestEffort("clicks rollback") { try switchVideoClicks(initialShowsClicks ? clicks : nil, poster: url) }
      }
      throw error
    }
  }
  private func saveDrawing(_ data: Data, to url: URL) throws {
    let side = try JSONEncoder().encode(AnnotationDocument(base: baseData, marks: canvas.marks, crop: canvas.viewport))
    let old = try Data(contentsOf: url)
    let oldSide = try? Data(contentsOf: annotationSidecar(url))
    var prepared: URL?
    // The layer is prepared first; the item changes only after the poster and annotations are written.
    if isVideo {
      guard let info = readVideoInfo(videoSidecars(url)[1]) else { throw videoAnnotationFailure() }
      let layer = VideoLayer(
        overlay: try canvas.overlay(size: CGSize(width: info.width, height: info.height)),
        bound: canvas.videoBoundMarks())
      let annotations = canvas.videoAnnotations(info.video)
      prepared = try whileSaving {
        try prepareVideoAnnotations(poster: url, annotations: annotations, layer: layer)
      }
    }
    var wroteSide = false
    // Restores the poster; the annotations only if new ones were written.
    func rollback() {
      let restored = bestEffort("annotations rollback") {
        try old.write(to: url, options: .atomic)
        guard wroteSide else { return }
        if let oldSide {
          try oldSide.write(to: annotationSidecar(url), options: .atomic)
        } else {
          try fm.removeItem(at: annotationSidecar(url))
        }
      }
      // An earlier interrupted save is still not finished.
      if restored, isVideo, !interrupted { try? fm.removeItem(at: videoSaveMarker(url)) }
    }
    do {
      if isVideo {
        // The document before the poster: with the marker the editor can finish an interrupted save from it.
        try Data().write(to: videoSaveMarker(url))
        try side.write(to: annotationSidecar(url), options: .atomic)
        wroteSide = true
        try data.write(to: url, options: .atomic)
        try commitVideoAnnotations(poster: url, prepared: prepared)
        try fm.removeItem(at: videoSaveMarker(url))
      } else {
        try data.write(to: url, options: .atomic)
        try side.write(to: annotationSidecar(url), options: .atomic)
        wroteSide = true
      }
    } catch {
      rollback()
      if let prepared { try? fm.removeItem(at: prepared) }
      throw error
    }
  }
  /// Drawing into the key frames runs off the main thread; meanwhile the window shows progress.
  func whileSaving<T>(_ work: @escaping () throws -> T) throws -> T {
    saving = true
    saveProgress.startAnimation(nil)
    // User input meanwhile is dropped; otherwise it would reach another window after the editor closes.
    defer {
      saving = false
      saveProgress.stopAnimation(nil)
      NSApp.discardEvents(
        matching: [
          .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
          .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel, .keyDown, .keyUp,
        ], before: nil)
    }
    var result: Result<T, Error>?
    // Not the main queue: it stands still while a main-actor task waits here.
    let waiting = CFRunLoopGetCurrent()
    DispatchQueue.global(qos: .userInitiated).async {
      let value = Result { try work() }
      CFRunLoopPerformBlock(waiting, CFRunLoopMode.commonModes.rawValue) { result = value }
    }
    while result == nil {
      RunLoop.current.run(mode: RunLoop.current.currentMode ?? .default, before: Date().addingTimeInterval(0.05))
    }
    return try result!.get()
  }

  func sync() {
    guard canvas != nil else { return }
    updateFillWarning()
    for (i, b) in toolButtons.enumerated() {
      b.state = tools[i] == canvas.tool ? .on : .off
      b.needsDisplay = true
    }
    let selectedTool = canvas.selected.flatMap { canvas.marks.indices.contains($0) ? canvas.marks[$0].tool : nil }
    let context = canvas.editingIndex != nil ? Tool.text : (canvas.tool == .select ? selectedTool : canvas.tool)
    let text = context == .text
    colors.isHidden = ![Tool.pen, .arrow, .ellipse, .rectangle, .text, .element].contains(where: { $0 == context })
    width.isHidden = ![Tool.pen, .arrow, .ellipse, .rectangle].contains(where: { $0 == context })
    for control in textControls { control.isHidden = !text }
    fill?.isHidden = context != .ellipse && context != .rectangle
    fill?.state = canvas.filled ? .on : .off
    fill?.needsDisplay = true
    colors.color = canvas.color
    width.toolTip = LF("annotations.lineWidthPx", Int(canvas.thickness))
    size.toolTip = LF("annotations.textSizePt", Int(canvas.fontSize))
    for (i, value) in [canvas.bold, canvas.italic, canvas.underline].enumerated() {
      styleButtons[i].state = value ? .on : .off
      styleButtons[i].needsDisplay = true
    }
  }

  @objc func selectTool(_ sender: NSButton) {
    canvas.finishText()
    canvas.tool = tools[sender.tag]
    if canvas.tool != .select { canvas.choose(nil) }
    sync()
  }
  @objc func changeColor() {
    canvas.color = colors.color
    canvas.updateSelected()
  }
  @objc func widthMenu() {
    if let value = AnnotationValuePicker().run(
      values: [1, 2, 4, 6, 10, 16], unit: "px", title: L("annotations.lineWidth"), current: canvas.thickness,
      anchor: width,
      onPresented: onValuePickerPresented)
    {
      canvas.thickness = value
      canvas.updateSelected()
      sync()
    }
    window?.makeKeyAndOrderFront(nil)
  }
  @objc func toggleFill() {
    canvas.filled.toggle()
    canvas.updateSelected()
    sync()
  }
  /// A fill looks like a redaction, but the recording itself keeps what is under it: said all the time a video has one.
  func addFillWarning() {
    let row = NSStackView(views: [
      NSImageView(
        image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil) ?? NSImage()),
      NSTextField(labelWithString: L("annotations.video.fileWithoutAnnotations")),
    ])
    (row.views[0] as? NSImageView)?.contentTintColor = .systemOrange
    (row.views[1] as? NSTextField)?.font = .systemFont(ofSize: 13, weight: .medium)
    row.spacing = 8
    row.translatesAutoresizingMaskIntoConstraints = true
    row.frame = NSRect(origin: NSPoint(x: 20, y: canvas.frame.minY), size: row.fittingSize)
    row.isHidden = true
    window.contentView!.addSubview(row)
    fillWarning = row
  }
  private func updateFillWarning() {
    guard let fillWarning, fillWarning.isHidden == canvas.marks.contains(where: \.filled) else { return }
    fillWarning.isHidden.toggle()
    // The row takes its place from the image.
    let height = (fillWarning.frame.height + 8) * (fillWarning.isHidden ? -1 : 1)
    canvas.frame.origin.y += height
    canvas.frame.size.height -= height
  }
  @objc func sizeMenu() {
    if let value = AnnotationValuePicker().run(
      values: [16, 24, 28, 36, 48, 64], unit: "pt", title: L("annotations.textSize"), current: canvas.fontSize,
      anchor: size,
      onPresented: onValuePickerPresented)
    {
      canvas.fontSize = value
      canvas.updateSelected()
      sync()
    }
    window?.makeKeyAndOrderFront(nil)
  }
  @objc func changeText(_ sender: NSButton) {
    switch sender.tag {
    case 0: canvas.bold.toggle()
    case 1: canvas.italic.toggle()
    default: canvas.underline.toggle()
    }
    canvas.updateSelected()
    sync()
  }
  @objc func undoMark() { canvas.undoChange() }
  private lazy var undoManager: AnnotationUndoManager = {
    let manager = AnnotationUndoManager()
    manager.editor = self
    return manager
  }()
  func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { undoManager }

  /// Esc and Enter while selecting an element belong to the element editor, not to the window buttons.
  func elementKey(_ code: UInt16) -> Bool {
    // A shape's comment field is open in the Select tool too.
    guard canvas != nil, canvas.tool == .element || canvas.elementField != nil, let event = NSApp.currentEvent,
      event.type == .keyDown, event.keyCode == code
    else { return false }
    if code == 53, let i = canvas.elementFieldIndex, canvas.marks.indices.contains(i), canvas.marks[i].tool != .element
    {
      canvas.dropElementField()
      return true
    }
    if code == 53, canvas.activeElement != nil || canvas.elementField != nil {
      canvas.cancelActiveElement()
      return true
    }
    // In expanded Markdown, Enter inserts a line; ⌘Enter confirms.
    if code == 36 || code == 76, let box = canvas.noteBox, box.expanded, !event.modifierFlags.contains(.command) {
      box.textView.insertNewline(nil)
      return true
    }
    if code == 36 || code == 76, canvas.elementField != nil {
      canvas.confirmElementNote()
      return true
    }
    return false
  }
  @objc func apply() {
    if saving { return }
    if elementKey(36) || elementKey(76) { return }
    window.makeFirstResponder(nil)
    canvas.finishText()
    do { try saveWorkingImage() } catch {
      showError(error.localizedDescription)
      return
    }
    if noteChanged { noteResult = noteView?.string.trimmingCharacters(in: .whitespacesAndNewlines) }
    colors.deactivate()
    NSColorPanel.shared.orderOut(nil)
    accepted = true
    NSApp.stopModal()
  }
  @objc override func cancel() {
    if saving { return }
    if elementKey(53) { return }
    canvas.finishText()
    switch requestedCloseChoice(confirm: { AnnotationCloseDialog().run() }) {
    case .save: apply()
    case .discard:
      colors.deactivate()
      NSColorPanel.shared.orderOut(nil)
      accepted = false
      NSApp.stopModal()
    case .cancel: window.makeKeyAndOrderFront(nil)
    }
  }
}
