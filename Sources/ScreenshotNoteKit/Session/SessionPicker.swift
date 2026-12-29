import AppKit

struct SessionChoice {
  var title: String
  var detail: String
  var images: [URL] = []
  /// Searchable texts by priority (title, note, image notes, annotation notes).
  /// Empty = always shown (New session).
  var search: [String] = []
  /// Why the row cannot be chosen yet (a note waiting for its upload); shown next to the title.
  var waiting: String? = nil
}
/// Rows matching every word of the query (case and diacritics ignored), best first:
/// a word found in an earlier field ranks higher, ties keep the list order, always-shown rows stay on top.
func sessionSearch(_ choices: [SessionChoice], query: String) -> [Int] {
  func fold(_ value: String) -> String {
    value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
  }
  let words = fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
  guard !words.isEmpty else { return Array(choices.indices) }
  return choices.indices.compactMap { i -> (rank: Int, index: Int)? in
    let fields = choices[i].search.map(fold)
    if fields.isEmpty { return (-1, i) }
    guard words.allSatisfy({ word in fields.contains { $0.contains(word) } }) else { return nil }
    return (fields.firstIndex { field in words.contains { field.contains($0) } }!, i)
  }.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }.map(\.index)
}
final class ChoiceRow: AppButton {
  override var isFlipped: Bool { false }
  override func hitTest(_ point: NSPoint) -> NSView? { bounds.contains(convert(point, from: superview)) ? self : nil }
  /// A row that cannot be chosen must not light up like one that can.
  override func mouseEntered(with event: NSEvent) { if isEnabled { super.mouseEntered(with: event) } }
}
final class SessionChoiceDialog: ModalDialog {
  enum Deletion: Equatable { case one(Int), all }
  var selected: Int?
  /// Rows get a delete button and the footer "Delete all"; the caller reads `deletion` when `run` returns nil.
  var deletable = false
  var deletion: Deletion?
  /// The footer gets "New folder"; the caller reads `wantsNewFolder` when `run` returns nil.
  var offersNewFolder = false
  private(set) var wantsNewFolder = false
  var choices: [SessionChoice] = []
  private var scroll: NSScrollView?
  private var current = 0
  func run(title: String, choices: [SessionChoice], current: Int = 0) -> Int? {
    self.choices = choices
    let heights = choices.map { CGFloat($0.images.isEmpty ? 78 : 154) }
    let contentHeight = min(386, max(156, heights.reduce(0, +)))
    let panelHeight = contentHeight + 174
    makeWindow(width: 680, height: panelHeight)
    let view = installDesignRoot(window, headerHeight: 88, showClose: false)
    let searchable = choices.contains { !$0.search.isEmpty }
    view.addSubview(
      designLabel(
        title, NSRect(x: 28, y: panelHeight - 60, width: searchable ? 360 : 624, height: 32), size: 23,
        weight: .semibold))
    if searchable {
      let search = NSSearchField(frame: NSRect(x: 400, y: panelHeight - 58, width: 252, height: 28))
      search.placeholderString = L("common.search")
      search.sendsSearchStringImmediately = true
      search.target = self
      search.action = #selector(filter(_:))
      view.addSubview(search)
      window.initialFirstResponder = search
    }
    let scroll = NSScrollView(frame: NSRect(x: 20, y: 76, width: 640, height: contentHeight))
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.drawsBackground = false
    self.scroll = scroll
    self.current = current
    fill(Array(choices.indices))
    view.addSubview(scroll)
    let cancel = styledButton(
      L("common.cancel"), role: .quiet, frame: NSRect(x: 28, y: 22, width: 100, height: 34), target: self,
      action: #selector(cancel))
    cancel.keyEquivalent = "\u{1b}"
    view.addSubview(cancel)
    if deletable {
      view.addSubview(
        styledButton(
          L("common.deleteAll"), symbol: "trash", role: .quiet, frame: NSRect(x: 492, y: 22, width: 160, height: 34),
          target: self, action: #selector(deleteAll)))
    }
    if offersNewFolder {
      view.addSubview(
        styledButton(
          L("folders.settings.newFolder"), symbol: "plus", frame: NSRect(x: 492, y: 22, width: 160, height: 34),
          target: self, action: #selector(newFolder)))
    }
    presentScreenshotPanel(window)
    guard runModal(export: choices.contains { !$0.images.isEmpty } ? "session-picker" : "configuration-picker") else {
      return nil
    }
    return selected
  }
  @objc func filter(_ sender: NSSearchField) { fill(sessionSearch(choices, query: sender.stringValue)) }
  /// Lays out the given rows (indexes into `choices`); the buttons keep the original index as their tag.
  private func fill(_ visible: [Int]) {
    guard let scroll else { return }
    let heights = visible.map { CGFloat(choices[$0].images.isEmpty ? 78 : 154) }
    let total = max(scroll.contentSize.height, heights.reduce(0, +))
    let document = NSView(frame: NSRect(x: 0, y: 0, width: 620, height: total))
    var top = total
    for (position, i) in visible.enumerated() {
      let choice = choices[i]
      let height = heights[position]
      top -= height
      let row = ChoiceRow(title: "", target: self, action: #selector(choose(_:)))
      row.frame = NSRect(x: 4, y: top + 4, width: 612, height: height - 8)
      row.role = i == current ? .secondary : .quiet
      row.tag = i
      row.isEnabled = choice.waiting == nil
      row.setAccessibilityLabel(
        [choice.title, choice.waiting, choice.detail].compactMap { $0 }.joined(separator: ". "))
      if let waiting = choice.waiting {
        let state = designLabel(
          waiting, NSRect(x: 326, y: row.bounds.height - 32, width: 270, height: 24), size: 11,
          color: AppPalette.secondary)
        state.alignment = .right
        row.addSubview(state)
      }
      row.addSubview(
        designLabel(
          choice.title, NSRect(x: 16, y: row.bounds.height - 32, width: choice.waiting == nil ? 570 : 300, height: 24),
          size: 14,
          weight: .medium))
      row.addSubview(
        designLabel(
          choice.detail.replacingOccurrences(of: "\n", with: " "),
          NSRect(x: 16, y: row.bounds.height - 55, width: 570, height: 20), size: 11, color: AppPalette.secondary))
      if !choice.images.isEmpty {
        for (j, url) in choice.images.prefix(6).enumerated() {
          let image = NSImageView(frame: NSRect(x: 16 + CGFloat(j) * 88, y: 20, width: 80, height: 54))
          image.image = NSImage(contentsOf: url)
          image.imageScaling = .scaleProportionallyUpOrDown
          row.addSubview(image)
        }
        if choice.images.count > 6 {
          row.addSubview(
            designLabel(
              "+\(choice.images.count-6)", NSRect(x: 552, y: 38, width: 42, height: 20), size: 11,
              color: AppPalette.secondary))
        }
      }
      document.addSubview(row)
      // A sibling above the row, not a child: ChoiceRow takes every click inside its bounds.
      if deletable {
        let trash = styledButton(
          "", symbol: "trash", role: .quiet, frame: NSRect(x: 576, y: top + height - 40, width: 28, height: 28),
          target: self, action: #selector(deleteOne(_:)))
        trash.tag = i
        trash.hoverFill = AppPalette.stroke
        trash.toolTip = L("common.delete")
        trash.setAccessibilityLabel(L("common.delete") + ": " + choice.title)
        document.addSubview(trash)
      }
    }
    scroll.documentView = document
    document.scroll(NSPoint(x: 0, y: max(0, total - scroll.contentSize.height)))
  }
  @objc func deleteOne(_ sender: NSButton) {
    deletion = .one(sender.tag)
    NSApp.stopModal()
  }
  @objc func deleteAll() {
    deletion = .all
    NSApp.stopModal()
  }
  @objc func newFolder() {
    wantsNewFolder = true
    NSApp.stopModal()
  }
  @objc func choose(_ sender: NSButton) {
    selected = sender.tag
    NSApp.stopModal()
  }
}
