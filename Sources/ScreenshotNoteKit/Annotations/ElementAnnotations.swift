import AppKit

// Element annotation: picking a page element from the element map (PROTOCOL.md, "Mapping elements onto the screenshot").

/// Element data stored in the annotation; the number sets the order in the export.
struct ElementInfo: Codable, Equatable {
  var number: Int
  var selector: String
  var tag: String
  var name: String
  var text: String
  /// Video only: key of the element in the `elements.json` sidecar; the annotation follows it (ADR 0007).
  var key: String? = nil
}
/// Selection in progress: the annotation, the current element, the element under the first click and whether the description is confirmed.
struct ActiveElement {
  var mark: Int
  var target: Int
  var origin: Int
  var confirmed = false
}
/// Number and comment text of an annotation: Element has its description in `text`, other shapes in `comment`.
extension Mark {
  var noteNumber: Int? { tool == .element ? element?.number : number }
  var noteText: String { tool == .element ? text : (comment ?? "") }
  /// Number badge: at the start for lines, in the top left corner for other shapes.
  var badgeAnchor: NSPoint {
    [.pen, .arrow].contains(tool) ? (points.first ?? bounds.origin) : NSPoint(x: bounds.minX, y: bounds.maxY)
  }
  var noteLabel: String {
    switch tool {
    case .pen: L("annotations.element.drawing")
    case .arrow: L("annotations.arrow")
    case .ellipse: L("annotations.element.circle")
    case .rectangle: L("annotations.rectangle")
    case .text: L("annotations.text")
    default: "Element"
    }
  }
}
/// Highest annotation number the caption already contains (session opened again).
func highestElementNumber(in caption: String) -> Int {
  let expression = try! NSRegularExpression(
    pattern:
      "^- \\*\\*\\[(\\d{1,6})\\] (?:Element|Kresba|Šipka|Kruh|Rámeček|Text|Drawing|Arrow|Circle|Rectangle)\\*\\*",
    options: [.anchorsMatchLines])
  let ns = caption as NSString
  return expression.matches(in: caption, range: NSRange(location: 0, length: ns.length)).compactMap {
    Int(ns.substring(with: $0.range(at: 1)))
  }.max() ?? 0
}
/// Map element in editor coordinates (image pixels, origin bottom left).
struct ElementTarget: Equatable {
  var index: Int
  var selector: String
  var tag: String
  var name: String
  var text: String
  var depth: Int
  var rect: NSRect
  /// Sidecar key of a video element.
  var key: String? = nil
}

func elementTargets(_ mapped: [MappedElement], imageHeight: CGFloat) -> [ElementTarget] {
  mapped.map {
    ElementTarget(
      index: $0.index, selector: $0.selector, tag: $0.tag, name: $0.name, text: $0.text, depth: $0.depth,
      rect: NSRect(x: $0.rect.minX, y: imageHeight - $0.rect.maxY, width: $0.rect.width, height: $0.rect.height))
  }
}
/// Clips elements to the editor crop and leaves out elements outside it.
func clippedTargets(_ targets: [ElementTarget], to viewport: NSRect) -> [ElementTarget] {
  targets.compactMap { target in
    let rect = target.rect.intersection(viewport)
    guard !rect.isNull, rect.width >= 1, rect.height >= 1 else { return nil }
    var result = target
    result.rect = rect
    return result
  }
}
private func area(_ rect: NSRect) -> CGFloat { rect.width * rect.height }
/// Smallest element under the point; on a tie the deeper one wins.
func smallestElement(at point: NSPoint, in targets: [ElementTarget]) -> ElementTarget? {
  targets.filter { $0.rect.contains(point) }.min {
    area($0.rect) != area($1.rect) ? area($0.rect) < area($1.rect) : $0.depth > $1.depth
  }
}
/// Nearest element that contains the given one; an identical rectangle is a parent only with a smaller depth.
func parentElement(of target: ElementTarget, in targets: [ElementTarget]) -> ElementTarget? {
  targets.filter {
    $0.index != target.index && $0.rect.insetBy(dx: -1, dy: -1).contains(target.rect)
      && ($0.depth < target.depth || area($0.rect) > area(target.rect) + 1)
  }
  .min { area($0.rect) != area($1.rect) ? area($0.rect) < area($1.rect) : $0.depth > $1.depth }
}
/// Moves the stored capture region to the cropped part of the image, so the map still fits after export.
func croppedCapture(_ capture: CaptureGeometry, crop: NSRect) -> CaptureGeometry {
  let scale = capture.imageScale
  let height = capture.rect.height * scale
  var result = capture
  result.rect = CGRect(
    x: capture.rect.minX + crop.minX / scale, y: capture.rect.minY + (height - crop.maxY) / scale,
    width: crop.width / scale, height: crop.height / scale)
  return result
}

// MARK: Export

private struct ElementSidecar: Decodable {
  var marks: [Mark]
  var crop: NSRect
}
private func flattened(_ value: String, limit: Int) -> String {
  let words = value.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
  return words.count > limit ? String(words.prefix(limit - 1)) + "…" : words
}
private func escapedMarkdown(_ value: String) -> String {
  var result = ""
  for c in value {
    if "\\`*_[]()<>!#|~".contains(c) { result.append("\\") }
    result.append(c)
  }
  return result
}
private func codeSpan(_ value: String) -> String {
  var run = 0
  var longest = 0
  for c in value {
    run = c == "`" ? run + 1 : 0
    longest = max(longest, run)
  }
  let fence = String(repeating: "`", count: longest + 1)
  let pad = value.hasPrefix("`") || value.hasSuffix("`") ? " " : ""
  return fence + pad + value + pad + fence
}
/// The comment is user text; an image link in it is escaped, otherwise reopening would take it as a screenshot.
/// A multi-line comment continues with indented lines of the same list item.
private func safeNote(_ value: String) -> String {
  // The input is limited first; the result is measured only after rendering (line indents add bytes).
  var limited = value
  if limited.utf8.count > 90_000 {
    var bytes = 0
    limited =
      String(
        limited.prefix {
          bytes += $0.utf8.count
          return bytes <= 89_990
        }) + "…"
  }
  let lines = limited.components(separatedBy: .newlines).map { line -> String in
    let text = line.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    return imageLinks(text).isEmpty ? text : escapedMarkdown(text)
  }
  let rendered = lines.reduce(into: [String]()) { if !($1.isEmpty && ($0.last?.isEmpty ?? true)) { $0.append($1) } }
    .joined(separator: "\n").trimmingCharacters(in: .newlines).replacingOccurrences(of: "\n", with: "\n  ")
  guard rendered.utf8.count > 90_000 else { return rendered }
  var bytes = 0
  return String(
    rendered.prefix {
      bytes += $0.utf8.count
      return bytes <= 89_990
    }) + "…"
}
/// Hidden position of the annotation in the exported image: fractions of width and height, origin top left.
/// Markdown does not show an HTML comment; the web uses it to highlight the spot on the image.
func areaMarker(_ mark: Mark, crop: NSRect) -> String {
  let rect = mark.rotatedBounds.intersection(crop)
  guard !rect.isNull, crop.width > 0, crop.height > 0 else { return "" }
  return String(
    format: " <!-- sn:area %.4f,%.4f,%.4f,%.4f -->", (rect.minX - crop.minX) / crop.width,
    (crop.maxY - rect.maxY) / crop.height, rect.width / crop.width, rect.height / crop.height)
}
/// Hidden element key of a bound video annotation, right after `sn:area` (ADR 0007); the web follows the element with it.
func trackMarker(_ mark: Mark) -> String {
  guard let key = mark.element?.key, VideoElementLimits.isKey(key) else { return "" }
  return " <!-- sn:track \(key) -->"
}
/// Text without the hidden annotation positions and element keys; the export must match the web (stripAreas).
func stripAreas(_ text: String) -> String {
  guard text.contains("<!-- sn:") else { return text }
  return text.replacingOccurrences(of: " ?<!-- sn:area [0-9.,]{1,60} -->", with: "", options: .regularExpression)
    .replacingOccurrences(of: " ?<!-- sn:track \(VideoElementLimits.key) -->", with: "", options: .regularExpression)
}
/// Selector and name of an Element line as they follow its number and markers, "" without both.
private func elementPageData(_ info: ElementInfo, names: Bool) -> String {
  // The selector must not look like an image link, otherwise reopening the session would take it as a screenshot.
  var selector = flattened(info.selector, limit: 300)
  if !imageLinks(selector).isEmpty {
    selector = flattened(info.tag, limit: 40)
    if !imageLinks(selector).isEmpty { selector = "" }
  }
  let label = names ? flattened(info.name.isEmpty ? info.text : info.name, limit: 80) : ""
  return (selector.isEmpty ? "" : " " + codeSpan(selector))
    + (label.isEmpty ? "" : " „" + escapedMarkdown(label) + "“")
}
/// What the caption of an image can have about page elements, with the name or without it (covered element, names not
/// allowed); `withoutPageData` takes it out again.
func captionPageData(_ image: URL) -> [String] {
  annotationMarks(image).compactMap(\.element).flatMap { info in
    [true, false].map { elementPageData(info, names: $0) }
  }.filter { !$0.isEmpty }
}
/// A caption waiting in the outbox without the selectors and names of its Element lines; numbers, markers and comments stay.
func withoutPageData(_ caption: String, _ pageData: [String]) -> String {
  pageData.reduce(caption) {
    $0.replacingOccurrences(
      of: #"(?m)^(- \*\*\[\d+\] Element\*\*(?: <!-- sn:[^>]* -->)*)"# + NSRegularExpression.escapedPattern(for: $1)
        + "(?=: |$)", with: "$1", options: .regularExpression)
  }
}
/// Lines `- **[1] Element** `selector` „name“: description` and `- **[2] Rectangle**: comment` sorted by number; leaves out annotations outside the crop.
/// With `areas` every line gets the annotation's hidden position (cloud); with `track` also the element key of a bound
/// video annotation, only when its element sidecar goes out too. Without `names` the selector stays alone.
func elementMarkdownLines(
  _ marks: [Mark], crop: NSRect?, pageData: Bool = true, names: Bool = true, areas: Bool = false, track: Bool = false
) -> String {
  let covers = coveredAreas(marks)
  return marks.compactMap { mark -> (Int, String)? in
    if let crop, mark.bounds.intersection(crop).isNull { return nil }
    if mark.tool != .element, let number = mark.number {
      let note = safeNote(mark.comment ?? "")
      guard !note.isEmpty else { return nil }
      return (
        number,
        "- **[\(number)] \(mark.noteLabel)**" + (areas && crop != nil ? areaMarker(mark, crop: crop!) : "") + ": "
          + note
      )
    }
    guard mark.tool == .element, let info = mark.element else { return nil }
    let covered = covers.contains { $0.intersects(mark.bounds) }
    let note = safeNote(mark.text)
    let area = areas && crop != nil ? areaMarker(mark, crop: crop!) : ""
    var line = "- **[\(info.number)] Element**" + area + (area.isEmpty || !track ? "" : trackMarker(mark))
    if pageData { line += elementPageData(info, names: names && !covered) }
    if !note.isEmpty { line += ": " + note }
    return (info.number, line)
  }.sorted { $0.0 < $1.0 }.map { $0.1 }.joined(separator: "\n")
}
/// Editable annotations of a working-copy image; empty without them.
func annotationMarks(_ image: URL) -> [Mark] {
  (try? Data(contentsOf: annotationSidecar(image))).flatMap {
    try? JSONDecoder().decode(ElementSidecar.self, from: $0)
  }?.marks ?? []
}
/// Annotation notes of a working-copy image (shape comments and texts), for session search.
func annotationNotes(_ image: URL) -> String {
  annotationMarks(image).flatMap { [$0.comment ?? "", $0.text] }.filter { !$0.isEmpty }.joined(separator: "\n")
}
/// Image caption with the Element annotation lines from the working copy of the annotations.
/// Without `pageData` it leaves out the selector and the page text, without `names` only the text.
func captionWithElements(
  _ note: String, image: URL, pageData: Bool = true, names: Bool = true, areas: Bool = false, track: Bool = false
) -> String {
  guard let data = try? Data(contentsOf: annotationSidecar(image)),
    let document = try? JSONDecoder().decode(ElementSidecar.self, from: data)
  else { return note }
  return [
    note,
    elementMarkdownLines(
      document.marks, crop: document.crop, pageData: pageData, names: names, areas: areas, track: track),
  ].filter {
    !$0.isEmpty
  }.joined(separator: "\n\n")
}
/// What filled shapes hide, outline included.
private func coveredAreas(_ marks: [Mark]) -> [NSRect] {
  marks.filter(\.filled).map { $0.rotatedBounds.insetBy(dx: -$0.width / 2, dy: -$0.width / 2) }
}
/// Pixels of an encoded image.
private func pixelBounds(_ image: Data) -> NSRect? {
  guard let source = CGImageSourceCreateWithData(image as CFData, nil),
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
    let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
    let height = properties[kCGImagePropertyPixelHeight] as? CGFloat
  else { return nil }
  return NSRect(x: 0, y: 0, width: width, height: height)
}
/// The context without the names and texts of page elements that the saved image does not show whole: touched by a filled
/// shape or cut by the crop. An element whose place is not known loses them too. Nil when the file cannot be cleaned.
/// `data` still has the `capture` of the whole image (before `adjustContextCapture`).
func withoutHiddenElementText(_ data: Data, annotations: URL) -> Data? {
  guard fm.fileExists(atPath: annotations.path) else { return data }
  guard let document = try? JSONDecoder().decode(AnnotationDocument.self, from: Data(contentsOf: annotations)),
    var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  else {
    contextLog.error("context left out, its annotations or data cannot be read")
    return nil
  }
  guard let stored = object["elements"] else { return data }
  let capture = CaptureGeometry(json: object["capture"])
  let captured = capture.map {
    NSRect(x: 0, y: 0, width: $0.rect.width * $0.imageScale, height: $0.rect.height * $0.imageScale)
  }
  let covers = coveredAreas(document.marks)
  let full = pixelBounds(document.base) ?? captured
  let kept = document.crop.insetBy(dx: -0.5, dy: -0.5)
  if covers.isEmpty, let full, kept.contains(full) { return data }
  guard let elements = stored as? [[String: Any]] else {
    contextLog.error("context left out, its elements cannot be read")
    return nil
  }
  // Like the editor: the geometry of an image of another size says nothing about this one.
  let placed =
    if let capture, let captured, let full, abs(full.width - captured.width) <= 1,
      abs(full.height - captured.height) <= 1
    { elementTargets(mapElements(object, capture: capture), imageHeight: full.height) } else { [ElementTarget]() }
  let readable = Set(
    placed.filter { element in
      kept.contains(element.rect) && !covers.contains { $0.intersects(element.rect) }
    }.map(\.index))
  object["elements"] = elements.enumerated().map { index, element in
    readable.contains(index) ? element : element.filter { $0.key != "name" && $0.key != "text" }
  }
  var result: Data?
  bestEffort("context without hidden texts") {
    result = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
  }
  return result
}
/// After a crop in the editor, rewrites `capture` in the exported context to the cropped part.
func adjustContextCapture(_ contextFile: URL, annotations: URL) {
  guard let data = try? Data(contentsOf: annotations),
    let document = try? JSONDecoder().decode(ElementSidecar.self, from: data),
    let raw = try? boundedData(contextFile, max: maxContextBytes),
    var object = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
    let capture = CaptureGeometry(json: object["capture"])
  else { return }
  let full = NSRect(
    x: 0, y: 0, width: capture.rect.width * capture.imageScale, height: capture.rect.height * capture.imageScale)
  guard
    abs(document.crop.minX - full.minX) > 0.5 || abs(document.crop.minY - full.minY) > 0.5
      || abs(document.crop.width - full.width) > 0.5 || abs(document.crop.height - full.height) > 0.5,
    full.insetBy(dx: -0.5, dy: -0.5).contains(document.crop)
  else { return }
  object["capture"] = croppedCapture(capture, crop: document.crop).json
  // The new file is created owner-only and then replaces the original.
  let temporary = contextFile.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
  guard let output = try? JSONSerialization.data(withJSONObject: object),
    fm.createFile(atPath: temporary.path, contents: output, attributes: [.posixPermissions: 0o600])
  else { return }
  // replaceItemAt takes over the original file's permissions, so they are set again.
  if (try? fm.replaceItemAt(contextFile, withItemAt: temporary)) == nil {
    try? fm.removeItem(at: temporary)
    return
  }
  try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: contextFile.path)
}

// MARK: Editor

extension DrawingView: NSTextFieldDelegate {
  var visibleElements: [ElementTarget] { clippedTargets(elementMap, to: viewport) }
  var nextElementNumber: Int { max(marks.compactMap { $0.noteNumber }.max() ?? 0, firstElementNumber - 1) + 1 }
  func elementMark(_ target: ElementTarget, number: Int) -> Mark {
    var mark = Mark(
      tool: .element, points: [target.rect.origin, NSPoint(x: target.rect.maxX, y: target.rect.maxY)], color: color,
      width: max(2, min(thickness, 6)), text: "", bold: false, italic: false, underline: false, fontSize: fontSize)
    mark.element = ElementInfo(
      number: number, selector: target.selector, tag: target.tag, name: target.name, text: target.text, key: target.key)
    return mark
  }
  func renumberElements() {
    // Elements and commented shapes share one number sequence.
    let order = marks.indices.filter { marks[$0].noteNumber != nil }.sorted {
      marks[$0].noteNumber! < marks[$1].noteNumber!
    }
    for (number, index) in order.enumerated() {
      if marks[index].tool == .element {
        marks[index].element?.number = firstElementNumber + number
      } else {
        marks[index].number = firstElementNumber + number
      }
    }
  }
  /// A click selects the smallest element; another click on the same element, or with ⌥, moves the selection to its parent.
  func elementClick(_ point: NSPoint, parent: Bool) {
    let visible = visibleElements
    let smallest = smallestElement(at: point, in: visible)
    if let active = activeElement, marks.indices.contains(active.mark), marks[active.mark].tool == .element,
      let current = visible.first(where: { $0.index == active.target }), current.rect.contains(point),
      smallest?.index == active.origin || parent
    {
      if let up = parentElement(of: current, in: visible) {
        snapshot()
        let number = marks[active.mark].element?.number ?? nextElementNumber
        let note = marks[active.mark].text
        marks[active.mark] = elementMark(up, number: number)
        marks[active.mark].text = note
        activeElement?.target = up.index
        activeElement?.confirmed = false
      }
      choose(active.mark)
      startElementNote(active.mark)
      return
    }
    guard var target = smallest else {
      activeElement = nil
      choose(nil)
      return
    }
    let origin = target.index
    if parent, let up = parentElement(of: target, in: visible) { target = up }
    snapshot()
    marks.append(elementMark(target, number: nextElementNumber))
    activeElement = ActiveElement(mark: marks.count - 1, target: target.index, origin: origin)
    choose(marks.count - 1)
    startElementNote(marks.count - 1)
  }
  /// Esc cancels the selection in progress; without one it ends the tool.
  func cancelActiveElement() {
    dropElementField()
    if let active = activeElement, !active.confirmed, marks.indices.contains(active.mark),
      marks[active.mark].tool == .element
    {
      snapshot()
      marks.remove(at: active.mark)
      renumberElements()
      choose(nil)
    } else if activeElement == nil {
      tool = .select
    }
    activeElement = nil
    hoverElement = nil
    needsDisplay = true
    changed?()
  }
  func startElementNote(_ index: Int) {
    guard marks.indices.contains(index) else { return }
    commitElementNote()
    let element = marks[index].tool == .element
    let box = NoteEditorBox(
      placeholder: element
        ? L("annotations.element.elementNoteEnterConfirm")
        : L("annotations.element.commentEnterConfirmEmpty"), value: marks[index].noteText)
    box.field.delegate = self
    box.onConfirm = { [weak self] in self?.confirmElementNote() }
    box.onCancel = { [weak self] in self?.cancelNote() }
    box.onResize = { [weak self] in self?.updateElementField() }
    noteButton?.removeFromSuperview()
    noteButton = nil
    noteBox = box
    elementField = box.field
    elementFieldIndex = index
    if let host = noteHost {
      box.embed()
      host.attach(box)
    } else {
      addSubview(box)
      updateElementField()
    }
    window?.makeFirstResponder(box.editor)
  }
  func updateElementField() {
    guard let box = noteBox, box.superview === self, let i = elementFieldIndex, marks.indices.contains(i) else {
      return
    }
    let rect = noteAnchorRect(marks[i])
    let width = min(max(box.expanded ? 360 : 280, rect.width), max(240, bounds.width - 8))
    let height = box.frame.height
    var y = rect.minY - height - 6
    if y < bounds.minY + 4 { y = min(rect.maxY + 6, bounds.maxY - height - 4) }
    box.frame = NSRect(
      x: max(bounds.minX + 4, min(rect.minX, bounds.maxX - width - 4)), y: max(bounds.minY + 4, y), width: width,
      height: height)
  }
  func dropElementField() {
    guard elementField != nil || noteBox != nil else { return }
    closingElementNote = true
    noteBox?.removeFromSuperview()
    noteBox = nil
    elementField = nil
    elementFieldIndex = nil
    closingElementNote = false
    window?.makeFirstResponder(self)
    updateNoteButton()
  }
  /// Esc: for a shape it only closes the comment, for an element it cancels the selection in progress.
  func cancelNote() {
    if let i = elementFieldIndex, marks.indices.contains(i), marks[i].tool != .element {
      dropElementField()
    } else {
      cancelActiveElement()
    }
  }
  /// Enter confirms the description; the selection stays active, so another click moves to the parent.
  func confirmElementNote() {
    commitElementNote()
    activeElement?.confirmed = true
  }
  /// Hit area of an Element annotation: border and badge, so annotations under it can be selected too.
  func elementHit(_ mark: Mark, at point: NSPoint, tolerance: CGFloat) -> Bool {
    let rect = mark.bounds
    let size = badgeSize(mark)
    let band = max(tolerance, mark.width)
    if hypot(point.x - rect.minX, point.y - rect.maxY) <= size / 2 + tolerance { return true }
    return rect.insetBy(dx: -band, dy: -band).contains(point) && !rect.insetBy(dx: band, dy: band).contains(point)
  }
  func commitElementNote() {
    guard !closingElementNote, let box = noteBox, let i = elementFieldIndex else { return }
    let value = box.value.trimmingCharacters(in: .whitespacesAndNewlines)
    dropElementField()
    if marks.indices.contains(i), marks[i].tool == .element, marks[i].text != value {
      snapshot()
      marks[i].text = value
      changed?()
    }
    // A shape's comment gets the next number; an empty one removes the number and the others are renumbered.
    else if marks.indices.contains(i), marks[i].tool != .element, (marks[i].comment ?? "") != value {
      snapshot()
      if value.isEmpty {
        marks[i].comment = nil
        marks[i].number = nil
        renumberElements()
      } else {
        if marks[i].number == nil { marks[i].number = nextElementNumber }
        marks[i].comment = value
      }
      changed?()
    }
    updateNoteButton()
    needsDisplay = true
  }
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard control === elementField else { return false }
    if selector == #selector(NSResponder.insertNewline(_:)) {
      confirmElementNote()
      return true
    }
    if selector == #selector(NSResponder.cancelOperation(_:)) {
      cancelNote()
      return true
    }
    return false
  }

  /// Right click on an annotation: comment also for text, where a double click edits the text itself.
  override func menu(for event: NSEvent) -> NSMenu? {
    guard tool == .select, imageRect.contains(convert(event.locationInWindow, from: nil)), let index = hit(point(event))
    else { return nil }
    finishText()
    choose(index)
    let menu = NSMenu()
    let edit = NSMenuItem(
      title: L("annotations.element.commentEllipsis"), action: #selector(editNoteFromMenu(_:)), keyEquivalent: "")
    edit.target = self
    edit.tag = index
    menu.addItem(edit)
    if marks[index].tool != .element, marks[index].number != nil {
      let remove = NSMenuItem(
        title: L("annotations.element.removeComment"), action: #selector(removeNoteFromMenu(_:)), keyEquivalent: "")
      remove.target = self
      remove.tag = index
      menu.addItem(remove)
    }
    return menu
  }
  @objc func editNoteFromMenu(_ sender: NSMenuItem) { startElementNote(sender.tag) }
  @objc func removeNoteFromMenu(_ sender: NSMenuItem) {
    guard marks.indices.contains(sender.tag), marks[sender.tag].tool != .element else { return }
    snapshot()
    marks[sender.tag].comment = nil
    marks[sender.tag].number = nil
    renumberElements()
    needsDisplay = true
    changed?()
  }
  func paintElement(_ mark: Mark) { drawElementMark(mark, viewport: viewport) }
  func paintBadge(_ number: Int, at anchor: NSPoint, mark: Mark) {
    drawBadge(number, at: anchor, mark: mark, viewport: viewport)
  }
  /// Center and size of the circled number in image coordinates (same as paintBadge, before rotation).
  func badgeCircle(_ mark: Mark) -> (center: NSPoint, size: CGFloat)? {
    guard let number = mark.noteNumber, number > 0 else { return nil }
    let anchor: NSPoint
    if mark.tool == .element {
      let rect = mark.bounds.intersection(viewport)
      guard !rect.isNull else { return nil }
      anchor = NSPoint(x: rect.minX, y: rect.maxY)
    } else {
      anchor = mark.badgeAnchor
    }
    let size = badgeSize(mark)
    return (
      NSPoint(
        x: max(viewport.minX + size / 2, min(viewport.maxX - size / 2, anchor.x)),
        y: max(viewport.minY + size / 2, min(viewport.maxY - size / 2, anchor.y))), size
    )
  }
  /// Annotation whose circled number is under the point (topmost first); only visible numbers inside the crop.
  func badgeHit(_ p: NSPoint) -> Int? {
    return marks.indices.reversed().first { i in
      guard i != editingIndex, let mark = placed(marks[i]), let circle = badgeCircle(mark),
        viewport.contains(mark.rotatedPoint(circle.center))
      else { return false }
      let local = mark.unrotatedPoint(p)
      return hypot(local.x - circle.center.x, local.y - circle.center.y) <= circle.size / 2
    }
  }
  /// Target of a click or hover on a number: Select tool only, not while editing text and not on the selected annotation's transform handles.
  func badgeTarget(for event: NSEvent) -> Int? {
    let p = convert(event.locationInWindow, from: nil)
    guard tool == .select, editingIndex == nil, noteBox == nil, imageRect.contains(p) else { return nil }
    if let i = selected, marks.indices.contains(i), marks[i].tool != .element,
      transformHandle(at: p, for: marks[i]) != nil
    {
      return nil
    }
    return badgeHit(imagePoint(p))
  }
  func updateBadgeHover(_ event: NSEvent) { setBadgeHover(badgeTarget(for: event)) }
  /// Highlight, hand cursor and the comment in a tooltip.
  func setBadgeHover(_ index: Int?) {
    let text = index.map { marks[$0].noteText }
    guard index != hoverBadge || (text ?? "") != (toolTip ?? "") else { return }
    hoverBadge = index
    needsDisplay = true
    if index != nil {
      NSCursor.pointingHand.set()
      toolTip = (text ?? "").isEmpty ? nil : text
    } else {
      toolTip = nil
      window?.invalidateCursorRects(for: self)
    }
  }
  /// Ring around the number under the cursor; only in the editor, not drawn into the export.
  func paintBadgeHalo(_ mark: Mark) {
    guard let circle = badgeCircle(mark) else { return }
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
    let radius = circle.size * 0.5 + circle.size * 0.22
    let ring = NSBezierPath(
      ovalIn: NSRect(x: circle.center.x - radius, y: circle.center.y - radius, width: radius * 2, height: radius * 2))
    mark.color.withAlphaComponent(0.25).setFill()
    ring.fill()
    ring.lineWidth = max(2, circle.size * 0.08)
    mark.color.setStroke()
    ring.stroke()
  }
  func drawElementHover() {
    guard tool == .element, let index = hoverElement, let target = visibleElements.first(where: { $0.index == index })
    else { return }
    let rect = displayRect(target.rect)
    AppPalette.accent.withAlphaComponent(0.14).setFill()
    rect.fill()
    let outline = NSBezierPath(rect: rect.insetBy(dx: 0.75, dy: 0.75))
    outline.lineWidth = 1.5
    AppPalette.accent.setStroke()
    outline.stroke()
    let title =
      flattened(
        [target.tag, target.name.isEmpty ? target.text : target.name].filter { !$0.isEmpty }.joined(separator: " · "),
        limit: 60) as NSString
    guard title.length > 0 else { return }
    let attributes: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.white,
    ]
    let size = title.size(withAttributes: attributes)
    var origin = NSPoint(x: max(bounds.minX + 2, min(rect.minX, bounds.maxX - size.width - 10)), y: rect.maxY + 3)
    if origin.y + size.height + 4 > bounds.maxY { origin.y = max(bounds.minY + 2, rect.maxY - size.height - 7) }
    let background = NSRect(x: origin.x, y: origin.y, width: size.width + 8, height: size.height + 4)
    AppPalette.accent.setFill()
    NSBezierPath(roundedRect: background, xRadius: 4, yRadius: 4).fill()
    title.draw(at: NSPoint(x: origin.x + 4, y: origin.y + 2), withAttributes: attributes)
  }
}

// Drawing shared by the canvas and the video layer, which may run off the main thread.

/// Dashed rectangle and number badge; both stay inside the crop.
func drawElementMark(_ mark: Mark, viewport: NSRect) {
  let rect = mark.bounds.intersection(viewport)
  guard !rect.isNull else { return }
  let path = NSBezierPath(rect: rect.insetBy(dx: mark.width / 2, dy: mark.width / 2))
  path.lineWidth = mark.width
  path.setLineDash([mark.width * 3, mark.width * 2], count: 2, phase: 0)
  mark.color.setStroke()
  path.stroke()
  // 0 = a video annotation without a number (its JSON may leave it out).
  guard let number = mark.element?.number, number > 0 else { return }
  drawBadge(number, at: NSPoint(x: rect.minX, y: rect.maxY), mark: mark, viewport: viewport)
}
func badgeDiameter(_ mark: Mark, viewport: NSRect) -> CGFloat {
  max(24, mark.width * 6, round(min(viewport.width, viewport.height) * 0.03))
}
/// Round badge with the annotation number, always fully inside the crop.
func drawBadge(_ number: Int, at anchor: NSPoint, mark: Mark, viewport: NSRect) {
  let size = badgeDiameter(mark, viewport: viewport)
  let x = max(viewport.minX + size / 2, min(viewport.maxX - size / 2, anchor.x))
  let y = max(viewport.minY + size / 2, min(viewport.maxY - size / 2, anchor.y))
  let badge = NSRect(x: x - size / 2, y: y - size / 2, width: size, height: size)
  let ring = NSBezierPath(ovalIn: badge.insetBy(dx: -size * 0.08, dy: -size * 0.08))
  NSColor.white.setFill()
  ring.fill()
  mark.color.setFill()
  NSBezierPath(ovalIn: badge).fill()
  let label = "\(number)" as NSString
  let attributes: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: size * 0.55, weight: .bold), .foregroundColor: NSColor.white,
  ]
  let text = label.size(withAttributes: attributes)
  label.draw(at: NSPoint(x: badge.midX - text.width / 2, y: badge.midY - text.height / 2), withAttributes: attributes)
}
