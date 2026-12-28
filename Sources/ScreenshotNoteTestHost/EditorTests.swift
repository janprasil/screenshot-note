import AppKit

@testable import ScreenshotNoteKit

// --self-test: annotation canvas and Markdown editor.

func annotationImageTests() -> (image: NSImage, drawing: DrawingView, data: Data) {
  let image = NSImage(size: NSSize(width: 600, height: 400))
  image.lockFocus()
  NSColor.white.setFill()
  NSRect(x: 0, y: 0, width: 600, height: 400).fill()
  image.unlockFocus()
  let drawing = DrawingView(image: image, frame: NSRect(x: 0, y: 0, width: 600, height: 400))
  for tool in [Tool.arrow, .ellipse, .rectangle, .pen, .text] {
    drawing.marks.append(
      Mark(
        tool: tool, points: [NSPoint(x: 20, y: 20), NSPoint(x: 200, y: 180)], color: .red, width: 6, text: "Text",
        bold: true, italic: true, underline: true, fontSize: 28))
  }
  let data = drawing.png()!
  let output = NSBitmapImageRep(data: data)!
  assert(output.pixelsWide == 600 && output.pixelsHigh == 400)
  return (image, drawing, data)
}

func liveMarkdownTests() -> LiveMarkdownView {
  let markdown = LiveMarkdownView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
  let raw = "# Nadpis\n\n**Tučný** a *kurzíva*\n\n- seznam\n\n```\n# kód\n```"
  markdown.string = raw
  markdown.renderMarkdown()
  assert(markdown.string == raw)
  let headingFont = markdown.textStorage!.attribute(.font, at: 2, effectiveRange: nil) as! NSFont
  assert(headingFont.pointSize == 30)
  let boldRange = (raw as NSString).range(of: "Tučný")
  let boldFont = markdown.textStorage!.attribute(.font, at: boldRange.location, effectiveRange: nil) as! NSFont
  assert(NSFontManager.shared.traits(of: boldFont).contains(.boldFontMask))
  markdown.setSelectedRange(NSRange(location: 2, length: 6))
  markdown.renderMarkdown()
  assert(markdown.selectedRange() == NSRange(location: 2, length: 6))
  return markdown
}

func markdownToolbarTests() {
  // Run the actual link/code toolbar actions and force TextKit layout and drawing after each.
  let markdownPanel = ScreenshotPanel(
    contentRect: NSRect(x: 0, y: 0, width: 650, height: 300), styleMask: [.nonactivatingPanel], backing: .buffered,
    defer: false)
  markdownPanel.isReleasedWhenClosed = false
  let formattingView = LiveMarkdownView(frame: NSRect(x: 0, y: 0, width: 650, height: 300))
  formattingView.wantsLayer = true
  markdownPanel.contentView!.addSubview(formattingView)
  let formattingEditor = MarkdownEditor()
  formattingEditor.window = markdownPanel
  formattingEditor.text = formattingView
  let samples = [
    "", "Plain text", "Příliš žluťoučký kůň 😀", "# Heading\n\nExisting `code` and [link](https://example.com)",
  ]
  for (tag, prefix, suffix) in [(4, "[", "](https://)"), (5, "`", "`")] {
    for source in samples {
      let length = (source as NSString).length
      for selection in [NSRange(location: length, length: 0), NSRange(location: 0, length: length)] {
        formattingView.string = source
        formattingView.renderMarkdown()
        formattingView.setSelectedRange(selection)
        markdownPanel.makeFirstResponder(formattingView)
        let selected = (source as NSString).substring(with: selection)
        let inserted = selected.isEmpty ? "text" : selected
        let expected = (source as NSString).replacingCharacters(in: selection, with: prefix + inserted + suffix)
        let button = NSButton(title: "", target: formattingEditor, action: #selector(MarkdownEditor.format))
        button.tag = tag
        button.performClick(nil)
        assert(
          formattingView.string == expected
            && formattingView.selectedRange()
              == NSRange(location: selection.location + prefix.utf16.count, length: inserted.utf16.count)
        )
        formattingView.layoutManager!.ensureLayout(for: formattingView.textContainer!)
        _ = formattingView.layoutManager!.glyphRange(
          forCharacterRange: NSRange(location: 0, length: (expected as NSString).length), actualCharacterRange: nil)
        let rep = formattingView.bitmapImageRepForCachingDisplay(in: formattingView.bounds)!
        formattingView.cacheDisplay(in: formattingView.bounds, to: rep)
        let retainedSelection = formattingView.selectedRange()
        for _ in 0..<3 {
          formattingView.renderMarkdown()
          assert(formattingView.selectedRange() == retainedSelection && formattingView.string == expected)
        }
      }
    }
  }
  // Format only the UTF-16 range containing an emoji, preserving surrounding characters.
  formattingView.string = "A 😀 B"
  formattingView.renderMarkdown()
  formattingView.setSelectedRange((formattingView.string as NSString).range(of: "😀"))
  formattingView.wrap("`", "`")
  assert(formattingView.string == "A `😀` B" && formattingView.selectedRange().length == 2)
  print("PASS: link/code toolbar actions, empty and selected content, Unicode ranges, glyph layout and native drawing")
}

func editingMenuTests(markdown: LiveMarkdownView) {
  installEditingMenu()
  let selectAll = NSApp.mainMenu!.items[1].submenu!.items.last!
  assert(
    selectAll.keyEquivalent == "a" && selectAll.action == NSSelectorFromString("selectAll:") && selectAll.target == nil)
  markdown.selectAll(nil)
  assert(markdown.selectedRange().length == (markdown.string as NSString).length)
}

func annotationModelTests(drawing: DrawingView, data: Data, root: URL) throws -> Mark {
  let rectangle = Mark(
    tool: .rectangle, points: [NSPoint(x: 50, y: 50), NSPoint(x: 250, y: 200)], color: .blue, width: 4, text: "",
    bold: false, italic: false, underline: false, fontSize: 28)
  drawing.marks = [rectangle]
  assert(drawing.tool == .select)
  assert(drawing.hit(NSPoint(x: 50, y: 100)) == 0)
  drawing.choose(0)
  drawing.color = .green
  drawing.thickness = 10
  drawing.updateSelected()
  assert(drawing.marks[0].width == 10)
  drawing.delete(nil)
  assert(drawing.marks.isEmpty)
  drawing.undoChange()
  assert(drawing.marks.count == 1)
  drawing.applyCrop(NSRect(x: 20, y: 20, width: 300, height: 200))
  let crop = NSBitmapImageRep(data: drawing.png()!)!
  assert(crop.pixelsWide == 300 && crop.pixelsHigh == 200)
  drawing.undoChange()
  assert(drawing.viewport.width == 600)
  let document = AnnotationDocument(base: data, marks: drawing.marks, crop: drawing.viewport)
  let decoded = try JSONDecoder().decode(AnnotationDocument.self, from: JSONEncoder().encode(document))
  assert(decoded.marks.count == 1 && decoded.marks[0].width == 10)
  let a = root.appendingPathComponent("side-a.png")
  let b = root.appendingPathComponent("side-b.png")
  try JSONEncoder().encode(document).write(to: annotationSidecar(a))
  try copyAnnotationSidecar(from: a, to: b)
  assert(fm.fileExists(atPath: annotationSidecar(b).path))
  removeAnnotatedImage(b)
  assert(!fm.fileExists(atPath: annotationSidecar(b).path))
  try filledShapeTests(drawing: drawing)
  return rectangle
}

/// A filled shape covers what is under it in the saved image, can be grabbed anywhere inside and stays filled when reopened.
private func filledShapeTests(drawing: DrawingView) throws {
  let (marks, tool) = (drawing.marks, drawing.tool)
  let center = NSPoint(x: 150, y: 125)
  func centerColor() -> NSColor {
    let bitmap = NSBitmapImageRep(data: drawing.png()!)!
    let scale = CGFloat(bitmap.pixelsWide) / drawing.viewport.width
    return bitmap.colorAt(x: Int(center.x * scale), y: bitmap.pixelsHigh - Int(center.y * scale))!
      .usingColorSpace(.sRGB)!
  }
  for shape in [Tool.rectangle, .ellipse] {
    drawing.marks = [
      Mark(
        tool: shape, points: [NSPoint(x: 50, y: 50), NSPoint(x: 250, y: 200)], color: NSColor(hex: "#000000")!,
        width: 4, text: "", bold: false, italic: false, underline: false, fontSize: 28)
    ]
    let under = centerColor()
    assert(under.redComponent + under.greenComponent + under.blueComponent > 0.5)
    assert(drawing.hit(center) == nil)
    drawing.choose(0)
    let editor = AnnotationEditor()
    editor.canvas = drawing
    editor.width = AnnotationToolButton()
    editor.size = AnnotationToolButton()
    editor.styleButtons = (0..<3).map { _ in AnnotationToolButton() }
    let fill = AnnotationToolButton()
    editor.fill = fill
    editor.sync()
    assert(!fill.isHidden && fill.state == .off)
    editor.toggleFill()
    assert(drawing.marks[0].filled && fill.state == .on && drawing.hit(center) == 0)
    assert(drawing.hit(NSPoint(x: 280, y: 125)) == nil)
    let covered = centerColor()
    assert(covered.redComponent + covered.greenComponent + covered.blueComponent < 0.02)
    let saved = try JSONEncoder().encode(drawing.marks[0])
    let reopened = try JSONDecoder().decode(Mark.self, from: saved)
    assert(reopened.filled)
    var old = try JSONSerialization.jsonObject(with: saved) as! [String: Any]
    old["filled"] = nil
    let legacy = try JSONDecoder().decode(Mark.self, from: JSONSerialization.data(withJSONObject: old))
    assert(!legacy.filled)
    // Text has no fill and does not switch it off for the next shape.
    var text = drawing.marks[0]
    text.tool = .text
    text.filled = false
    drawing.marks.append(text)
    drawing.choose(1)
    editor.sync()
    assert(fill.isHidden && drawing.filled)
    drawing.updateSelected()
    assert(!drawing.marks[1].filled)
    drawing.undoChange()
    drawing.undoChange()
    assert(!drawing.marks[0].filled)
    drawing.filled = false
  }
  drawing.marks = marks
  drawing.tool = tool
  drawing.choose(nil)
  print("PASS: filled rectangle and ellipse cover the image, are grabbed inside, persist and undo")
}

/// ⌘Z and ⇧⌘Z go through the Edit menu and the editor's window; in a text being edited they undo typing.
func annotationUndoShortcutTests(image: NSImage) {
  let editor = AnnotationEditor()
  editor.makeWindow(width: 620, height: 420)
  let window = editor.window!
  let canvas = DrawingView(image: image, frame: NSRect(x: 0, y: 0, width: 600, height: 400))
  editor.canvas = canvas
  window.contentView!.addSubview(canvas)
  window.makeFirstResponder(canvas)
  let full = canvas.viewport
  // The window is never shown, so it is not the key window where the menu looks for its target.
  let commands = NSApp.mainMenu!.items[1].submenu!.items.prefix(2)
  for item in commands { item.target = window }
  defer { for item in commands { item.target = nil } }
  // The menu matches ⇧⌘Z only in an event made from a key code; which key is Z depends on the keyboard layout.
  func press(redo: Bool = false) {
    let event = (CGKeyCode(0)..<50).lazy.compactMap { code -> NSEvent? in
      let key = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
      key?.flags = redo ? [.maskCommand, .maskShift] : .maskCommand
      return key.flatMap { NSEvent(cgEvent: $0) }
    }.first { $0.charactersIgnoringModifiers?.lowercased() == "z" }!
    _ = NSApp.mainMenu!.performKeyEquivalent(with: event)
  }
  func mouse(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
    NSEvent.mouseEvent(
      with: type, location: canvas.convert(point, to: nil), modifierFlags: [], timestamp: 0,
      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
  }
  func draw(_ tool: Tool, from: NSPoint = NSPoint(x: 90, y: 100), to: NSPoint = NSPoint(x: 210, y: 180)) {
    canvas.tool = tool
    canvas.mouseDown(with: mouse(.leftMouseDown, from))
    canvas.mouseDragged(with: mouse(.leftMouseDragged, to))
    canvas.mouseUp(with: mouse(.leftMouseUp, to))
  }
  draw(.rectangle)
  canvas.filled = true
  canvas.updateSelected()
  draw(.crop, from: NSPoint(x: 20, y: 20), to: NSPoint(x: 320, y: 220))
  let cropped = canvas.viewport
  assert(canvas.marks.map(\.filled) == [true] && cropped != full)
  press()
  assert(canvas.viewport == full && canvas.marks.map(\.filled) == [true], "⌘Z takes back the crop")
  press()
  assert(canvas.marks.map(\.filled) == [false], "⌘Z takes back the fill")
  press()
  assert(canvas.marks.isEmpty, "⌘Z takes back the shape")
  press(redo: true)
  assert(canvas.marks.map(\.filled) == [false])
  // Selecting is not a change.
  canvas.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 90, y: 140)))
  canvas.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 90, y: 140)))
  assert(canvas.selected == 0)
  press(redo: true)
  assert(canvas.marks.map(\.filled) == [true] && canvas.viewport == full)
  press(redo: true)
  assert(canvas.viewport == cropped)
  press(redo: true)
  assert(canvas.viewport == cropped && canvas.marks.count == 1)
  // A new change ends redo, also after it is taken back itself.
  press()
  draw(.ellipse, from: NSPoint(x: 300, y: 100), to: NSPoint(x: 400, y: 200))
  press(redo: true)
  assert(canvas.marks.map(\.tool) == [.rectangle, .ellipse] && canvas.viewport == full)
  press()
  press(redo: true)
  press(redo: true)
  assert(canvas.marks.map(\.tool) == [.rectangle, .ellipse] && canvas.viewport == full)
  // In the middle of a drag nothing is taken back.
  canvas.tool = .arrow
  canvas.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 90, y: 300)))
  press()
  canvas.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 210, y: 300)))
  assert(canvas.marks.map(\.tool) == [.rectangle, .ellipse, .arrow])
  // A text being edited: the shortcuts belong to its typing.
  canvas.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 420, y: 300)))
  canvas.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 420, y: 300)))
  canvas.tool = .text
  canvas.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 420, y: 300)))
  let text = canvas.inline!
  assert(window.firstResponder === text)
  text.insertText("abc", replacementRange: NSRange(location: 0, length: 0))
  press()
  assert(canvas.inline === text && text.string.isEmpty && canvas.marks.count == 4, "⌘Z in a text: \(text.string)")
  press(redo: true)
  assert(text.string == "abc")
  canvas.finishText()
  press()
  press()
  assert(canvas.marks.map(\.tool) == [.rectangle, .ellipse, .arrow], "⌘Z after typing takes back the text")
  print("PASS: ⌘Z and ⇧⌘Z in the annotation editor undo and redo shapes, fill and crop; in a text they undo typing")
}

func annotationWindowSizeTests() {
  let portrait = annotationWindowSize(
    image: NSSize(width: 600, height: 1200), available: NSSize(width: 1440, height: 900))
  let landscape = annotationWindowSize(
    image: NSSize(width: 1600, height: 600), available: NSSize(width: 1440, height: 900))
  assert(portrait.width < landscape.width && portrait.height > landscape.height)
  assert(portrait.width >= 620 && landscape.width <= 1380 && portrait.height <= 815)
}

/// The video editor says that the MP4 does not contain the annotations as long as one of them is filled.
func videoFillWarningTests(image: NSImage) {
  let language = AppLanguage.override
  defer { AppLanguage.override = language }
  for (code, text) in [
    ("en", "The MP4 file itself does not contain the annotations."), ("cs", "Samotný soubor MP4 anotace neobsahuje."),
  ] {
    AppLanguage.override = code
    let editor = AnnotationEditor()
    editor.isVideo = true
    editor.makeWindow(width: 740, height: 531)
    let canvas = DrawingView(image: image, frame: NSRect(x: 16, y: 65, width: 708, height: 400))
    let frame = canvas.frame
    editor.canvas = canvas
    editor.window.contentView!.addSubview(canvas)
    editor.width = AnnotationToolButton()
    editor.size = AnnotationToolButton()
    editor.styleButtons = (0..<3).map { _ in AnnotationToolButton() }
    canvas.changed = { [weak editor] in editor?.sync() }
    editor.addFillWarning()
    let warning = editor.fillWarning!
    canvas.marks = [.rectangle, .ellipse].map {
      Mark(
        tool: $0, points: [NSPoint(x: 50, y: 50), NSPoint(x: 250, y: 200)], color: .black, width: 4, text: "",
        bold: false, italic: false, underline: false, fontSize: 28)
    }
    canvas.choose(0)
    assert(warning.isHidden && canvas.frame == frame, "no fill, no warning")
    editor.toggleFill()
    let label = warning.subviews.compactMap { $0 as? NSTextField }.first
    assert(!warning.isHidden && label?.stringValue == text, "\(label?.stringValue ?? "no text")")
    assert(
      warning.frame.maxY < canvas.frame.minY && warning.frame.minY >= frame.minY && canvas.frame.maxY == frame.maxY
        && warning.frame.maxX <= 740, "the warning is not under the image: \(warning.frame) \(canvas.frame)")
    // It stays with another shape selected and with another tool.
    canvas.choose(1)
    canvas.tool = .pen
    canvas.choose(nil)
    assert(!warning.isHidden)
    canvas.choose(0)
    canvas.delete(nil)
    assert(warning.isHidden && canvas.frame == frame, "the last fill is gone")
    canvas.undoChange()
    assert(!warning.isHidden)
    canvas.redoChange()
    assert(warning.isHidden && canvas.frame == frame, "redo removes the fill again")
  }
  print("PASS: the video editor warns that the MP4 has no annotations as long as a shape is filled, in both languages")
}

func annotationCanvasTests(image: NSImage, rectangle: Mark, root: URL, interactiveUITests: Bool) throws {
  // Exercise mouse delivery and the actual formatting actions, not only model setters.
  let canvasPanel = ScreenshotPanel(
    contentRect: NSRect(x: 0, y: 0, width: 620, height: 420), styleMask: [.nonactivatingPanel], backing: .buffered,
    defer: false)
  canvasPanel.isReleasedWhenClosed = false
  let interactive = DrawingView(image: image, frame: NSRect(x: 0, y: 0, width: 600, height: 400))
  canvasPanel.contentView!.addSubview(interactive)
  assert(!interactive.mouseDownCanMoveWindow && canvasPanel.isMovableByWindowBackground)
  func canvasEvent(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
    NSEvent.mouseEvent(
      with: type, location: interactive.convert(point, to: nil), modifierFlags: [], timestamp: 0,
      windowNumber: canvasPanel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
  }
  for tool in [Tool.pen, .arrow, .ellipse, .rectangle, .crop] {
    interactive.marks = []
    interactive.viewport = NSRect(x: 0, y: 0, width: 600, height: 400)
    interactive.choose(nil)
    interactive.tool = tool
    assert(interactive.toolCursor === NSCursor.crosshair)
    let frame = canvasPanel.frame
    interactive.mouseDown(with: canvasEvent(.leftMouseDown, NSPoint(x: 90, y: 100)))
    interactive.mouseDragged(with: canvasEvent(.leftMouseDragged, NSPoint(x: 210, y: 180)))
    interactive.mouseUp(with: canvasEvent(.leftMouseUp, NSPoint(x: 210, y: 180)))
    assert(canvasPanel.frame == frame && interactive.tool == .select)
    if tool == .crop {
      assert(interactive.viewport.width == 120 && interactive.viewport.height == 80)
    } else {
      assert(
        interactive.marks.count == 1 && interactive.marks[0].points.first == NSPoint(x: 90, y: 100)
          && interactive.marks[0].points.last == NSPoint(x: 210, y: 180))
    }
  }
  func redInkBounds(_ view: NSView, _ label: String) -> NSRect {
    view.layoutSubtreeIfNeeded()
    view.displayIfNeeded()
    let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.cacheDisplay(in: view.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])!.write(
      to: fm.temporaryDirectory.appendingPathComponent("annotation-qa-" + label + ".png"))
    var minX = rep.pixelsWide
    var minY = rep.pixelsHigh
    var maxX = 0
    var maxY = 0
    for x in 0..<rep.pixelsWide {
      for y in 0..<rep.pixelsHigh {
        let c = rep.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
        if c.redComponent > 0.7 && c.greenComponent < 0.35 && c.blueComponent < 0.35 {
          minX = min(minX, x)
          minY = min(minY, y)
          maxX = max(maxX, x)
          maxY = max(maxY, y)
        }
      }
    }
    assert(maxX > minX && maxY > minY)
    return NSRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
  }
  let transformCanvas = DrawingView(image: image, frame: NSRect(x: 0, y: 0, width: 600, height: 400))
  canvasPanel.contentView!.addSubview(transformCanvas)
  transformCanvas.marks = [rectangle]
  transformCanvas.choose(0)
  func transformEvent(_ type: NSEvent.EventType, _ p: NSPoint) -> NSEvent {
    NSEvent.mouseEvent(
      with: type, location: transformCanvas.convert(p, to: nil), modifierFlags: [], timestamp: 0,
      windowNumber: canvasPanel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
  }
  let corner = transformCanvas.selectionCorners(rectangle)[2]
  transformCanvas.mouseDown(with: transformEvent(.leftMouseDown, corner))
  transformCanvas.mouseDragged(with: transformEvent(.leftMouseDragged, NSPoint(x: corner.x + 100, y: corner.y + 75)))
  transformCanvas.mouseUp(with: transformEvent(.leftMouseUp, NSPoint(x: corner.x + 100, y: corner.y + 75)))
  assert(
    abs(transformCanvas.marks[0].bounds.width - 300) < 0.001
      && abs(transformCanvas.marks[0].bounds.height - 225) < 0.001)
  transformCanvas.undoChange()
  assert(transformCanvas.marks[0].bounds == rectangle.bounds)
  transformCanvas.choose(0)
  let knob = transformCanvas.rotationHandle(rectangle)
  let center = NSPoint(x: rectangle.bounds.midX, y: rectangle.bounds.midY)
  let rotatedKnob = NSPoint(x: center.x - (knob.y - center.y), y: center.y + (knob.x - center.x))
  transformCanvas.mouseDown(with: transformEvent(.leftMouseDown, knob))
  transformCanvas.mouseDragged(with: transformEvent(.leftMouseDragged, rotatedKnob))
  transformCanvas.mouseUp(with: transformEvent(.leftMouseUp, rotatedKnob))
  assert(abs(transformCanvas.marks[0].rotation - .pi / 2) < 0.001)
  let rotatedEdge = transformCanvas.marks[0].rotatedPoint(NSPoint(x: rectangle.bounds.minX, y: rectangle.bounds.midY))
  assert(transformCanvas.hit(rotatedEdge) == 0)
  let rotatedMark = transformCanvas.marks[0]
  let fixed = rotatedMark.rotatedPoint(rotatedMark.corners[0])
  let scaled = rotatedMark.resized(by: 1.5, fixedCorner: 0)
  let scaledFixed = scaled.rotatedPoint(scaled.corners[0])
  assert(hypot(fixed.x - scaledFixed.x, fixed.y - scaledFixed.y) < 0.001 && abs(scaled.bounds.width - 300) < 0.001)
  transformCanvas.undoChange()
  assert(transformCanvas.marks[0].rotation == 0)
  // Legacy sidecars omit rotation; new ones preserve transformations.
  var legacyMark = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rectangle)) as! [String: Any]
  legacyMark.removeValue(forKey: "rotation")
  let migrated = try JSONDecoder().decode(Mark.self, from: JSONSerialization.data(withJSONObject: legacyMark))
  assert(migrated.rotation == 0)
  let closeEditor = AnnotationEditor()
  closeEditor.canvas = transformCanvas
  closeEditor.recordInitialState()
  var asked = 0
  assert(
    closeEditor.requestedCloseChoice(confirm: {
      asked += 1
      return .save
    }) == .discard && asked == 0)
  transformCanvas.marks[0].rotation = .pi / 2
  assert(
    closeEditor.hasUnsavedChanges
      && closeEditor.requestedCloseChoice(confirm: {
        asked += 1
        return .cancel
      }) == .cancel && asked == 1)
  assert(
    closeEditor.requestedCloseChoice(confirm: { .save }) == .save
      && closeEditor.requestedCloseChoice(confirm: { .discard }) == .discard)
  let cleanPNG = NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
  let transformedFile = root.appendingPathComponent("transformed.png")
  try cleanPNG.write(to: transformedFile)
  closeEditor.baseData = cleanPNG
  closeEditor.workingURL = transformedFile
  // Force sidecar write failure after PNG creation; the original PNG must be restored.
  try fm.createDirectory(at: annotationSidecar(transformedFile), withIntermediateDirectories: true)
  do {
    try closeEditor.saveWorkingImage()
    assertionFailure("Sidecar directory should reject file write")
  } catch {}
  let rolledBack = try Data(contentsOf: transformedFile)
  assert(rolledBack == cleanPNG && closeEditor.hasUnsavedChanges)
  try fm.removeItem(at: annotationSidecar(transformedFile))
  try closeEditor.saveWorkingImage()
  let transformedDoc = try JSONDecoder().decode(
    AnnotationDocument.self, from: Data(contentsOf: annotationSidecar(transformedFile)))
  assert(abs(transformedDoc.marks[0].rotation - .pi / 2) < 0.001)
  closeEditor.recordInitialState()
  assert(!closeEditor.hasUnsavedChanges)
  transformCanvas.applyCrop(NSRect(x: 20, y: 20, width: 300, height: 200))
  assert(closeEditor.hasUnsavedChanges)
  transformCanvas.undoChange()
  assert(!closeEditor.hasUnsavedChanges)
  transformCanvas.marks = [
    Mark(
      tool: .text, points: [NSPoint(x: 180, y: 170)], color: .red, width: 4, text: "Rotate text", bold: false,
      italic: false, underline: false, fontSize: 28, rotation: .pi / 6)
  ]
  transformCanvas.choose(0)
  let rotatedInactive = redInkBounds(transformCanvas, "rotated-inactive")
  transformCanvas.startText(0)
  canvasPanel.makeFirstResponder(nil)
  let rotatedActive = redInkBounds(transformCanvas, "rotated-active")
  print("Rotated text: inactive=\(rotatedInactive) active=\(rotatedActive)")
  fflush(stdout)
  assert(
    abs(rotatedInactive.minX - rotatedActive.minX) <= 2 && abs(rotatedInactive.minY - rotatedActive.minY) <= 2
      && abs(rotatedInactive.width - rotatedActive.width) <= 2
      && abs(rotatedInactive.height - rotatedActive.height) <= 2)
  transformCanvas.finishText()
  let textBefore = transformCanvas.marks[0]
  let textCorners = transformCanvas.selectionCorners(textBefore)
  let textCorner = textCorners[1]
  for index in [0, 2, 3] { assert(transformCanvas.transformHandle(at: textCorners[index], for: textBefore) == nil) }
  let narrowPoint = NSPoint(
    x: textCorner.x - 80 * cos(textBefore.rotation), y: textCorner.y - 80 * sin(textBefore.rotation))
  transformCanvas.mouseDown(with: transformEvent(.leftMouseDown, textCorner))
  transformCanvas.mouseDragged(with: transformEvent(.leftMouseDragged, narrowPoint))
  transformCanvas.mouseUp(with: transformEvent(.leftMouseUp, narrowPoint))
  let narrow = transformCanvas.marks[0]
  assert(
    narrow.fontSize == textBefore.fontSize && narrow.rotation == textBefore.rotation
      && narrow.bounds.height > textBefore.bounds.height)
  let anchor = textBefore.rotatedPoint(textBefore.corners[3])
  let narrowAnchor = narrow.rotatedPoint(narrow.corners[3])
  assert(hypot(anchor.x - narrowAnchor.x, anchor.y - narrowAnchor.y) < 0.001)
  let wide = narrow.resizingText(by: NSPoint(x: 250 - narrow.bounds.width, y: 0))
  let decodedText = try JSONDecoder().decode(Mark.self, from: JSONEncoder().encode(wide))
  assert(
    decodedText.textWidth == 250 && decodedText.fontSize == narrow.fontSize
      && decodedText.bounds.height < narrow.bounds.height)
  transformCanvas.marks[0] = wide
  let bottomRight = transformCanvas.selectionCorners(wide)[1]
  let down = NSPoint(x: bottomRight.x + 60 * sin(wide.rotation), y: bottomRight.y - 60 * cos(wide.rotation))
  transformCanvas.mouseDown(with: transformEvent(.leftMouseDown, bottomRight))
  transformCanvas.mouseDragged(with: transformEvent(.leftMouseDragged, down))
  transformCanvas.mouseUp(with: transformEvent(.leftMouseUp, down))
  let tall = transformCanvas.marks[0]
  let tallAnchor = tall.rotatedPoint(tall.corners[3])
  assert(
    abs(tall.bounds.height - wide.bounds.height - 60) < 0.001 && abs(tall.bounds.width - wide.bounds.width) < 0.001)
  assert(hypot(anchor.x - tallAnchor.x, anchor.y - tallAnchor.y) < 0.001 && tall.fontSize == wide.fontSize)
  let decodedTall = try JSONDecoder().decode(Mark.self, from: JSONEncoder().encode(tall))
  assert(decodedTall.bounds == tall.bounds)
  transformCanvas.undoChange()
  transformCanvas.undoChange()
  assert(transformCanvas.marks[0].textWidth == nil)
  print("PASS: text box wrapping, unchanged font size, rotated corner anchoring, persistence and undo")
  transformCanvas.removeFromSuperview()
  print(
    "PASS: corner resizing, rotation handle, rotated hit testing, undo, saved transforms, legacy migration and dirty-close decisions"
  )
  for factor in [CGFloat(1), 0.5] {
    interactive.viewport = NSRect(x: 0, y: 0, width: 600, height: 400)
    interactive.frame.size = NSSize(width: 600 * factor, height: 400 * factor)
    interactive.marks = [
      Mark(
        tool: .text, points: [NSPoint(x: 120, y: 140)], color: .red, width: 4, text: "Hgj Text", bold: false,
        italic: false, underline: false, fontSize: 28)
    ]
    interactive.tool = .text
    interactive.choose(0)
    assert(interactive.toolCursor === NSCursor.iBeam)
    let inactive = redInkBounds(interactive, "inactive-\(factor)")
    interactive.startText(0)
    canvasPanel.makeFirstResponder(interactive)
    assert(
      interactive.inline != nil && !interactive.inline!.drawsBackground && !interactive.inline!.mouseDownCanMoveWindow
        && interactive.inline!.textContainerInset == .zero)
    let active = redInkBounds(interactive, "active-\(factor)")
    print("Text geometry \(factor): inactive=\(inactive) active=\(active)")
    fflush(stdout)
    assert(
      abs(inactive.minX - active.minX) <= 2 && abs(inactive.minY - active.minY) <= 2
        && abs(inactive.width - active.width) <= 2 && abs(inactive.height - active.height) <= 2)
    let editor = AnnotationEditor()
    editor.canvas = interactive
    editor.width = AnnotationToolButton()
    editor.size = AnnotationToolButton()
    for index in 0..<3 {
      let button = AnnotationToolButton()
      button.tag = index
      button.setButtonType(.toggle)
      button.target = editor
      button.action = #selector(AnnotationEditor.changeText(_:))
      editor.styleButtons.append(button)
    }
    editor.window = canvasPanel
    editor.size.frame = NSRect(x: 16, y: 380, width: 36, height: 34)
    editor.width.frame = NSRect(x: 60, y: 380, width: 36, height: 34)
    canvasPanel.contentView!.addSubview(editor.size)
    canvasPanel.contentView!.addSubview(editor.width)
    // Activate the real value buttons inside nested AppKit modal loops.
    // performClick avoids relying on the physical mouse location for offscreen controls.
    var pickerClicked = false
    editor.onValuePickerPresented = { popup, buttons in
      popup.setFrameOrigin(NSPoint(x: -10000, y: -10000))
      let button = buttons[4]
      let click = Timer(timeInterval: 0.05, repeats: false) { _ in
        // The modal loop must leave the panel under its button instead of centering it.
        assert(popup.frame.origin == NSPoint(x: -10000, y: -10000), "value picker moved to \(popup.frame.origin)")
        button.performClick(nil)
        pickerClicked = true
      }
      RunLoop.main.add(click, forMode: .modalPanel)
    }
    if interactiveUITests {
      let exercise = Timer(timeInterval: 0.05, repeats: false) { _ in
        editor.sizeMenu()
        NSApp.stopModal()
      }
      RunLoop.main.add(exercise, forMode: .modalPanel)
      let timeout = Timer(timeInterval: 3, repeats: false) { _ in NSApp.abortModal() }
      RunLoop.main.add(timeout, forMode: .modalPanel)
      canvasPanel.makeFirstResponder(nil)
      canvasPanel.setFrameOrigin(NSPoint(x: -11000, y: -11000))
      NSApp.runModal(for: canvasPanel)
      canvasPanel.orderOut(nil)
      timeout.invalidate()
      assert(pickerClicked && interactive.marks[0].fontSize == 48 && interactive.inline!.font!.pointSize == 48)
    } else {
      interactive.fontSize = 48
      interactive.updateSelected()
      editor.sync()
    }
    editor.styleButtons[0].performClick(nil)
    assert(
      interactive.marks[0].bold && NSFontManager.shared.traits(of: interactive.inline!.font!).contains(.boldFontMask))
    editor.styleButtons[1].performClick(nil)
    editor.styleButtons[2].performClick(nil)
    assert(interactive.marks[0].italic && interactive.marks[0].underline)
    let styledActive = redInkBounds(interactive, "styled-active-\(factor)")
    interactive.finishText()
    assert(
      interactive.marks[0].text == "Hgj Text" && interactive.marks[0].fontSize == 48 && interactive.tool == .select)
    let styledInactive = redInkBounds(interactive, "styled-inactive-\(factor)")
    assert(
      abs(styledActive.minX - styledInactive.minX) <= 2 && abs(styledActive.minY - styledInactive.minY) <= 2
        && abs(styledActive.width - styledInactive.width) <= 2 && abs(styledActive.height - styledInactive.height) <= 2)
    let strokeCanvas = DrawingView(image: image, frame: NSRect(x: 0, y: 0, width: 600, height: 400))
    canvasPanel.contentView!.addSubview(strokeCanvas)
    strokeCanvas.marks = [rectangle]
    strokeCanvas.choose(0)
    editor.canvas = strokeCanvas
    editor.sync()
    pickerClicked = false
    canvasPanel.makeFirstResponder(nil)
    if interactiveUITests {
      let widthExercise = Timer(timeInterval: 0.05, repeats: false) { _ in
        editor.widthMenu()
        NSApp.stopModal()
      }
      RunLoop.main.add(widthExercise, forMode: .modalPanel)
      let widthTimeout = Timer(timeInterval: 3, repeats: false) { _ in NSApp.abortModal() }
      RunLoop.main.add(widthTimeout, forMode: .modalPanel)
      NSApp.runModal(for: canvasPanel)
      canvasPanel.orderOut(nil)
      widthTimeout.invalidate()
      assert(pickerClicked && strokeCanvas.marks.first?.width == 10 && strokeCanvas.thickness == 10)
    } else {
      strokeCanvas.thickness = 10
      strokeCanvas.updateSelected()
      assert(strokeCanvas.marks.first?.width == 10)
    }
    strokeCanvas.removeFromSuperview()

  }
}
