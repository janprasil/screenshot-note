import AppKit

final class AnnotationTextView: NSTextView {
  override var mouseDownCanMoveWindow: Bool { false }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .iBeam) }
}
/// Undo manager of the editor window, which the Edit menu asks: typing while a text is being edited, otherwise the
/// annotations.
final class AnnotationUndoManager: UndoManager {
  weak var editor: AnnotationEditor?
  /// nil = a text is being edited and the shortcuts belong to it.
  private var canvas: DrawingView? { editor?.window?.firstResponder is NSText ? nil : editor?.canvas }
  override var canUndo: Bool { canvas?.canUndo ?? super.canUndo }
  override var canRedo: Bool { canvas?.canRedo ?? super.canRedo }
  override func undo() { if let canvas { canvas.undoChange() } else { super.undo() } }
  override func redo() { if let canvas { canvas.redoChange() } else { super.redo() } }
}
final class DrawingView: NSView, NSTextViewDelegate {
  let image: NSImage
  // Changing annotations clears the number highlight; the next mouse move computes it again.
  var marks: [Mark] = [] {
    didSet {
      if hoverBadge != nil {
        hoverBadge = nil
        toolTip = nil
      }
    }
  }
  var pending: Mark?
  var selected: Int?
  var viewport: NSRect
  /// Scale of the base image (2 = Retina); the saved PNG carries it in its DPI.
  var density: CGFloat = 1
  // Circled number under the cursor: it is highlighted, shows the comment, and a click selects the annotation.
  var hoverBadge: Int?
  var tool: Tool = .select {
    didSet {
      if hoverBadge != nil {
        hoverBadge = nil
        toolTip = nil
      }
      updateNoteButton()
      if tool != .element {
        hoverElement = nil
        activeElement = nil
      }
      window?.invalidateCursorRects(for: self)
      needsDisplay = true
    }
  }
  var color: NSColor = .systemRed
  var thickness: CGFloat = 4
  var filled = false
  var bold = false
  var italic = false
  var underline = false
  var fontSize: CGFloat = 28
  var changed: (() -> Void)?
  var dragStart: NSPoint?
  var dragOriginal: [NSPoint]?
  var cropStart: NSPoint?
  var cropPreview: NSRect?
  var history: [([Mark], NSRect)] = []
  /// What undo took back, and the state it left: any other state means a new change, which ends redo.
  private var undone: [([Mark], NSRect)] = []
  private var afterUndo: ([Mark], NSRect)?
  var inline: NSTextView?
  var editingIndex: Int?
  var closingText = false
  var transformDrag: AnnotationTransformDrag?
  var elementMap: [ElementTarget] = []
  /// Video with an element sidecar: the Element tool picks from it and bound annotations follow it (ADR 0007).
  var videoElements: VideoElementSidecar? {
    didSet { updateVideoElements() }
  }
  /// Current video time in ms.
  var videoTime: Double = 0 {
    didSet { updateVideoElements() }
  }
  func updateVideoElements() {
    guard let videoElements else { return }
    elementMap = videoElements.targets(at: videoTime, imageSize: image.size)
    needsDisplay = true
  }
  var hoverElement: Int?
  var activeElement: ActiveElement?
  var firstElementNumber = 1
  var elementField: NSTextField?
  var noteBox: NoteEditorBox?
  var noteButton: NSButton?
  var elementFieldIndex: Int?
  var closingElementNote = false
  weak var noteHost: AnnotationCommentPanel?
  var trackingArea: NSTrackingArea?
  override var acceptsFirstResponder: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  var toolCursor: NSCursor {
    tool == .text ? .iBeam : (tool == .select ? .arrow : (tool == .element ? .pointingHand : .crosshair))
  }
  override func resetCursorRects() {
    super.resetCursorRects()
    if let drag = transformDrag {
      addCursorRect(bounds, cursor: drag.kind.cursor(for: drag.original))
      return
    }
    addCursorRect(imageRect, cursor: toolCursor)
    installTransformCursors()
  }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  init(image: NSImage, frame: NSRect) {
    self.image = image
    viewport = NSRect(origin: .zero, size: image.size)
    super.init(frame: frame)
  }
  required init?(coder: NSCoder) { fatalError() }
  /// False for video: the player under the canvas draws the image.
  var drawsImage = true
  /// Canvas size change (the video player follows the image area).
  var layoutChanged: (() -> Void)?
  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    layoutChanged?()
    updateInline()
    updateElementField()
    updateNoteButton()
    needsDisplay = true
    window?.invalidateCursorRects(for: self)
  }
  var imageRect: NSRect {
    let scale = min(bounds.width / viewport.width, bounds.height / viewport.height)
    let size = NSSize(width: viewport.width * scale, height: viewport.height * scale)
    return NSRect(
      x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
  }
  var scale: CGFloat { imageRect.width / viewport.width }
  func point(_ event: NSEvent) -> NSPoint {
    let p = convert(event.locationInWindow, from: nil)
    let r = imageRect
    return NSPoint(
      x: max(viewport.minX, min(viewport.maxX, (p.x - r.minX) / scale + viewport.minX)),
      y: max(viewport.minY, min(viewport.maxY, (p.y - r.minY) / scale + viewport.minY)))
  }
  func displayRect(_ rect: NSRect) -> NSRect {
    let r = imageRect
    return NSRect(
      x: r.minX + (rect.minX - viewport.minX) * scale, y: r.minY + (rect.minY - viewport.minY) * scale,
      width: rect.width * scale, height: rect.height * scale)
  }
  func snapshot() {
    history.append((marks, viewport))
    if history.count > 40 { history.removeFirst() }
  }
  func undoChange() {
    dropElementField()
    finishText()
    defer { updateNoteButton() }
    guard let last = history.popLast() else { return }
    if !unchangedSinceUndo { undone = [] }
    undone.append((marks, viewport))
    show(last)
  }
  func redoChange() {
    dropElementField()
    finishText()
    defer { updateNoteButton() }
    guard unchangedSinceUndo, let next = undone.popLast() else { return }
    history.append((marks, viewport))
    show(next)
  }
  // A shortcut can come in the middle of a drag, which would then finish over another state.
  private var dragging: Bool { pending != nil || dragStart != nil || cropStart != nil || transformDrag != nil }
  private var unchangedSinceUndo: Bool { afterUndo.map { $0 == (marks, viewport) } ?? false }
  var canUndo: Bool { !history.isEmpty && !dragging }
  var canRedo: Bool { !undone.isEmpty && unchangedSinceUndo && !dragging }
  private func show(_ state: ([Mark], NSRect)) {
    marks = state.0
    viewport = state.1
    afterUndo = state
    selected = nil
    activeElement = nil
    needsDisplay = true
    changed?()
  }
  func paint(_ mark: Mark) {
    guard let first = mark.points.first, let last = mark.points.last else { return }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    if mark.rotation != 0 {
      let center = mark.bounds
      let transform = NSAffineTransform()
      transform.translateX(by: center.midX, yBy: center.midY)
      transform.rotate(byRadians: mark.rotation)
      transform.translateX(by: -center.midX, yBy: -center.midY)
      transform.concat()
    }
    mark.color.setStroke()
    mark.color.setFill()
    let p = NSBezierPath()
    p.lineWidth = mark.width
    p.lineCapStyle = .round
    p.lineJoinStyle = .round
    switch mark.tool {
    case .pen:
      p.move(to: first)
      for q in mark.points.dropFirst() { p.line(to: q) }
      p.stroke()
    case .arrow:
      // Quadratic curve through the middle point; the head points along the tangent at the end.
      let a = mark.arrowStart
      let b = mark.arrowEnd
      let c = mark.arrowControl
      p.move(to: a)
      p.curve(
        to: b, controlPoint1: NSPoint(x: a.x + 2 / 3 * (c.x - a.x), y: a.y + 2 / 3 * (c.y - a.y)),
        controlPoint2: NSPoint(x: b.x + 2 / 3 * (c.x - b.x), y: b.y + 2 / 3 * (c.y - b.y)))
      let from = hypot(b.x - c.x, b.y - c.y) > 0.5 ? c : a
      let angle = atan2(b.y - from.y, b.x - from.x)
      let length = max(15, mark.width * 4)
      for offset in [-CGFloat.pi / 6, CGFloat.pi / 6] {
        p.move(to: b)
        p.line(to: NSPoint(x: b.x - length * cos(angle + offset), y: b.y - length * sin(angle + offset)))
      }
      p.stroke()
    case .ellipse:
      let shape = NSBezierPath(ovalIn: mark.bounds)
      shape.lineWidth = mark.width
      if mark.filled { shape.fill() }
      shape.stroke()
    case .rectangle:
      p.appendRect(mark.bounds)
      if mark.filled { p.fill() }
      p.stroke()
    case .element: paintElement(mark)
    case .text:
      if mark.textWidth != nil {
        let content = mark.textContentSize
        let rect = NSRect(
          x: first.x, y: mark.bounds.maxY - content.height, width: content.width, height: content.height)
        (mark.text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin], attributes: mark.attributes)
      } else {
        (mark.text as NSString).draw(at: first, withAttributes: mark.attributes)
      }
    default: break
    }
    if mark.tool != .element, let number = mark.number { paintBadge(number, at: mark.badgeAnchor, mark: mark) }
  }
  override func draw(_ dirtyRect: NSRect) {
    AppPalette.canvas.setFill()
    bounds.fill()
    let r = imageRect
    // For video the player is under the canvas; the image area stays transparent.
    if !drawsImage {
      NSColor.clear.setFill()
      r.fill(using: .copy)
    }
    NSGraphicsContext.saveGraphicsState()
    r.clip()
    let t = NSAffineTransform()
    t.translateX(by: r.minX, yBy: r.minY)
    t.scale(by: scale)
    t.translateX(by: -viewport.minX, yBy: -viewport.minY)
    t.concat()
    if drawsImage { image.draw(in: NSRect(origin: .zero, size: image.size)) }
    for (i, mark) in marks.enumerated() { if i != editingIndex, let mark = placed(mark) { paint(mark) } }
    if let mark = pending { paint(mark) }
    if let i = hoverBadge, marks.indices.contains(i), let mark = placed(marks[i]) { paintBadgeHalo(mark) }
    drawVideoElementDebug()
    NSGraphicsContext.restoreGraphicsState()
    drawElementHover()
    drawSelectionHandles()
    if let rect = cropPreview {
      AppPalette.accent.setStroke()
      let p = NSBezierPath(rect: displayRect(rect))
      p.lineWidth = 2
      p.stroke()
    }
  }
  func hit(_ p: NSPoint) -> Int? {
    let tolerance = max(6 / scale, 3)
    return marks.indices.reversed().first { index in
      guard let mark = placed(marks[index]) else { return false }
      let r = mark.bounds
      let p = mark.unrotatedPoint(p)
      if mark.tool == .text { return r.insetBy(dx: -tolerance, dy: -tolerance).contains(p) }
      if mark.tool == .ellipse {
        let rx = max(1, r.width / 2)
        let ry = max(1, r.height / 2)
        let value = pow((p.x - r.midX) / rx, 2) + pow((p.y - r.midY) / ry, 2)
        if mark.filled, value <= 1 { return true }
        return abs(sqrt(value) - 1) <= max(tolerance, mark.width) / min(rx, ry)
      }
      if mark.tool == .element { return elementHit(mark, at: p, tolerance: tolerance) }
      if mark.tool == .rectangle {
        return r.insetBy(dx: -tolerance, dy: -tolerance).contains(p)
          && (mark.filled || !r.insetBy(dx: tolerance, dy: tolerance).contains(p))
      }
      let line = mark.tool == .arrow ? (0...24).map { mark.arrowPoint(CGFloat($0) / 24) } : mark.points
      for j in 1..<line.count {
        let a = line[j - 1]
        let b = line[j]
        let dx = b.x - a.x
        let dy = b.y - a.y
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / max(0.001, dx * dx + dy * dy)))
        if hypot(p.x - a.x - t * dx, p.y - a.y - t * dy) <= max(tolerance, mark.width) { return true }
      }
      return false
    }
  }
  func choose(_ index: Int?) {
    defer { updateNoteButton() }
    selected = index
    if let i = index {
      let m = marks[i]
      color = m.color
      thickness = m.width
      if m.canFill { filled = m.filled }
      fontSize = m.fontSize
      bold = m.bold
      italic = m.italic
      underline = m.underline
    }
    needsDisplay = true
    window?.invalidateCursorRects(for: self)
    changed?()
  }
  override func mouseDown(with event: NSEvent) {
    // The number is found from the state before text editing ends (the annotation being edited draws no number).
    let badgeTarget = badgeTarget(for: event)
    finishText()
    window?.makeFirstResponder(self)
    if tool == .select && beginTransform(with: event) { return }
    guard imageRect.contains(convert(event.locationInWindow, from: nil)) else {
      choose(nil)
      return
    }
    let p = point(event)
    // A click on a circled number (Select tool) selects the annotation and the panel shows its comment.
    if let badge = badgeTarget, marks.indices.contains(badge) {
      choose(badge)
      return
    }
    if tool == .element {
      elementClick(p, parent: event.modifierFlags.contains(.option))
      return
    }
    if tool == .select {
      let index = hit(p)
      choose(index)
      if let i = index {
        if event.clickCount == 2 && marks[i].tool == .text {
          startText(i)
          return
        }
        if marks[i].tool == .element {
          if event.clickCount == 2 { startElementNote(i) }
          return
        }
        if event.clickCount == 2 {
          startElementNote(i)
          return
        }
        dragStart = p
        dragOriginal = marks[i].points
        snapshot()
      }
      return
    }
    if tool == .crop {
      cropStart = p
      return
    }
    if tool == .text {
      if let i = hit(p), marks[i].tool == .text {
        choose(i)
        startText(i)
      } else {
        snapshot()
        var mark = Mark(
          tool: .text, points: [p], color: color, width: thickness, text: "", bold: bold, italic: italic,
          underline: underline, fontSize: fontSize)
        mark.points[0].y = max(viewport.minY, p.y - mark.bounds.height)
        marks.append(mark)
        choose(marks.count - 1)
        startText(marks.count - 1)
      }
      return
    }
    snapshot()
    choose(nil)
    var mark = Mark(
      tool: tool, points: [p, p], color: color, width: thickness, text: "", bold: bold, italic: italic,
      underline: underline, fontSize: fontSize)
    mark.filled = mark.canFill && filled
    pending = mark
  }
  override func mouseDragged(with event: NSEvent) {
    if updateTransform(with: event) { return }
    let p = point(event)
    if let start = cropStart {
      cropPreview = NSRect(
        x: min(start.x, p.x), y: min(start.y, p.y), width: abs(p.x - start.x), height: abs(p.y - start.y))
      needsDisplay = true
      return
    }
    if let i = selected, let start = dragStart, let original = dragOriginal {
      marks[i].points = original.map { NSPoint(x: $0.x + p.x - start.x, y: $0.y + p.y - start.y) }
      needsDisplay = true
      return
    }
    guard var mark = pending else { return }
    if mark.tool == .pen { mark.points.append(p) } else { mark.points[1] = p }
    pending = mark
    needsDisplay = true
  }
  override func mouseUp(with event: NSEvent) {
    defer { updateNoteButton() }
    if dragStart != nil, let i = selected { fitTextToImage(i) }
    if let mark = pending {
      marks.append(mark)
      pending = nil
      tool = .select
      choose(marks.count - 1)
    }
    if let rect = cropPreview { applyCrop(rect) }
    cropStart = nil
    cropPreview = nil
    dragStart = nil
    dragOriginal = nil
    if transformDrag != nil {
      transformDrag = nil
      let p = convert(event.locationInWindow, from: nil)
      if bounds.contains(p), let i = selected, marks.indices.contains(i) {
        let mark = marks[i]
        (transformHandle(at: p, for: mark)?.cursor(for: mark) ?? toolCursor).set()
      } else {
        NSCursor.arrow.set()
      }
    }
    needsDisplay = true
    window?.invalidateCursorRects(for: self)
  }
  func applyCrop(_ rect: NSRect) {
    let clipped = viewport.intersection(rect).integral.intersection(viewport)
    guard clipped.width >= 8 && clipped.height >= 8 else { return }
    snapshot()
    viewport = clipped
    choose(nil)
    tool = .select
    changed?()
  }
  @objc func delete(_ sender: Any?) {
    finishText()
    if let index = selected, marks.indices.contains(index) {
      snapshot()
      marks.remove(at: index)
      activeElement = nil
      renumberElements()
      choose(nil)
    }
  }
  override func keyDown(with event: NSEvent) {
    if event.keyCode == 51 || event.keyCode == 117 {
      delete(nil)
    } else if event.keyCode == 53 && tool == .element {
      cancelActiveElement()
    } else {
      super.keyDown(with: event)
    }
  }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingArea { removeTrackingArea(trackingArea) }
    let area = NSTrackingArea(
      rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self,
      userInfo: nil)
    addTrackingArea(area)
    trackingArea = area
  }
  override func mouseMoved(with event: NSEvent) {
    updateBadgeHover(event)
    guard tool == .element else { return }
    let p = convert(event.locationInWindow, from: nil)
    let hovered = imageRect.contains(p) ? smallestElement(at: imagePoint(p), in: visibleElements)?.index : nil
    if hovered != hoverElement {
      hoverElement = hovered
      needsDisplay = true
    }
  }
  override func mouseExited(with event: NSEvent) {
    if hoverElement != nil {
      hoverElement = nil
      needsDisplay = true
    }
    setBadgeHover(nil)
  }
  func updateSelected() {
    if let i = selected, marks.indices.contains(i) {
      snapshot()
      marks[i].color = color
      marks[i].width = thickness
      if marks[i].canFill { marks[i].filled = filled }
      marks[i].fontSize = fontSize
      marks[i].bold = bold
      marks[i].italic = italic
      marks[i].underline = underline
      fitTextToImage(i)
      updateInline()
    }
    needsDisplay = true
  }
  func startText(_ index: Int) {
    guard marks.indices.contains(index), marks[index].tool == .text else { return }
    snapshot()
    editingIndex = index
    updateNoteButton()
    let edit = AnnotationTextView(frame: .zero)
    edit.isRichText = false
    edit.allowsUndo = true
    edit.drawsBackground = false
    edit.backgroundColor = .clear
    edit.focusRingType = .none
    edit.textContainerInset = .zero
    edit.textContainer?.lineFragmentPadding = 0
    edit.textContainer?.widthTracksTextView = false
    edit.textContainer?.containerSize = NSSize(
      width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    edit.isHorizontallyResizable = false
    edit.isVerticallyResizable = false
    edit.isAutomaticQuoteSubstitutionEnabled = false
    edit.isAutomaticDashSubstitutionEnabled = false
    edit.string = marks[index].text
    edit.delegate = self
    inline = edit
    addSubview(edit)
    updateInline()
    window?.makeFirstResponder(edit)
    needsDisplay = true
    changed?()
  }
  func updateInline() {
    guard let edit = inline, let i = editingIndex, marks.indices.contains(i) else { return }
    let mark = marks[i]
    let frame = displayRect(mark.bounds)
    edit.frameRotation = 0
    let origin = displayPoint(mark.rotatedPoint(mark.bounds.origin))
    edit.frame = NSRect(
      x: origin.x, y: origin.y, width: max(8, frame.width + (mark.textWidth == nil ? 2 : 0)), height: frame.height)
    edit.textContainer?.containerSize = NSSize(
      width: mark.textWidth ?? .greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
    // Scale the text view's coordinate system, keeping the exact same font metrics as export.
    // Recreating a smaller system font changes optical sizing and makes the text jump.
    edit.bounds = NSRect(x: 0, y: 0, width: edit.frame.width / scale, height: edit.frame.height / scale)
    edit.frameRotation = mark.rotation * 180 / .pi
    let font = mark.font
    var attrs = mark.attributes
    attrs[.font] = font
    let selection = edit.selectedRange()
    edit.font = font
    edit.textColor = mark.color
    edit.insertionPointColor = mark.color
    edit.typingAttributes = attrs
    edit.textStorage?.setAttributes(attrs, range: NSRange(location: 0, length: (edit.string as NSString).length))
    edit.setSelectedRange(
      NSRange(
        location: min(selection.location, (edit.string as NSString).length),
        length: min(selection.length, max(0, (edit.string as NSString).length - selection.location))))
    edit.needsDisplay = true
  }
  func textDidChange(_ notification: Notification) {
    guard let edit = inline, let i = editingIndex else { return }
    marks[i].text = edit.string
    fitTextToImage(i)
    updateInline()
    needsDisplay = true
  }
  func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    if selector == #selector(NSResponder.insertNewline(_:)) || selector == #selector(NSResponder.cancelOperation(_:)) {
      finishText()
      return true
    }
    return false
  }
  func finishText() {
    commitElementNote()
    guard !closingText, let i = editingIndex else { return }
    closingText = true
    marks[i].text = inline?.string ?? marks[i].text
    inline?.removeFromSuperview()
    inline = nil
    editingIndex = nil
    if marks[i].text.isEmpty {
      let numbered = marks[i].number != nil
      marks.remove(at: i)
      selected = nil
      if numbered { renumberElements() }
    }
    window?.makeFirstResponder(self)
    closingText = false
    tool = .select
    needsDisplay = true
    changed?()
  }
  /// Only the static annotations on a transparent background of `size` pixels; nil without them.
  /// Bound video annotations are left out: they are drawn by the element track (`videoBoundMarks`).
  func overlay(size: CGSize) throws -> CGImage? {
    let fixed = marks.filter { !isBound($0) }
    if fixed.isEmpty { return nil }
    return try drawnLayer(size) { context in
      context.scaleBy(x: size.width / image.size.width, y: size.height / image.size.height)
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
      for mark in fixed { paint(mark) }
      NSGraphicsContext.restoreGraphicsState()
    }
  }
  func png() -> Data? {
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: Int(viewport.width), pixelsHigh: Int(viewport.height), bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let t = NSAffineTransform()
    t.translateX(by: -viewport.minX, yBy: -viewport.minY)
    t.concat()
    image.draw(in: NSRect(origin: .zero, size: image.size))
    // A video poster is the first frame: bound annotations at time 0.
    for mark in marks { if let mark = placed(mark, at: 0) { paint(mark) } }
    NSGraphicsContext.restoreGraphicsState()
    rep.size = NSSize(width: viewport.width / density, height: viewport.height / density)
    return rep.representation(using: .png, properties: [:])
  }
}
