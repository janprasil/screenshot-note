import AppKit

// Annotation comment: a floating field over the shape, expandable to multi-line Markdown.

/// Text view of the expanded comment: ⌘Enter confirms, Esc cancels, Enter inserts a line.
final class NoteTextView: NSTextView {
  var onConfirm: (() -> Void)?
  var onCancel: (() -> Void)?
  /// A click into the locked field (text with Markdown) opens the Markdown editor.
  var onLockedClick: (() -> Void)?
  override func mouseDown(with event: NSEvent) {
    if !isEditable, let onLockedClick {
      onLockedClick()
      return
    }
    super.mouseDown(with: event)
  }
  override func resetCursorRects() {
    if !isEditable && onLockedClick != nil {
      addCursorRect(visibleRect, cursor: .pointingHand)
    } else {
      super.resetCursorRects()
    }
  }
  override func keyDown(with event: NSEvent) {
    if event.keyCode == 36 || event.keyCode == 76, event.modifierFlags.contains(.command) {
      onConfirm?()
      return
    }
    if event.keyCode == 53 {
      onCancel?()
      return
    }
    super.keyDown(with: event)
  }
}

/// Floating comment editor: icon, field, expanding to Markdown and confirming.
final class NoteEditorBox: NSView {
  static let collapsedHeight: CGFloat = 34, expandedHeight: CGFloat = 150
  let field = NSTextField(frame: .zero)
  let scroll = NSScrollView(frame: .zero)
  let textView = NoteTextView(frame: .zero)
  let icon = NSImageView(frame: .zero)
  let expandButton = NSButton(frame: .zero)
  let doneButton = NSButton(frame: .zero)
  private(set) var expanded = false
  /// In the editor panel: only the multi-line field over the whole area; the panel provides the controls.
  private(set) var embedded = false
  /// Field in the panel: the same as the screenshot note (4 lines, ≡ opens the Markdown editor).
  private(set) var area: MarkdownTextArea?
  func embed() {
    let text = value
    setExpanded(true)
    embedded = true
    layer?.shadowOpacity = 0
    shadow = nil
    layer?.borderWidth = 0
    layer?.backgroundColor = NSColor.clear.cgColor
    for view in [icon, field, expandButton, doneButton, scroll] as [NSView] { view.isHidden = true }
    scroll.documentView = nil
    let area = MarkdownTextArea(frame: bounds, textView: textView)
    area.autoresizingMask = [.width, .height]
    addSubview(area)
    self.area = area
    area.string = text
    markdown = text
  }
  var onConfirm: (() -> Void)? { didSet { textView.onConfirm = onConfirm } }
  var onCancel: (() -> Void)? { didSet { textView.onCancel = onCancel } }
  var onResize: (() -> Void)?

  init(placeholder: String, value: String) {
    super.init(frame: NSRect(x: 0, y: 0, width: 280, height: Self.collapsedHeight))
    wantsLayer = true
    layer?.cornerRadius = 9
    layer?.borderWidth = 1
    shadow = NSShadow()
    layer?.shadowOpacity = 0.25
    layer?.shadowRadius = 8
    layer?.shadowOffset = NSSize(width: 0, height: -2)
    icon.image = NSImage(systemSymbolName: "text.bubble.fill", accessibilityDescription: nil)
    icon.contentTintColor = AppPalette.accent
    addSubview(icon)
    field.placeholderString = placeholder
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.font = .systemFont(ofSize: 13)
    field.lineBreakMode = .byTruncatingTail
    addSubview(field)
    textView.isRichText = false
    textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    textView.drawsBackground = false
    textView.isAutomaticQuoteSubstitutionEnabled = false
    textView.allowsUndo = true
    textView.textContainerInset = NSSize(width: 2, height: 4)
    textView.isVerticallyResizable = true
    textView.autoresizingMask = [.width]
    textView.textContainer?.widthTracksTextView = true
    scroll.documentView = textView
    scroll.hasVerticalScroller = true
    scroll.drawsBackground = false
    scroll.borderType = .noBorder
    scroll.isHidden = true
    addSubview(scroll)
    for (button, symbol, help, action) in [
      (
        expandButton, "arrow.up.left.and.arrow.down.right", L("annotations.note.expandMultiLineMarkdown"),
        #selector(toggleExpanded)
      ), (doneButton, "checkmark.circle.fill", L("annotations.note.confirmCommentEnterEnter"), #selector(confirm)),
    ] as [(NSButton, String, String, Selector)] {
      button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)
      button.isBordered = false
      button.toolTip = help
      button.target = self
      button.action = action
      button.contentTintColor = AppPalette.accent
      addSubview(button)
    }
    fullText = value
    collapsedDisplay = Self.oneLine(value)
    field.stringValue = collapsedDisplay
    if value.contains("\n") { setExpanded(true) }
    updateColors()
    layoutParts()
  }
  required init?(coder: NSCoder) { nil }
  // A click into the field's area (outside its controls) must not fall through to the canvas, which would close the comment.
  override func mouseDown(with event: NSEvent) {
    if embedded { return }
    window?.makeFirstResponder(editor)
  }
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    updateColors()
  }
  private func updateColors() {
    if embedded { return }
    effectiveAppearance.performAsCurrentDrawingAppearance {
      self.layer?.backgroundColor = AppPalette.paper.cgColor
      self.layer?.borderColor = AppPalette.accent.withAlphaComponent(0.55).cgColor
    }
  }
  /// Text of the expanded editor; while out of a window it is kept aside (NSTextView without a window reaches for input methods).
  private var detachedText = ""
  /// The collapsed field shows multi-line text on one line; if the field is unchanged, the original text with its lines is saved.
  private var fullText = "", collapsedDisplay = ""
  static func oneLine(_ text: String) -> String {
    text.components(separatedBy: .newlines).filter { !$0.isEmpty }.joined(separator: " ")
  }
  var markdown: String {
    get { area?.string ?? (window == nil ? detachedText : textView.string) }
    set {
      detachedText = newValue
      if let area { area.string = newValue } else if window != nil { textView.string = newValue }
    }
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil, area == nil, expanded, textView.string != detachedText { textView.string = detachedText }
  }
  /// Current text: from the expanded editor, otherwise from the one-line field.
  var value: String { expanded ? markdown : (field.stringValue == collapsedDisplay ? fullText : field.stringValue) }
  var editor: NSView { expanded ? textView : field }
  @objc func toggleExpanded() {
    setExpanded(!expanded)
    window?.makeFirstResponder(editor)
    onResize?()
  }
  @objc func confirm() { onConfirm?() }
  func setExpanded(_ value: Bool) {
    if value == expanded { return }
    if value {
      markdown = field.stringValue == collapsedDisplay ? fullText : field.stringValue
    } else {
      fullText = markdown
      collapsedDisplay = Self.oneLine(fullText)
      field.stringValue = collapsedDisplay
    }
    expanded = value
    field.isHidden = value
    scroll.isHidden = !value
    expandButton.image = NSImage(
      systemSymbolName: value ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
      accessibilityDescription: nil)
    expandButton.toolTip = value ? L("annotations.note.collapseOneLine") : L("annotations.note.expandMultiLineMarkdown")
    setFrameSize(NSSize(width: frame.width, height: value ? Self.expandedHeight : Self.collapsedHeight))
  }
  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    layoutParts()
  }
  private func layoutParts() {
    let h = bounds.height
    let w = bounds.width
    let top = h - Self.collapsedHeight
    if embedded { return }
    icon.frame = NSRect(x: 9, y: top + 8, width: 18, height: 18)
    doneButton.frame = NSRect(x: w - 30, y: top + 6, width: 22, height: 22)
    expandButton.frame = NSRect(x: w - 54, y: top + 6, width: 22, height: 22)
    field.frame = NSRect(x: 32, y: top + 8, width: max(40, w - 92), height: 18)
    scroll.frame = NSRect(x: 8, y: 8, width: w - 16, height: max(20, h - Self.collapsedHeight - 4))
    if expanded { field.frame.size.width = 0 }
  }
}

extension DrawingView {
  /// Badge size: grows with the image so the number stays readable on large screenshots.
  func badgeSize(_ mark: Mark) -> CGFloat {
    max(24, mark.width * 6, round(min(viewport.width, viewport.height) * 0.03))
  }
  /// The "Comment" button on the shape selected with the Select tool.
  func updateNoteButton() {
    // No button without a window (tests, export).
    noteHost?.refresh()
    guard window != nil, noteHost == nil, tool == .select, elementField == nil, editingIndex == nil, let i = selected,
      marks.indices.contains(i)
    else {
      noteButton?.removeFromSuperview()
      noteButton = nil
      return
    }
    let button =
      noteButton
      ?? {
        let b = NSButton(title: "", target: self, action: #selector(noteButtonPressed))
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.imagePosition = .imageLeading
        b.font = .systemFont(ofSize: 11, weight: .medium)
        b.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: nil)
        b.contentTintColor = AppPalette.accent
        addSubview(b)
        noteButton = b
        return b
      }()
    button.title = noteButtonTitle(marks[i])
    button.sizeToFit()
    let rect = noteAnchorRect(marks[i])
    var origin = NSPoint(x: rect.maxX - button.frame.width, y: rect.minY - button.frame.height - 6)
    if origin.y < bounds.minY + 4 { origin.y = min(rect.maxY + 6, bounds.maxY - button.frame.height - 4) }
    origin.x = max(bounds.minX + 4, min(origin.x, bounds.maxX - button.frame.width - 4))
    button.setFrameOrigin(origin)
  }
  /// Annotation outline on screen including rotation; neither the button nor the field covers it.
  func noteAnchorRect(_ mark: Mark) -> NSRect {
    let corners = selectionCorners(mark)
    let xs = corners.map(\.x)
    let ys = corners.map(\.y)
    return NSRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!).intersection(
      bounds)
  }
  func noteButtonTitle(_ mark: Mark) -> String {
    mark.noteText.isEmpty ? L("annotations.addComment") : L("annotations.editComment")
  }
  @objc func noteButtonPressed() { if let i = selected { startElementNote(i) } }
}
