import AppKit

@testable import ScreenshotNoteKit

// Element annotation: hit-test, parent, crop, document backward compatibility and line export.
@MainActor func elementAnnotationTests() throws {
  func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw BrowserBridgeError(message: message) }
  }
  func near(_ a: CGRect?, _ b: CGRect) -> Bool {
    guard let a else { return false }
    return abs(a.minX - b.minX) < 0.01 && abs(a.minY - b.minY) < 0.01 && abs(a.width - b.width) < 0.01
      && abs(a.height - b.height) < 0.01
  }
  func target(_ index: Int, _ rect: NSRect, depth: Int, selector: String = "", name: String = "") -> ElementTarget {
    ElementTarget(
      index: index, selector: selector.isEmpty ? "#e\(index)" : selector, tag: "div", name: name, text: "",
      depth: depth, rect: rect)
  }

  // Hit-test: the smallest element, the deeper one for an equal rectangle; parent by containment and depth.
  let body = target(0, NSRect(x: 0, y: 0, width: 1000, height: 800), depth: 0)
  let panel = target(1, NSRect(x: 100, y: 100, width: 400, height: 300), depth: 1)
  let button = target(
    2, NSRect(x: 150, y: 150, width: 100, height: 40), depth: 2, selector: "button[data-testid=\"save\"]",
    name: "Uložit")
  let label = target(3, NSRect(x: 150, y: 150, width: 100, height: 40), depth: 3)
  let corner = target(4, NSRect(x: 0, y: 0, width: 50, height: 50), depth: 1)
  let targets = [body, panel, button, label, corner]
  try check(
    smallestElement(at: NSPoint(x: 160, y: 160), in: targets)?.index == 3, "smallest with equal rect prefers deeper")
  try check(smallestElement(at: NSPoint(x: 300, y: 300), in: targets)?.index == 1, "smallest panel")
  try check(smallestElement(at: NSPoint(x: 1200, y: 10), in: targets) == nil, "outside of every element")
  try check(parentElement(of: label, in: targets)?.index == 2, "parent with identical rect")
  try check(
    parentElement(of: button, in: targets)?.index == 1 && parentElement(of: panel, in: targets)?.index == 0
      && parentElement(of: body, in: targets) == nil, "parent chain")
  let flipped = elementTargets(
    [
      MappedElement(
        index: 7, selector: "#a", depth: 1, rect: CGRect(x: 10, y: 20, width: 100, height: 30), tag: "a", name: "Odkaz")
    ], imageHeight: 600)
  try check(
    flipped.count == 1 && near(flipped[0].rect, CGRect(x: 10, y: 550, width: 100, height: 30))
      && flipped[0].name == "Odkaz", "image rect is flipped to editor coordinates")

  // Editor: a click selects the smallest, a repeated click the parent, ⌥ the parent directly, Esc cancels an unfinished selection.
  let canvas = DrawingView(
    image: NSImage(size: NSSize(width: 1000, height: 800)), frame: NSRect(x: 0, y: 0, width: 500, height: 400))
  canvas.elementMap = targets
  canvas.tool = .element
  canvas.elementClick(NSPoint(x: 160, y: 160), parent: false)
  try check(
    canvas.marks.count == 1 && canvas.marks[0].element?.selector == "#e3" && canvas.marks[0].element?.number == 1
      && canvas.elementField != nil, "click selects smallest and opens note")
  canvas.elementField?.stringValue = "Popis"
  canvas.commitElementNote()
  canvas.elementClick(NSPoint(x: 160, y: 160), parent: false)
  try check(
    canvas.marks.count == 1 && canvas.marks[0].element?.selector == button.selector && canvas.marks[0].text == "Popis"
      && canvas.marks[0].element?.number == 1, "repeated click climbs to parent and keeps note")
  canvas.commitElementNote()
  canvas.activeElement = nil
  canvas.elementClick(NSPoint(x: 20, y: 20), parent: true)
  try check(
    canvas.marks.count == 2 && canvas.marks[1].element?.selector == "#e0" && canvas.marks[1].element?.number == 2,
    "option click selects parent")
  canvas.cancelActiveElement()
  try check(
    canvas.marks.count == 1 && canvas.activeElement == nil && canvas.elementField == nil,
    "escape cancels pending element")
  canvas.cancelActiveElement()
  try check(canvas.tool == .select, "escape without selection leaves the tool")
  // After Enter the selection stays for the parent, Esc no longer deletes a confirmed annotation; a click on another child selects a new element.
  canvas.tool = .element
  canvas.marks = []
  canvas.elementClick(NSPoint(x: 300, y: 300), parent: false)
  canvas.confirmElementNote()
  canvas.elementClick(NSPoint(x: 300, y: 300), parent: false)
  try check(
    canvas.marks.count == 1 && canvas.marks[0].element?.selector == "#e0", "click after Enter climbs to the parent")
  canvas.confirmElementNote()
  canvas.elementClick(NSPoint(x: 160, y: 160), parent: false)
  try check(
    canvas.marks.count == 2 && canvas.marks[1].element?.selector == "#e3",
    "click on another child inside the active parent selects it")
  canvas.confirmElementNote()
  canvas.cancelActiveElement()
  try check(canvas.marks.count == 2, "escape keeps a confirmed element")
  try check(
    canvas.hit(NSPoint(x: 500, y: 400)) == nil
      && canvas.hit(NSPoint(x: 999, y: 400)).map { canvas.marks[$0].tool == .element } == true,
    "element hit only on the border")
  // Reopened session: numbers continue from the lines in the caption.
  try check(
    highestElementNumber(in: "Popis\n\n- **[1] Element** `a`\n- **[12] Element**: x\n text - **[99] Element**") == 12,
    "highest element number in caption")
  canvas.marks = []
  canvas.firstElementNumber = 13
  canvas.elementClick(NSPoint(x: 160, y: 160), parent: false)
  try check(canvas.marks.first?.element?.number == 13, "numbering continues after reopened caption")
  canvas.firstElementNumber = 1
  canvas.marks = []
  canvas.activeElement = nil
  canvas.commitElementNote()

  // Crop: elements are trimmed or skipped and the screenshot region shifts.
  let clipped = clippedTargets(targets, to: NSRect(x: 120, y: 0, width: 880, height: 800))
  try check(
    !clipped.contains { $0.index == 4 }
      && near(clipped.first { $0.index == 1 }?.rect, CGRect(x: 120, y: 100, width: 380, height: 300))
      && near(clipped.first { $0.index == 2 }?.rect, button.rect), "crop clips the element map")
  canvas.viewport = NSRect(x: 120, y: 0, width: 880, height: 800)
  try check(
    smallestElement(at: NSPoint(x: 20, y: 20), in: canvas.visibleElements) == nil, "hit-test ignores cropped elements")
  let capture = CaptureGeometry(
    rect: CGRect(x: 0, y: 0, width: 1440, height: 900), backingScale: 2, imageScale: 2,
    window: CGRect(x: 100, y: 50, width: 1000, height: 800))
  let crop = NSRect(x: 200, y: 900, width: 1000, height: 600)
  let moved = croppedCapture(capture, crop: crop)
  try check(
    near(moved.rect, CGRect(x: 100, y: 150, width: 500, height: 300)) && moved.window == capture.window
      && moved.imageScale == 2, "cropped capture rect: \(moved.rect)")
  let page: [String: Any] = [
    "page": [
      "geometry": [
        "devicePixelRatio": 2, "innerWidth": 1000, "innerHeight": 700, "screenX": 0, "screenY": 0, "outerHeight": 0,
        "outerWidth": 1000,
      ]
    ],
    "elements": [["selector": "#a", "tag": "a", "rect": ["x": 10, "y": 20, "width": 100, "height": 30], "depth": 1]],
  ]
  try check(
    near(mapElements(page, capture: moved).first?.rect, CGRect(x: 20, y: 40, width: 200, height: 60)),
    "element map follows the crop")
  let folder = fm.temporaryDirectory.appendingPathComponent(
    "element-annotations-\(UUID().uuidString)", isDirectory: true)
  try fm.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: folder) }
  let image = folder.appendingPathComponent("shot.png")
  let contextFile = contextSidecars(image)[0]
  var stored = page
  stored["capture"] = capture.json
  try JSONSerialization.data(withJSONObject: stored).write(to: contextFile)
  try JSONEncoder().encode(AnnotationDocument(base: Data(), marks: [], crop: crop)).write(to: annotationSidecar(image))
  try check(
    mapElements(contextFile: contextFile, imageSize: CGSize(width: 1000, height: 600)).isEmpty,
    "map is rejected for an image of another size")
  adjustContextCapture(contextFile, annotations: annotationSidecar(image))
  try check(
    near(
      mapElements(contextFile: contextFile, imageSize: CGSize(width: 1000, height: 600)).first?.rect,
      CGRect(x: 20, y: 40, width: 200, height: 60)), "exported context follows the crop")
  try check(
    mapElements(contextFile: contextFile, imageSize: CGSize(width: 2880, height: 1800)).isEmpty,
    "full image no longer matches the cropped context")
  try check(
    ((try fm.attributesOfItem(atPath: contextFile.path))[.posixPermissions] as? NSNumber)?.intValue == 0o600,
    "rewritten context stays private")

  try hiddenElementTextTests(page: page, capture: capture, folder: folder)

  // Codable: a document from an older version without the element field loads, a new one roundtrips without loss.
  let old =
    #"{"base":"","crop":[[0,0],[10,10]],"marks":[{"tool":4,"points":[[1,2]],"rgba":[1,0,0,1],"width":4,"text":"Ahoj","bold":false,"italic":false,"underline":false,"fontSize":28}]}"#
  let decoded = try JSONDecoder().decode(AnnotationDocument.self, from: Data(old.utf8))
  try check(
    decoded.marks.count == 1 && decoded.marks[0].tool == .text && decoded.marks[0].element == nil
      && decoded.marks[0].rotation == 0, "old annotation document decodes")
  var mark = canvas.elementMark(button, number: 3)
  mark.text = "Nic"
  let again = try JSONDecoder().decode(Mark.self, from: JSONEncoder().encode(mark))
  try check(
    again.tool == .element && again.element == mark.element && again.text == "Nic" && near(again.bounds, button.rect),
    "element mark round trip")

  // Export: ordered by number, crop, escaping of page text and a selector similar to an image link.
  func exported(
    _ number: Int, _ rect: NSRect, selector: String, tag: String = "div", name: String = "", text: String = "",
    note: String = ""
  ) -> Mark {
    var mark = Mark(
      tool: .element, points: [rect.origin, NSPoint(x: rect.maxX, y: rect.maxY)], color: .red, width: 2, text: note,
      bold: false, italic: false, underline: false, fontSize: 14)
    mark.element = ElementInfo(number: number, selector: selector, tag: tag, name: name, text: text)
    return mark
  }
  let marks = [
    exported(2, button.rect, selector: "a`b", text: "Hello\n  world"),
    exported(1, button.rect, selector: "button[data-testid=\"save\"]", name: "Uložit", note: "Klik nic\nneudělá"),
    exported(3, NSRect(x: 900, y: 700, width: 50, height: 50), selector: "#out"),
    exported(5, button.rect, selector: "![[assets/a.png]]", tag: "![[assets/b.png]]"),
    exported(4, button.rect, selector: "img[alt=\"![x](assets/evil.png)\"]", tag: "img", name: "![y](assets/z.png)"),
    Mark(
      tool: .rectangle, points: [.zero, NSPoint(x: 5, y: 5)], color: .red, width: 2, text: "", bold: false,
      italic: false, underline: false, fontSize: 14),
  ]
  let lines = elementMarkdownLines(marks, crop: NSRect(x: 0, y: 0, width: 500, height: 500))
  let expected =
    "- **[1] Element** `button[data-testid=\"save\"]` „Uložit“: Klik nic\n  neudělá\n- **[2] Element** ``a`b`` „Hello world“\n- **[4] Element** `img` „\\!\\[y\\]\\(assets/z.png\\)“\n- **[5] Element**"
  try check(lines == expected, "element lines:\n\(lines)")
  try check(imageLinks(lines).isEmpty, "page text cannot create image links")
  try JSONEncoder().encode(
    AnnotationDocument(base: Data(), marks: marks, crop: NSRect(x: 0, y: 0, width: 500, height: 500))
  ).write(to: annotationSidecar(image))
  try check(
    captionWithElements("Popisek", image: image) == "Popisek\n\n" + expected
      && captionWithElements("", image: image) == expected, "caption with elements")
  try check(
    captionWithElements("Jen text", image: folder.appendingPathComponent("missing.png")) == "Jen text",
    "caption without annotations")
  try check(
    captionWithElements("", image: image, pageData: false)
      == "- **[1] Element**: Klik nic\n  neudělá\n- **[2] Element**\n- **[4] Element**\n- **[5] Element**",
    "cloud caption without page data")
  // Position for the web: crop fractions, origin top left, hidden in an HTML comment.
  let area = Mark(
    tool: .rectangle, points: [NSPoint(x: 100, y: 300), NSPoint(x: 200, y: 400)], color: .red, width: 2, text: "",
    bold: false, italic: false, underline: false, fontSize: 14)
  try check(
    areaMarker(area, crop: NSRect(x: 0, y: 0, width: 500, height: 500))
      == " <!-- sn:area 0.2000,0.2000,0.2000,0.2000 -->", "area marker uses top-left fractions")
  try check(
    areaMarker(area, crop: NSRect(x: 0, y: 0, width: 50, height: 50)) == "", "area outside the crop has no marker")
  try check(
    captionWithElements("", image: image, pageData: false, areas: true).hasPrefix("- **[1] Element** <!-- sn:area "),
    "cloud caption carries the area")
  try check(
    stripAreas("- **[1] Rámeček** <!-- sn:area 0.1000,0.2000,0.3000,0.4000 -->: text") == "- **[1] Rámeček**: text",
    "export strips hidden areas")
  // Shape comments: a shared number series with elements; an empty comment removes the number, the others are renumbered.
  let notes = DrawingView(
    image: NSImage(size: NSSize(width: 1000, height: 800)), frame: NSRect(x: 0, y: 0, width: 500, height: 400))
  func shape(_ tool: Tool, _ rect: NSRect) -> Mark {
    Mark(
      tool: tool, points: [rect.origin, NSPoint(x: rect.maxX, y: rect.maxY)], color: .red, width: 3, text: "",
      bold: false, italic: false, underline: false, fontSize: 14)
  }
  notes.marks = [
    shape(.rectangle, NSRect(x: 10, y: 10, width: 100, height: 100)),
    exported(1, NSRect(x: 200, y: 200, width: 50, height: 50), selector: "#a"),
    shape(.arrow, NSRect(x: 300, y: 300, width: 80, height: 20)),
  ]
  func comment(_ index: Int, _ text: String) {
    notes.startElementNote(index)
    notes.elementField?.stringValue = text
    notes.commitElementNote()
  }
  comment(0, "Špatné zarovnání")
  comment(2, "Sem klikni")
  try check(
    notes.marks[0].number == 2 && notes.marks[2].number == 3 && notes.marks[1].element?.number == 1,
    "shape comments continue the element numbering")
  let shapeLines = elementMarkdownLines(notes.marks, crop: nil, pageData: false)
  try check(
    shapeLines == "- **[1] Element**\n- **[2] Rámeček**: Špatné zarovnání\n- **[3] Šipka**: Sem klikni",
    "shape comment lines:\n\(shapeLines)")
  comment(0, "")
  try check(
    notes.marks[0].number == nil && notes.marks[0].comment == nil && notes.marks[2].number == 2,
    "empty comment removes the number and renumbers")
  notes.undoChange()
  try check(notes.marks[0].number == 2 && notes.marks[0].comment == "Špatné zarovnání", "comment removal can be undone")
  let commented = try JSONDecoder().decode(Mark.self, from: JSONEncoder().encode(notes.marks[0]))
  try check(commented.comment == "Špatné zarovnání" && commented.number == 2, "shape comment round trip")
  try check(
    highestElementNumber(in: "- **[1] Element**\n- **[7] Rámeček**: x") == 7, "highest number includes shape comments")
  try check(
    highestElementNumber(in: "- **[9] Krok**\n- **[2] Šipka**: y") == 2, "user list items do not shift numbering")
  notes.marks[0].comment = "viz ![x](assets/a.png)"
  try check(imageLinks(elementMarkdownLines(notes.marks, crop: nil)).isEmpty, "comment cannot create an image link")
  let rendered = notes.png()
  try check(rendered != nil, "export with comment badges renders")
  // Multi-line Markdown: further lines indented under the item, empty lines merged.
  notes.marks[0].comment = "První řádek\n\n\n- bod\n**tučně**"
  notes.marks[0].number = 2
  try check(
    elementMarkdownLines([notes.marks[0]], crop: nil) == "- **[2] Rámeček**: První řádek\n  \n  - bod\n  **tučně**",
    "multi-line comment stays inside its list item")
  // Comment field: expanding carries the text over, confirming takes the expanded content.
  notes.marks[0].comment = "Jeden řádek"
  notes.startElementNote(0)
  try check(notes.noteBox?.expanded == false, "single-line comment opens collapsed")
  notes.noteBox?.field.stringValue = "Krátce"
  notes.noteBox?.toggleExpanded()
  try check(notes.noteBox?.expanded == true && notes.noteBox?.markdown == "Krátce", "expanding keeps the text")
  notes.noteBox?.markdown = "Řádek 1\nŘádek 2"
  notes.confirmElementNote()
  try check(notes.marks[0].comment == "Řádek 1\nŘádek 2" && notes.noteBox == nil, "expanded comment is saved")
  // Collapsing and expanding again keeps the lines; confirming in the collapsed state saves the original text.
  notes.startElementNote(0)
  try check(notes.noteBox?.expanded == true, "multi-line comment opens expanded")
  notes.noteBox?.toggleExpanded()
  try check(
    notes.noteBox?.field.stringValue == "Řádek 1 Řádek 2" && notes.noteBox?.value == "Řádek 1\nŘádek 2",
    "collapsed view keeps the lines")
  notes.noteBox?.toggleExpanded()
  try check(notes.noteBox?.markdown == "Řádek 1\nŘádek 2", "re-expanding restores the lines")
  notes.dropElementField()
  // Undo with the field open discards the unfinished comment and returns the previous step.
  let before = notes.marks.count
  notes.snapshot()
  notes.marks.append(shape(.ellipse, NSRect(x: 0, y: 0, width: 50, height: 50)))
  notes.startElementNote(notes.marks.count - 1)
  notes.noteBox?.field.stringValue = "rozepsané"
  notes.undoChange()
  try check(notes.marks.count == before && notes.noteBox == nil, "undo with an open comment undoes the last change")
  notes.choose(0)
  try check(
    notes.noteButton == nil && notes.noteButtonTitle(notes.marks[0]) == L("annotations.editComment")
      && notes.noteButtonTitle(notes.marks[1]) == L("annotations.addComment"),
    "comment button title follows the comment")
  // Editing the description of an existing element can be undone.
  let undoCanvas = DrawingView(
    image: NSImage(size: NSSize(width: 1000, height: 800)), frame: NSRect(x: 0, y: 0, width: 500, height: 400))
  undoCanvas.marks = [exported(1, button.rect, selector: "#b", note: "Původní")]
  undoCanvas.startElementNote(0)
  undoCanvas.elementField?.stringValue = "Nový"
  undoCanvas.commitElementNote()
  try check(undoCanvas.marks[0].text == "Nový", "note edited")
  undoCanvas.undoChange()
  try check(undoCanvas.marks[0].text == "Původní", "undo restores the element note")
}

// Curved arrow: the arc passes through the middle point, straightening near the middle, and backward compatibility.
@MainActor func curvedArrowTests() throws {
  func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw BrowserBridgeError(message: message) }
  }
  let straight = Mark(
    tool: .arrow, points: [NSPoint(x: 0, y: 0), NSPoint(x: 100, y: 0)], color: .red, width: 3, text: "", bold: false,
    italic: false, underline: false, fontSize: 14)
  try check(
    straight.arrowMid == NSPoint(x: 50, y: 0) && straight.arrowControl == NSPoint(x: 50, y: 0),
    "straight arrow mid and control")
  let bent = straight.bendingArrow(to: NSPoint(x: 50, y: 40), tolerance: 2)
  let half = bent.arrowPoint(0.5)
  try check(
    bent.points.count == 3 && abs(half.x - 50) < 0.001 && abs(half.y - 40) < 0.001, "curve passes through the handle")
  try check(
    bent.bendingArrow(to: NSPoint(x: 51, y: 1), tolerance: 2).points.count == 2, "near the chord the arrow straightens")
  let decoded = try JSONDecoder().decode(Mark.self, from: JSONEncoder().encode(bent))
  try check(decoded.points.count == 3 && decoded.arrowMid == NSPoint(x: 50, y: 40), "bend survives encoding")
  var rotated = straight
  rotated.rotation = .pi / 2
  let ends = [rotated.rotatedPoint(rotated.arrowStart), rotated.rotatedPoint(rotated.arrowEnd)]
  let rebent = rotated.unrotatedArrow.bendingArrow(to: NSPoint(x: 70, y: 20), tolerance: 2)
  try check(
    rebent.rotation == 0 && hypot(rebent.arrowStart.x - ends[0].x, rebent.arrowStart.y - ends[0].y) < 0.001
      && hypot(rebent.arrowEnd.x - ends[1].x, rebent.arrowEnd.y - ends[1].y) < 0.001,
    "bending a rotated arrow keeps its ends")
  let canvas = DrawingView(
    image: NSImage(size: NSSize(width: 200, height: 100)), frame: NSRect(x: 0, y: 0, width: 200, height: 100))
  canvas.marks = [bent]
  try check(
    canvas.hit(NSPoint(x: 50, y: 40)) == 0 && canvas.hit(NSPoint(x: 50, y: 2)) == nil, "hit test follows the curve")
}

// Text at the right edge wraps into the image and moves when the space is under 60 px.
@MainActor func textFitTests() throws {
  func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw BrowserBridgeError(message: message) }
  }
  let canvas = DrawingView(
    image: NSImage(size: NSSize(width: 200, height: 100)), frame: NSRect(x: 0, y: 0, width: 200, height: 100))
  canvas.marks = [
    Mark(
      tool: .text, points: [NSPoint(x: 120, y: 40)], color: .red, width: 3, text: "je to na hovno dlouhý text",
      bold: false, italic: false, underline: false, fontSize: 36)
  ]
  canvas.fitTextToImage(0)
  try check(
    canvas.marks[0].textWidth == 80 && canvas.marks[0].bounds.maxX <= 200.001, "long text wraps inside the image")
  canvas.marks[0].points[0].x = 190
  canvas.marks[0].textWidth = nil
  canvas.fitTextToImage(0)
  try check(canvas.marks[0].points[0].x == 140 && canvas.marks[0].bounds.maxX <= 200.001, "text at the edge moves left")
  canvas.marks[0].text = "ok"
  canvas.marks[0].points[0].x = 10
  canvas.marks[0].textWidth = nil
  canvas.marks[0].fontSize = 14
  canvas.fitTextToImage(0)
  try check(canvas.marks[0].textWidth == nil, "short text keeps natural width")
}

/// Export and upload leave out the texts of elements that a filled shape covers or the crop cuts off.
@MainActor private func hiddenElementTextTests(page: [String: Any], capture: CaptureGeometry, folder: URL) throws {
  func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw BrowserBridgeError(message: message) }
  }
  let rects = ["covered": 20, "touched": 60, "clear": 200, "cut": 600]
  var stored = page
  stored["capture"] = capture.json
  stored["elements"] = rects.sorted { $0.value < $1.value }.map { name, y in
    [
      "selector": "#" + name, "tag": "p", "name": "name " + name, "text": "text " + name, "depth": 1,
      "rect": ["x": 10, "y": y, "width": 100, "height": 30],
    ] as [String: Any]
  }
  let context = try JSONSerialization.data(withJSONObject: stored)
  let places = elementTargets(mapElements(stored, capture: capture), imageHeight: 1800)
  func place(_ name: String) -> NSRect { places.first { $0.selector == "#" + name }!.rect }
  let image = folder.appendingPathComponent("hidden.png")
  func shape(_ rect: NSRect, filled: Bool) -> Mark {
    var mark = Mark(
      tool: .rectangle, points: [rect.origin, NSPoint(x: rect.maxX, y: rect.maxY)], color: .black, width: 4, text: "",
      bold: false, italic: false, underline: false, fontSize: 14)
    mark.filled = filled
    return mark
  }
  func texts(_ marks: [Mark], crop: NSRect, _ data: Data? = nil, base: Data = Data()) throws -> Set<String> {
    try JSONEncoder().encode(AnnotationDocument(base: base, marks: marks, crop: crop))
      .write(to: annotationSidecar(image))
    let output = String(
      decoding: withoutHiddenElementText(data ?? context, annotations: annotationSidecar(image))!, as: UTF8.self)
    for name in rects.keys {
      try check(output.contains("name " + name) == output.contains("text " + name), "name and text go together")
      try check(output.contains("#" + name), "the element itself stays")
    }
    return Set(rects.keys.filter { output.contains("text " + $0) })
  }
  let whole = NSRect(x: 0, y: 0, width: 2880, height: 1800)
  let everything = Set(rects.keys)
  // Over the first element and one pixel into the second.
  let cover = place("covered").union(
    NSRect(x: place("touched").minX, y: place("touched").maxY - 1, width: 10, height: 1))
  try check(try texts([], crop: whole) == everything, "nothing hidden")
  try check(try texts([shape(cover, filled: false)], crop: whole) == everything, "an outline hides nothing")
  try check(try texts([shape(cover, filled: true)], crop: whole) == ["clear", "cut"], "covered texts left out")
  let upper = NSRect(x: 0, y: place("cut").maxY + 10, width: 2880, height: 1800 - place("cut").maxY - 10)
  try check(try texts([], crop: upper) == ["covered", "touched", "clear"], "cropped texts left out")
  let half = NSRect(x: 0, y: place("cut").midY, width: 2880, height: 1800 - place("cut").midY)
  try check(try texts([], crop: half) == ["covered", "touched", "clear"], "a half cropped text left out")
  // Without the place of the page nothing proves that a text is in the picture.
  var unplaced = stored
  unplaced["capture"] = nil
  let unplacedData = try JSONSerialization.data(withJSONObject: unplaced)
  let base = blankPNG(width: 2880, height: 1800)
  try check(
    try texts([shape(cover, filled: true)], crop: whole, unplacedData, base: base).isEmpty, "unknown places lose texts")
  try check(try texts([], crop: upper, unplacedData, base: base).isEmpty, "unknown places lose texts in a crop")
  try check(try texts([], crop: whole, unplacedData, base: base) == everything, "unknown places, nothing hidden")
  // The geometry belongs to another picture.
  try check(
    try texts([shape(cover, filled: true)], crop: whole, base: blankPNG(width: 2000, height: 1000)).isEmpty,
    "places of another picture")
  var damaged = stored
  damaged["elements"] = (stored["elements"] as! [Any]) + ["x"]
  try JSONEncoder().encode(AnnotationDocument(base: base, marks: [shape(cover, filled: true)], crop: whole))
    .write(to: annotationSidecar(image))
  try check(
    withoutHiddenElementText(
      try JSONSerialization.data(withJSONObject: damaged), annotations: annotationSidecar(image)) == nil,
    "damaged elements")
  try Data("{".utf8).write(to: annotationSidecar(image))
  try check(
    withoutHiddenElementText(context, annotations: annotationSidecar(image)) == nil, "unreadable annotations")
  try fm.removeItem(at: annotationSidecar(image))
  try check(withoutHiddenElementText(context, annotations: annotationSidecar(image)) == context, "no annotations")
  try blankPNG(width: 40, height: 40).write(to: image)
  try context.write(to: contextSidecars(image)[0])
  try JSONEncoder().encode(
    AnnotationDocument(base: Data(), marks: [shape(cover, filled: true)], crop: whole)
  ).write(to: annotationSidecar(image))
  // The upload uses it.
  var policy = ContextPolicy()
  policy.includeImageText = false
  let vault = CloudMemoryVault()
  vault.value = cloudFixtureConnection()
  let cloudFolder = UUID()
  CloudContextPolicies.set(policy, for: cloudFolder)
  let cloudTopic = Topic(
    id: "cloud", name: "Cloud", detail: "", folder: "", combined: false, combinedFile: "N.md",
    cloudFolderID: cloudFolder, cloudOwnerID: vault.value!.ownerID, cloudOrigin: vault.value!.endpoint)
  let queue = folder.appendingPathComponent("queue")
  let id = try CloudLibrary(queue: queue, vault: vault, endpoint: CloudEndpoint("https://fixture.invalid")!).enqueue(
    Draft(images: ["hidden.png"], comment: "", title: "T", topic: cloudTopic), root: folder, folders: [cloudTopic])
  let sent = try String(
    contentsOf: queue.appendingPathComponent(id.uuidString.lowercased() + "/1.context.json"), encoding: .utf8)
  try check(!sent.contains("text covered") && sent.contains("text clear"), "covered text uploaded")
  // The export too; it cleans up the working files.
  let target = folder.appendingPathComponent("export", isDirectory: true)
  var topic = Topic(
    id: "hidden", name: "Hidden", detail: "", folder: target.path, combined: false, combinedFile: "N.md")
  topic.contextPolicy = policy
  try finishSession(
    Draft(
      images: ["hidden.png"], comment: "", title: "Hidden", topic: topic,
      contexts: ["hidden.png": "hidden.png.context.json"]), root: folder, folders: [topic])
  let assets = target.appendingPathComponent("assets")
  let name = try fm.contentsOfDirectory(atPath: assets.path).first { $0.hasSuffix(".context.json") }!
  let exported = try String(contentsOf: assets.appendingPathComponent(name), encoding: .utf8)
  try check(
    !exported.contains("text covered") && !exported.contains("name covered") && exported.contains("text clear"),
    "covered text exported")
  // The line of an Element annotation under the shape keeps its number and selector only.
  var element = shape(place("covered"), filled: false)
  element.tool = .element
  element.element = ElementInfo(number: 1, selector: "#covered", tag: "p", name: "name covered", text: "text covered")
  try check(elementMarkdownLines([element], crop: nil).contains("name covered"), "element line")
  try check(
    elementMarkdownLines([element, shape(cover, filled: true)], crop: nil) == "- **[1] Element** `#covered`",
    "covered element line")
  // A folder that stops allowing page data takes the selector out of a waiting caption, also without the name after it.
  let waiting = folder.appendingPathComponent("waiting.png")
  try JSONEncoder().encode(AnnotationDocument(base: base, marks: [element, shape(cover, filled: true)], crop: whole))
    .write(to: annotationSidecar(waiting))
  try check(
    withoutPageData(captionWithElements("", image: waiting), captionPageData(waiting)) == "- **[1] Element**",
    "selector of a covered element kept in a waiting caption")
  print("PASS: texts of page elements under a filled shape or outside the crop stay out of the context")
}
private func blankPNG(width: Int, height: Int) -> Data {
  NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!.representation(
      using: .png, properties: [:])!
}
