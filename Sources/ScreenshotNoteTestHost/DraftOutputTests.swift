import AppKit

@testable import ScreenshotNoteKit

// --self-test: drafts, Markdown output, topic sessions, templates and languages.

func draftStagingTests(root: URL) throws {
  var draft = Draft(images: [], comment: "Český komentář\nDruhý řádek", title: "Můj nadpis")
  for n in 1...5 {
    let name = "\(n).png"
    try Data([UInt8(n)]).write(to: root.appendingPathComponent(name))
    draft.images.append(name)
    try stage(draft, root: root)
    let loaded = try readDraft(root)
    assert(loaded.images.count == n && loaded.title == "Můj nadpis")
  }
  let dest = root.appendingPathComponent("output")
  try finish(draft, root: root, dest: dest)
  let md = try fm.contentsOfDirectory(at: dest, includingPropertiesForKeys: nil).first { $0.pathExtension == "md" }!
  let content = try String(contentsOf: md, encoding: .utf8)
  assert(content.contains("# Můj nadpis\n\n# Screenshots\n"))
  assert(content.contains("# Description\n\nČeský komentář"))
  assert(
    content.components(separatedBy: "](<assets/").count == 6 && content.contains("![Screenshot 1](<assets/")
      && !content.contains("![[assets/"))
  let empty = try readDraft(root)
  assert(empty.images.isEmpty)
}

func remoteDraftTests(root: URL) throws {
  // A new session from the iPhone gets its ID up front so the iPhone can find it in the library.
  var remoteDraft = Draft(images: ["remote.png"], comment: "", title: "Z iPhonu")
  remoteDraft.sessionID = UUID().uuidString.lowercased()
  try Data([1]).write(to: root.appendingPathComponent("remote.png"))
  let remoteDest = root.appendingPathComponent("remote-output")
  try finish(remoteDraft, root: root, dest: remoteDest)
  let remoteMarkdown = try fm.contentsOfDirectory(at: remoteDest, includingPropertiesForKeys: nil).first {
    $0.pathExtension == "md"
  }!
  assert(SessionIndex.shared.records(file: remoteMarkdown).map(\.id) == [remoteDraft.sessionID!])
  print("PASS: a session saved from iPhone shots keeps the ID the iPhone chose")
  // Old drafts without a title remain readable.
  try Data("{\"images\":[],\"comment\":\"původní\"}".utf8).write(to: root.appendingPathComponent("draft.json"))
  let old = try readDraft(root)
  assert(old.title == nil)
}

func sessionNamingTests(root: URL) throws {
  assert(filenameFromTitle("Příliš žluťoučký kůň") == "Prilis zlutoucky kun")
  assert(filenameFromTitle("   ") == nil)
  assert(filenameFromTitle("../A/B") == "_A_B")
  let namingRoot = root.appendingPathComponent("naming")
  try fm.createDirectory(at: namingRoot, withIntermediateDirectories: true)
  let namingDest = namingRoot.appendingPathComponent("output")
  for count in [1, 1, 2, 2] {
    var names: [String] = []
    for i in 0..<count {
      let filename = "source_\(i).png"
      try Data([UInt8(count)]).write(to: namingRoot.appendingPathComponent(filename))
      names.append(filename)
    }
    try finish(Draft(images: names, comment: "Test", title: "Český nadpis"), root: namingRoot, dest: namingDest)
  }
  let readable = readableSessionName("Český nadpis", created: Date())
  for filename in [readable + ".md", readable + " 2.md", readable + " 3.md", readable + " 4.md"] {
    assert(fm.fileExists(atPath: namingDest.appendingPathComponent(filename).path))
  }
  let expectedImages = [
    readable + "-1.png", readable + " 2-1.png", readable + " 3-1.png", readable + " 3-2.png", readable + " 4-1.png",
    readable + " 4-2.png",
  ]
  for filename in expectedImages {
    assert(fm.fileExists(atPath: namingDest.appendingPathComponent("assets").appendingPathComponent(filename).path))
  }
  let collisionMD = try String(contentsOf: namingDest.appendingPathComponent(readable + " 4.md"), encoding: .utf8)
  assert(
    collisionMD.contains("assets/" + readable + " 4-1.png") && collisionMD.contains("assets/" + readable + " 4-2.png"))
  print("PASS: title filenames, diacritics, unsafe characters, single/multiple images and independent collisions")
}

func topicSessionTests(root: URL) throws -> (topic: Topic, topicRoot: URL, topicDest: URL) {
  let topicRoot = root.appendingPathComponent("topic-sessions")
  try fm.createDirectory(at: topicRoot, withIntermediateDirectories: true)
  let topicDest = topicRoot.appendingPathComponent("chosen-folder")
  let topic = Topic(
    id: "test", name: "Testovací téma", detail: "Popis", folder: topicDest.path, combined: true,
    combinedFile: "Spolecny.md")
  try fm.createDirectory(at: topicDest, withIntermediateDirectories: true)
  try Data("# Původní obsah\n".utf8).write(to: topicDest.appendingPathComponent("Spolecny.md"))
  for count in [1, 2] {
    var names: [String] = []
    for i in 0..<count {
      let name = "topic-\(i).png"
      names.append(name)
      try Data([UInt8(count)]).write(to: topicRoot.appendingPathComponent(name))
    }
    let session = Draft(images: names, comment: "Relace \(count)", title: "Nadpis", topic: topic)
    try stage(session, root: topicRoot)
    let reloaded = try readDraft(topicRoot)
    assert(reloaded.topic == topic)
    try finishSession(reloaded, root: topicRoot)
  }
  let aggregate = try String(contentsOf: topicDest.appendingPathComponent("Spolecny.md"), encoding: .utf8)
  assert(aggregate.hasPrefix("# Původní obsah") && aggregate.contains("Relace 1") && aggregate.contains("Relace 2"))
  let aggregateFiles = try fm.contentsOfDirectory(at: topicDest, includingPropertiesForKeys: nil)
  assert(aggregateFiles.filter { $0.pathExtension == "md" }.count == 1)
  assert(aggregate.components(separatedBy: "](<assets/").count == 4)
  var separate = topic
  separate.combined = false
  separate.folder = topicRoot.appendingPathComponent("separate").path
  for _ in 0..<2 {
    try Data([1]).write(to: topicRoot.appendingPathComponent("one.png"))
    try finishSession(Draft(images: ["one.png"], comment: "", title: "Stejný", topic: separate), root: topicRoot)
  }
  let separateFiles = try fm.contentsOfDirectory(atPath: separate.folder)
  let same = readableSessionName("Stejný", created: Date())
  assert(separateFiles.contains(same + ".md") && separateFiles.contains(same + " 2.md"))
  return (topic, topicRoot, topicDest)
}

func previousSessionTests(root: URL, topic: Topic, topicDest: URL) throws {
  let savedSessions = try previousSessions(in: topicDest)
  assert(savedSessions.count == 2)
  let prior = savedSessions[0]
  let other = savedSessions[1]
  let editRoot = root.appendingPathComponent("edit-prior")
  try fm.createDirectory(at: editRoot, withIntermediateDirectories: true)
  var priorTarget = prior.target
  var editNames: [String] = []
  for (i, image) in prior.images.enumerated() {
    let local = "old-\(i).png"
    try fm.copyItem(
      at: topicDest.appendingPathComponent("assets").appendingPathComponent(image),
      to: editRoot.appendingPathComponent(local))
    editNames.append(local)
    priorTarget.imported[local] = image
  }
  try Data([42]).write(to: editRoot.appendingPathComponent("added.png"))
  editNames.append("added.png")
  try finishSession(
    Draft(images: editNames, comment: "Rozšířený komentář", title: prior.title, topic: topic, previous: priorTarget),
    root: editRoot)
  let changed = try String(contentsOf: topicDest.appendingPathComponent("Spolecny.md"), encoding: .utf8)
  assert(
    changed.contains("Rozšířený komentář") && changed.contains(other.target.original)
      && changed.hasPrefix("# Původní obsah"))
  let refreshed = try previousSessions(in: topicDest)
  assert(refreshed.count == 2 && refreshed.contains { $0.images.count == 3 && $0.comment == "Rozšířený komentář" })
  let assetsAfter = try fm.contentsOfDirectory(atPath: topicDest.appendingPathComponent("assets").path)
  assert(assetsAfter.count == 4)
  // A stale snapshot must never overwrite externally updated content or leave new assets.
  try Data([43]).write(to: editRoot.appendingPathComponent("stale.png"))
  let stale = Draft(images: ["stale.png"], comment: "Stará verze", title: "Test", topic: topic, previous: priorTarget)
  do {
    try finishSession(stale, root: editRoot)
    assertionFailure("Stale note should be rejected")
  } catch {}
  let unchanged = try String(contentsOf: topicDest.appendingPathComponent("Spolecny.md"), encoding: .utf8)
  assert(unchanged == changed)
  let unchangedAssets = try fm.contentsOfDirectory(atPath: topicDest.appendingPathComponent("assets").path)
  assert(unchangedAssets.count == 4)
  let selectionRoot = root.appendingPathComponent("select-prior")
  try fm.createDirectory(at: selectionRoot, withIntermediateDirectories: true)
  try Data([44]).write(to: selectionRoot.appendingPathComponent("fresh.png"))
  let selector = Composer(
    draft: Draft(images: ["fresh.png"], comment: "Nový komentář", title: "Nový nadpis", topic: topic),
    root: selectionRoot)
  selector.window = ScreenshotPanel(
    contentRect: NSRect(x: 0, y: 0, width: 740, height: 505), styleMask: [.titled, .nonactivatingPanel],
    backing: .buffered, defer: false)
  selector.titleField.stringValue = "Nový nadpis"
  selector.comment.markdownText = "Nový komentář"
  selector.refreshPreviousSessions()
  assert(selector.sessionPicker.indexOfSelectedItem == 0)
  selector.sessionPicker.selectItem(at: 1)
  selector.changePreviousSession()
  assert(selector.draft.previous != nil && selector.draft.images.count > 1)
  assert(selector.comment.markdownText.contains("Nový komentář") && !selector.comment.stringValue.contains("\n"))
  assert(!selector.topicLink.isEnabled)
  let lockedTopic = selector.draft.topic
  selector.chooseConfiguration()
  assert(selector.draft.topic == lockedTopic)

  selector.sessionPicker.selectItem(at: 0)
  selector.changePreviousSession()
  assert(
    selector.draft.previous == nil && selector.draft.images.contains("fresh.png")
      && selector.comment.markdownText == "Nový komentář")
  assert(selector.topicLink.isEnabled)
  let compactField = SessionCommentField()
  compactField.markdownText = "# Nadpis\nDalší řádek"
  assert(
    !compactField.stringValue.contains("\n") && compactField.markdownText == "# Nadpis\nDalší řádek"
      && !compactField.isEditable)
  var opened = false
  compactField.onExpand = { opened = true }
  let click = NSEvent.mouseEvent(
    with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
    eventNumber: 0, clickCount: 1, pressure: 1)!
  compactField.mouseDown(with: click)
  assert(opened)
  compactField.markdownText = "Jeden řádek"
  assert(compactField.isEditable)
  var captureModes: [Bool] = []
  // A screenshot does not collapse the window; AppDelegate takes it to the Dock (departToDock).
  selector.onCapture = { full in
    assert(!selector.isCompact)
    captureModes.append(full)
  }
  let expandedSize = selector.window.frame.size
  selector.addScreenshot()
  selector.collapseCompact()
  selector.window.setFrameOrigin(NSPoint(x: 1200, y: 180))
  let compactAnchor = NSPoint(x: selector.window.frame.maxX, y: selector.window.frame.maxY)
  selector.expandCompact()
  assert(
    selector.window.frame.size == expandedSize && selector.window.frame.maxX == compactAnchor.x
      && selector.window.frame.maxY == compactAnchor.y)
  selector.addFullscreenScreenshot()
  assert(captureModes == [false, true] && !selector.isCompact)
  // An invisible window does not travel to the Dock, it finishes right away; after a screenshot a manually collapsed window expands, after cancelling it stays collapsed.
  var departed = false
  selector.collapseCompact()
  selector.departToDock { departed = true }
  assert(departed)
  selector.returnFromDock(expand: false)
  assert(selector.isCompact)
  selector.returnFromDock(expand: true)
  assert(!selector.isCompact && selector.window.frame.size == expandedSize)
  selector.window.orderOut(nil)
  let dock = DockTransition.target(for: selector.window.frame)
  assert(
    dock.width >= 24 && dock.width < selector.window.frame.width
      && NSScreen.screens.contains { $0.frame.intersects(dock) } || NSScreen.screens.isEmpty)
  print(
    "PASS: previous-session discovery, precise updates in shared MD, asset reuse, stale-write rejection, session selection, capture without collapse, dock return state and multiline-editor routing"
  )
}

func languageTests(root: URL) throws {
  assert(
    AppLanguage.resolve(["cs-CZ"]) == "cs" && AppLanguage.resolve(["en-GB"]) == "en"
      && AppLanguage.resolve(["de-DE"]) == "en" && AppLanguage.resolve(["fr-FR", "cs-CZ"]) == "cs")
  var languageKeys: Set<String>?
  for language in ["cs", "en"] {
    AppLanguage.override = language
    let file = AppLanguage.bundle(language)!.url(forResource: "Localizable", withExtension: "strings")!
    let values =
      try PropertyListSerialization.propertyList(from: Data(contentsOf: file), options: [], format: nil)
      as! [String: String]
    let keys = Set(values.keys)
    if let previous = languageKeys { assert(previous == keys) }
    languageKeys = keys
    for (key, value) in values { assert(!value.isEmpty && L(key) == value) }
  }
  // Plurals come from Localizable.stringsdict; the rules follow the app language, not the system one.
  let plurals = ["cs", "en"].map {
    Set(
      (NSDictionary(contentsOf: AppLanguage.bundle($0)!.url(forResource: "Localizable", withExtension: "stringsdict")!)
        as! [String: Any]).keys)
  }
  assert(plurals[0] == plurals[1] && plurals[0].contains("common.screenshots"))
  let counts = [0, 1, 2, 4, 5, 21, 22, 25, 100]
  AppLanguage.override = "cs"
  assert(
    counts.map { LF("common.screenshots", $0) } == [
      "0 snímků", "1 snímek", "2 snímky", "4 snímky", "5 snímků", "21 snímků", "22 snímků", "25 snímků", "100 snímků",
    ])
  AppLanguage.override = "en"
  assert(
    counts.map { LF("common.screenshots", $0) } == [
      "0 screenshots", "1 screenshot", "2 screenshots", "4 screenshots", "5 screenshots", "21 screenshots",
      "22 screenshots", "25 screenshots", "100 screenshots",
    ])
  assert(L("common.save") == "Save" && L("common.about") == "About")
  // A language without a catalog falls back to English text, not to the key.
  AppLanguage.override = "de"
  assert(L("common.save") == "Save")
  AppLanguage.override = "en"
  let translatedRoot = root.appendingPathComponent("translated")
  try fm.createDirectory(at: translatedRoot, withIntermediateDirectories: true)
  let translatedOutput = translatedRoot.appendingPathComponent("output")
  for language in ["en", "cs"] {
    AppLanguage.override = language
    try Data([1]).write(to: translatedRoot.appendingPathComponent("capture.png"))
    try finish(
      Draft(images: ["capture.png"], comment: "Uživatelský komentář", title: "Český uživatelský nadpis"),
      root: translatedRoot, dest: translatedOutput)
  }
  let bilingual = try previousSessions(in: translatedOutput)
  assert(
    bilingual.count == 2
      && bilingual.allSatisfy { $0.title == "Český uživatelský nadpis" && $0.comment == "Uživatelský komentář" })
  AppLanguage.override = "en"
  let exported = try String(
    contentsOf: translatedOutput.appendingPathComponent(
      readableSessionName("Český uživatelský nadpis", created: Date()) + ".md"), encoding: .utf8)
  assert(exported.contains("# Description") && exported.contains("# Český uživatelský nadpis"))
  AppLanguage.override = "cs"
  assert(L("common.save") == "Uložit")
  print(
    "PASS: Czech/English system-language resolution, complete translation catalogs, bilingual Markdown discovery and unchanged user content"
  )
}

func customTemplateTests(root: URL, topic: Topic) throws -> (loadedMany: Draft, manyRoot: URL) {
  let manyRoot = root.appendingPathComponent("many")
  try fm.createDirectory(at: manyRoot, withIntermediateDirectories: true)
  let customDestination = manyRoot.appendingPathComponent("output")
  var customTopic = topic
  customTopic.folder = customDestination.path
  customTopic.combined = true
  customTopic.combinedFile = "All.md"
  customTopic.markdownTemplate = "{text}\n\n### {title}\n\n{screenshots}\n"
  customTopic.combinedTemplate = "{sessions}"
  var many = Draft(
    images: [], comment: "Comment with literal {title}", title: "Custom layout", topic: customTopic, imageNotes: [:])
  for i in 0..<12 {
    let name = "image-\(i).png"
    try Data([UInt8(i)]).write(to: manyRoot.appendingPathComponent(name))
    many.images.append(name)
    many.imageNotes?[name] = "Caption \(i)\n**Detail**"
  }
  try stage(many, root: manyRoot)
  let loadedMany = try readDraft(manyRoot)
  assert(loadedMany.images.count == 12 && loadedMany.imageNotes?["image-11.png"] == "Caption 11\n**Detail**")
  let persistedRoot = manyRoot.appendingPathComponent("persisted")
  try AppDelegate().persist(loadedMany, root: manyRoot, to: persistedRoot)
  let persisted = try readDraft(persistedRoot)
  assert(persisted.images.count == 12 && persisted.imageNotes?[persisted.images[11]] == "Caption 11\n**Detail**")
  try finishSession(persisted, root: persistedRoot)
  let customMD = try String(contentsOf: customDestination.appendingPathComponent("All.md"), encoding: .utf8)
  assert(
    customMD.contains("Comment with literal {title}\n\n### Custom layout")
      && customMD.contains(">)\n\nCaption 11\n**Detail**"))
  let customSessions = try previousSessions(in: customDestination)
  assert(
    customSessions.count == 1 && customSessions[0].images.count == 12 && customSessions[0].imageNotes.count == 12
      && customSessions[0].comment == many.comment)
  // Mix a legacy section and the new arbitrary-template format in the same Markdown file.
  let mixed =
    "# Legacy\n\n## Screenshot\n\n![[assets/" + customSessions[0].images[0]
    + "]]\n\n## Comment\n\nLegacy comment\n\n---\n\n" + customMD
  try Data(mixed.utf8).write(to: customDestination.appendingPathComponent("All.md"), options: .atomic)
  let mixedSessions = try previousSessions(in: customDestination)
  assert(
    mixedSessions.count == 2 && mixedSessions.contains { $0.title == "Legacy" && $0.comment == "Legacy comment" }
      && mixedSessions.contains { $0.title == "Custom layout" && $0.images.count == 12 })
  let externallyEdited = mixed.replacingOccurrences(of: "Comment with literal {title}", with: "Edited in Obsidian")
    .replacingOccurrences(of: "Caption 11", with: "Updated caption")
  try Data(externallyEdited.utf8).write(to: customDestination.appendingPathComponent("All.md"), options: .atomic)
  let editedSessions = try previousSessions(in: customDestination)
  assert(
    editedSessions.count == 2
      && editedSessions.contains {
        $0.title == "Custom layout" && $0.comment == "Edited in Obsidian"
          && $0.imageNotes.values.contains("Updated caption\n**Detail**")
      })
  let reopenRoot = manyRoot.appendingPathComponent("reopen")
  try fm.createDirectory(at: reopenRoot, withIntermediateDirectories: true)
  let toReopen = editedSessions.first { $0.title == "Custom layout" }!
  let reopened = try workingDraft(from: toReopen, topic: customTopic, root: reopenRoot)
  assert(
    reopened.images.count == 12 && reopened.title == toReopen.title && reopened.comment == "Edited in Obsidian"
      && reopened.previous?.id == toReopen.target.id
      && reopened.imageNotes?.values.contains("Updated caption\n**Detail**") == true)
  assert(
    reopened.images.allSatisfy { fm.fileExists(atPath: reopenRoot.appendingPathComponent($0).path) }
      && reopened.previous!.imported.count == 12)
  try finishSession(reopened, root: reopenRoot)
  let afterReopening = try previousSessions(in: customDestination)
  assert(
    afterReopening.count == 2 && afterReopening.contains { $0.title == "Legacy" && $0.comment == "Legacy comment" }
      && afterReopening.contains { $0.title == "Custom layout" && $0.images.count == 12 })
  print(
    "PASS: reopening saved sessions without capture, including per-image notes and updates in a shared Markdown file")
  return (loadedMany, manyRoot)
}

func combinedFileTemplateTests(root: URL, topic: Topic) throws {
  // Combined file template: the header on creation, new sessions before the footer.
  let fileRoot = root.appendingPathComponent("file-template")
  try fm.createDirectory(at: fileRoot, withIntermediateDirectories: true)
  var fileTopic = topic
  fileTopic.name = "Složka"
  fileTopic.detail = ""
  fileTopic.folder = fileRoot.appendingPathComponent("out").path
  fileTopic.combinedFile = "Spolu.md"
  fileTopic.combinedTemplate = "# {folderName}\n\n{folderDescription}\n\n{sessions}\n\n_Konec {folderName}_\n"
  for title in ["První", "Druhá"] {
    try Data([7]).write(to: fileRoot.appendingPathComponent("f.png"))
    try finishSession(
      Draft(images: ["f.png"], comment: title + " komentář", title: title, topic: fileTopic), root: fileRoot)
  }
  let fileMD = try String(contentsOf: fileRoot.appendingPathComponent("out/Spolu.md"), encoding: .utf8)
  assert(
    fileMD.hasPrefix("# Složka\n\n# První\n") && !fileMD.contains("<!--")
      && fileMD.hasSuffix("komentář\n\n\n_Konec Složka_\n") && fileMD.components(separatedBy: "_Konec").count == 2)
  assert(fileMD.range(of: "První komentář")!.lowerBound < fileMD.range(of: "Druhá komentář")!.lowerBound)
  let fileSessions = try previousSessions(in: fileRoot.appendingPathComponent("out"))
  assert(fileSessions.count == 2)
  let firstFileSession = fileSessions.first { $0.title == "První" }!
  let fileReopen = root.appendingPathComponent("file-reopen")
  try fm.createDirectory(at: fileReopen, withIntermediateDirectories: true)
  var extendedFile = try workingDraft(from: firstFileSession, topic: fileTopic, root: fileReopen)
  try Data([8]).write(to: fileReopen.appendingPathComponent("new.png"))
  extendedFile.images.append("new.png")
  extendedFile.comment = "Upraveno"
  try finishSession(extendedFile, root: fileReopen)
  let fileAfter = try String(contentsOf: fileRoot.appendingPathComponent("out/Spolu.md"), encoding: .utf8)
  assert(
    fileAfter.hasSuffix("_Konec Složka_\n") && fileAfter.contains("Upraveno")
      && (try! previousSessions(in: fileRoot.appendingPathComponent("out"))).contains {
        $0.title == "První" && $0.images.count == 2
      })
  assert(
    combinedTemplateParts(defaultCombinedTemplate, folderName: "A", folderDescription: "").0 == "# A\n\n"
      && validCombinedTemplate(defaultCombinedTemplate) && !validCombinedTemplate("{sessions}{sessions}")
      && !validCombinedTemplate("# x")
      && renderCombinedTemplate(
        "{folderName}|{folderDescription}|{sessions}|{title}|{folderName}", folderName: "{sessions}",
        folderDescription: "", sessions: "S") == "{sessions}||S|{title}|{sessions}\n"
  )
  print("PASS: combined file template header/footer, insertion before footer, precise updates and discovery")
}

func deleteLocalSessionTests(root: URL) throws {
  // Three sessions in a combined file; deleting the middle one keeps the others whole and their index offsets right.
  let dest = root.appendingPathComponent("delete-combined")
  let work = root.appendingPathComponent("delete-work")
  try fm.createDirectory(at: work, withIntermediateDirectories: true)
  for title in ["Prvni", "Druha", "Treti"] {
    try Data([1]).write(to: work.appendingPathComponent(title + ".png"))
    try finish(
      Draft(images: [title + ".png"], comment: title + " text", title: title), root: work, dest: dest,
      combinedFile: "Notes.md")
  }
  var binned: [URL] = []
  let recycle: (URL) throws -> Void = { binned.append($0) }
  func sessions() throws -> [PreviousSession] {
    try previousSessions(in: dest).sorted { $0.target.start < $1.target.start }
  }
  func target(_ session: PreviousSession) -> PreviousSessionTarget {
    var target = session.target
    for image in session.images { target.imported["w-" + image] = image }
    return target
  }
  let middle = try sessions()[1]
  assert(middle.title == "Druha")
  try deleteLocalSession(target(middle), recycle: recycle)
  let left = try sessions()
  let markdown = dest.appendingPathComponent("Notes.md")
  let text = try String(contentsOf: markdown, encoding: .utf8)
  assert(left.map(\.title) == ["Prvni", "Treti"] && !text.contains("Druha") && !text.contains("---\n\n\n---"))
  assert(binned.map(\.lastPathComponent) == middle.images)
  let offsets = SessionIndex.shared.records(file: markdown).sorted { $0.start < $1.start }
  let ns = text as NSString
  assert(
    offsets.count == 2
      && offsets.allSatisfy { ns.substring(with: NSRange(location: $0.start, length: $0.length)).contains($0.title) })
  // The first block takes the separator after it; a stale target (file changed meanwhile) is refused.
  let stale = try sessions()[1]
  try deleteLocalSession(target(try sessions()[0]), recycle: recycle)
  let remaining = try sessions().map(\.title)
  let rewritten = try String(contentsOf: markdown, encoding: .utf8)
  assert(remaining == ["Treti"] && !rewritten.contains("---"))
  assert((try? deleteLocalSession(target(stale), recycle: recycle)) == nil)
  // A session in its own file: the file goes to the Trash with its images.
  let single = root.appendingPathComponent("delete-single")
  try Data([2]).write(to: work.appendingPathComponent("solo.png"))
  try finish(Draft(images: ["solo.png"], comment: "", title: "Sama"), root: work, dest: single)
  let solo = try previousSessions(in: single)[0]
  binned = []
  try deleteLocalSession(target(solo), recycle: { binned.append($0) })
  assert(binned.first?.path == solo.target.path && binned.count == 1 + solo.images.count)
  assert(SessionIndex.shared.records(file: URL(fileURLWithPath: solo.target.path)).isEmpty)
  print("PASS: deleting a local session cuts its block out of a combined file or trashes its file, with its images")
}
