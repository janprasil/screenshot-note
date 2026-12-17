import AppKit

@testable import ScreenshotNoteKit

/// Session tags in Markdown: format as on the web, dropping the line, reading and local sessions.
@MainActor func sessionTagsTests() throws {
  // Order as in the web's compareTags: groups alphabetically, ungrouped at the end.
  assert(tagsMarkdown(["bug", "stav:vyřešeno", "oblast:ui", "bug"]) == "oblast:ui, stav:vyřešeno, bug")
  assert(tagsMarkdown(["čeština", "cesta", "déšť"]) == "cesta, čeština, déšť")
  assert(validTagLabel(" Bug ") == "bug" && validTagLabel("stav:Vyřešeno") == "stav:vyřešeno")
  assert(
    validTagLabel("a:b:c") == nil && validTagLabel("dva slova") == nil && validTagLabel("a,b") == nil
      && validTagLabel("") == nil && validTagLabel(String(repeating: "x", count: 41)) == nil)
  assert(parseTagsValue("Bug,  stav:vyřešeno ,,špatný štítek") == ["bug", "stav:vyřešeno", "špatný štítek"])
  // Dropping the line per the template: the following empty line, otherwise the preceding empty line.
  assert(templateWithoutTags(defaultMarkdownTemplate) == previousDefaultMarkdownTemplate)
  assert(templateWithoutTags("Tags: {tags}\n\n# {title}\n") == "# {title}\n")
  assert(templateWithoutTags("# {title}\n\n{text}\n\nTags: {tags}\n") == "# {title}\n\n{text}\n")
  assert(templateWithoutTags("A\nTags: {tags}\nB\n") == "A\nB\n")
  // An empty line is exactly "\n", same as the web's dropTagLines.
  assert(templateWithoutTags("A\n\n{tags}") == "A\n" && templateWithoutTags("A\n \nTags: {tags}\nB") == "A\n \nB")
  // The same cases as web tests/item-templates.test.mjs (dropTagLines, validTagLines).
  assert(
    templateWithoutTags("Intro\nTags: {tags}\nMore\n") == "Intro\nMore\n"
      && templateWithoutTags("# {title}\n\nTags: {tags}") == "# {title}\n")
  assert(
    templateWithoutTags("A\n\n{tags}\n{tags} x\n\nB\n") == "A\n\nB\n"
      && templateWithoutTags("A\r\n\r\nTags: {tags}\r\n\r\nB\r\n") == "A\r\n\r\nB\r\n")
  assert(
    templateWithoutTags("# {title}\n\n{screenshots} {tags}\n\n{text}\n") == "# {title}\n\n{screenshots} \n\n{text}\n"
      && templateWithoutTags("# {title} {tags}\nTags: {tags}\n\n{text}") == "# {title} \n{text}")
  assert(!validTagLines("# {title} · {tags}\n{screenshots}\n{text}") && validTagLines("Tags: {tags} {unknown}\n"))
  // A line with tags and another variable stays, only {tags} disappears; the editor rejects such a line.
  assert(templateWithoutTags("# {title} {tags}\n\n{text}\n") == "# {title} \n\n{text}\n")
  assert(
    validTagLines(defaultMarkdownTemplate) && !validTagLines("# {title} {tags}\n")
      && validTagLines("Štítky: {tags}\n{text}"))
  // Tags equal per the language always sort the same; the API gets the old built-in template.
  assert(tagsMarkdown(["ij", "ĳ"]) == tagsMarkdown(["ĳ", "ij"]))
  assert(
    compatibleSessionTemplate(defaultMarkdownTemplate) == previousDefaultMarkdownTemplate
      && compatibleSessionTemplate("x") == "x")
  print("PASS: tag labels, web compareTags order and tag line removal rule")

  // Rendering and reading the built-in, the previous and an older template.
  let tagged = renderSessionTemplate(
    defaultMarkdownTemplate, title: "T", screenshots: "![Screenshot 1](<assets/a.png>)", text: "X",
    tags: ["bug", "stav:vyřešeno"])
  assert(
    tagged
      == "# T\n\nTags: stav:vyřešeno, bug\n\n# Screenshots\n\n![Screenshot 1](<assets/a.png>)\n\n# Description\n\nX\n",
    tagged)
  let bare = renderSessionTemplate(
    defaultMarkdownTemplate, title: "T", screenshots: "![Screenshot 1](<assets/a.png>)", text: "X")
  assert(
    bare
      == renderSessionTemplate(
        previousDefaultMarkdownTemplate, title: "T", screenshots: "![Screenshot 1](<assets/a.png>)", text: "X")
      && !bare.contains("Tags:"))
  assert(
    renderSessionTemplate(previousDefaultMarkdownTemplate, title: "T", screenshots: "S", text: "X", tags: ["bug"])
      .contains("\n\nTags: bug\n\n"))
  for template in [defaultMarkdownTemplate, previousDefaultMarkdownTemplate] {
    assert(parsedSession(template, tagged)?.4 == ["stav:vyřešeno", "bug"] && parsedSession(template, tagged)?.0 == "T")
    assert(parsedSession(template, bare)?.4 == [] && parsedSession(template, bare)?.1 == "X")
  }
  assert(parsedSession(legacyDefaultMarkdownTemplate, bare)?.4 == [])
  // A custom template with tags in the middle of a paragraph.
  let custom = "## {title}\nŠtítky: {tags}\n{text}\n\n{screenshots}\n"
  let customBody = renderSessionTemplate(
    custom, title: "C", screenshots: "![Screenshot 1](<assets/a.png>)", text: "Y", tags: ["a"])
  assert(
    customBody == "## C\nŠtítky: a\nY\n\n![Screenshot 1](<assets/a.png>)\n"
      && parsedSession(custom, customBody)?.4 == ["a"])
  let customBare = renderSessionTemplate(custom, title: "C", screenshots: "![Screenshot 1](<assets/a.png>)", text: "Y")
  assert(customBare == "## C\nY\n\n![Screenshot 1](<assets/a.png>)\n" && parsedSession(custom, customBare)?.1 == "Y")
  // A separate {tags} line: a description without tags is not read as tags; the saved tags decide.
  let loose = "## {title}\n\n{screenshots}\n\n{tags}\n\n{text}\n"
  let looseBody = "## C\n\n![Screenshot 1](<assets/a.png>)\n\ntodo\n\nDruhý odstavec\n"
  assert(
    parsedSession(loose, looseBody, tags: [])?.4 == []
      && parsedSession(loose, looseBody, tags: [])?.1 == "todo\n\nDruhý odstavec")
  assert(
    parsedSession(loose, looseBody)?.4 == ["todo"] && parsedSession(loose, looseBody, tags: ["bug"])?.4 == ["todo"])
  // Edited tags on a separate line above the images: the images decide, the session does not disappear.
  let above = "# {title}\n\n{tags}\n\n{screenshots}\n\n{text}\n"
  let aboveBody = "# T\n\nbug, ui\n\n![Screenshot 1](<assets/a.png>)\n\nPopis\n"
  assert(
    parsedSession(above, aboveBody, tags: ["bug"])?.4 == ["bug", "ui"]
      && parsedSession(above, aboveBody, tags: ["bug"])?.2 == ["a.png"])
  assert(
    parsedSession(loose, looseBody, tags: ["todo"])?.4 == ["todo"]
      && parsedSession(loose, looseBody, tags: ["todo"])?.1 == "Druhý odstavec")
  print(
    "PASS: {tags} renders sorted, omitted line without tags, old built-in template aliased, parse with and without tag line"
  )

  // Cloud session: tags from the server, invalid ones are skipped, without tags the fingerprint does not change.
  var note = RemoteNote(
    id: UUID(), title: "T", comment: "", template: previousDefaultMarkdownTemplate, captions: ["A"],
    images: [.init(index: 1, path: "/1")])
  assert(!String(data: try! JSONEncoder().encode(note), encoding: .utf8)!.contains("tags"))
  assert(!cloudSessionBody(note, images: ["S-1.png"]).contains("Tags:"))
  // The session detail sends tags as objects; only the label goes into the fingerprint.
  let json =
    "{\"id\":\"\(note.id.uuidString)\",\"title\":\"T\",\"comment\":\"\",\"template\":\"x\",\"captions\":[\"A\"],\"images\":[{\"index\":1,\"path\":\"/1\"}],\"tags\":[{\"id\":\"a\",\"label\":\"bug\",\"group\":null,\"name\":\"bug\",\"color\":\"mint\",\"icon\":\"none\"},{\"id\":\"b\",\"label\":\"stav:vyřešeno\",\"group\":\"stav\",\"name\":\"vyřešeno\",\"color\":\"sky\",\"icon\":\"check\"}]}"
  let decoded = try JSONDecoder().decode(RemoteNote.self, from: Data(json.utf8))
  assert(
    decoded.markdownTags == ["stav:vyřešeno", "bug"]
      && !String(data: try! JSONEncoder().encode(decoded), encoding: .utf8)!.contains("mint"))
  note.tags = ["bug", "stav:vyřešeno", "zlý\n# nadpis"].map { RemoteNote.Tag(label: $0) }
  assert(cloudSessionBody(note, images: ["S-1.png"]).hasPrefix("# T\n\nTags: stav:vyřešeno, bug\n\n# Screenshots\n"))
  // After the update only sessions with tags are rendered again; other images are not downloaded again.
  var stored = SessionRecord(
    id: "x", file: "", start: 0, length: 0, hash: "", heading: "", title: "", comment: "", template: "", images: [],
    notes: [:], combined: false, footer: "", files: [:], seen: 0)
  stored.render = 4
  assert(
    CloudFolders.renderCurrent(
      stored, RemoteNote(id: note.id, title: "T", comment: "", template: "", captions: [], images: []), combined: false)
      && !CloudFolders.renderCurrent(stored, note, combined: false))
  print("PASS: cloud session body renders server tags, drops invalid labels, unchanged encoding without tags")

  // Local session: tags go from the .md into the index, reopening keeps them and a manual change survives regeneration.
  let root = fm.temporaryDirectory.appendingPathComponent("sn-tags-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let capture = root.appendingPathComponent("capture")
  try fm.createDirectory(at: capture, withIntermediateDirectories: true)
  for combined in [false, true] {
    let topic = Topic(
      id: "tags", name: "Štítky", detail: "",
      folder: root.appendingPathComponent(combined ? "combined" : "separate").path, combined: combined,
      combinedFile: "All.md")
    for title in ["První", "Druhá"] {
      try Data([1]).write(to: capture.appendingPathComponent("s.png"))
      var draft = Draft(images: ["s.png"], comment: title + " text", title: title, topic: topic)
      if title == "První" { draft.tags = ["bug", "stav:nový"] }
      try finishSession(draft, root: capture)
    }
    var sessions = try previousSessions(for: topic)
    guard let first = sessions.first(where: { $0.title == "První" }),
      let second = sessions.first(where: { $0.title == "Druhá" })
    else {
      assertionFailure("sessions")
      return
    }
    assert(first.tags == ["stav:nový", "bug"] && second.tags == [])
    assert(SessionIndex.shared.all.first { $0.id == first.target.session }?.tags == ["stav:nový", "bug"])
    let file = URL(fileURLWithPath: first.target.path)
    assert(try! String(contentsOf: file, encoding: .utf8).contains("# První\n\nTags: stav:nový, bug\n\n# Screenshots"))
    // Reopening and saving do not delete tags.
    let draft = try workingDraft(from: first, topic: topic, root: capture)
    assert(draft.tags == ["stav:nový", "bug"])
    try finishSession(draft, root: capture)
    assert(try! String(contentsOf: file, encoding: .utf8).contains("Tags: stav:nový, bug\n"))
    // A manual change of the tags line (e.g. a local Claude) is read and regeneration keeps it.
    let edited = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(
      of: "Tags: stav:nový, bug", with: "Tags: hotovo, stav:vyřešeno")
    try edited.write(to: file, atomically: true, encoding: .utf8)
    sessions = try previousSessions(for: topic)
    assert(sessions.first { $0.title == "První" }?.tags == ["hotovo", "stav:vyřešeno"])
    var changed = topic
    changed.markdownTemplate = "## {title}\n\n{tags}\n\n{text}\n\n{screenshots}\n"
    let result = rerenderFolder(changed, previous: topic)
    let text = try String(contentsOf: file, encoding: .utf8)
    assert(result.updated == 2 && result.edited == 0, "\(result)")
    assert(
      text.contains("## První\n\nstav:vyřešeno, hotovo\n\nPrvní text")
        && (!combined || text.contains("## Druhá\n\nDruhá text")), text)
    assert(SessionIndex.shared.all.first { $0.id == first.target.session }?.tags == ["stav:vyřešeno", "hotovo"])
    // Any other manual edit still leads to _template.
    try (text + "\nPoznámka\n").write(to: file, atomically: true, encoding: .utf8)
    var again = changed
    again.markdownTemplate = defaultMarkdownTemplate
    assert(rerenderFolder(again, previous: changed).edited >= 1)
  }
  // Deleting the last tag without deleting the line is a tags-only edit.
  let clear = Topic(
    id: "clear", name: "Bez štítků", detail: "", folder: root.appendingPathComponent("clear").path, combined: false,
    combinedFile: "All.md")
  try Data([1]).write(to: capture.appendingPathComponent("s.png"))
  var cleared = Draft(images: ["s.png"], comment: "Text", title: "Vyřešeno", topic: clear)
  cleared.tags = ["bug"]
  try finishSession(cleared, root: capture)
  let clearedFile = URL(fileURLWithPath: try previousSessions(for: clear)[0].target.path)
  try String(contentsOf: clearedFile, encoding: .utf8).replacingOccurrences(of: "Tags: bug", with: "Tags: ").write(
    to: clearedFile, atomically: true, encoding: .utf8)
  var plain = clear
  plain.markdownTemplate = "# {title}\n\nTags: {tags}\n\n{text}\n\n{screenshots}\n"
  let clearedResult = rerenderFolder(plain, previous: clear)
  assert(
    clearedResult.updated == 1 && clearedResult.edited == 0
      && !(try! String(contentsOf: clearedFile, encoding: .utf8)).contains("Tags"), "\(clearedResult)")
  assert(SessionIndex.shared.all.first { $0.title == "Vyřešeno" }?.tags == nil)
  print(
    "PASS: local sessions keep tags from .md in separate and combined files, reopen and re-render keep hand-edited tags"
  )
}

/// Tag sync: the difference from the .md into the queue, PATCH /tags, errors and merging with the server.
@MainActor func sessionTagsSyncTests() async throws {
  typealias Change = CloudLibrary.TagChange
  // Net difference: a tag added and removed again before sending disappears from the request (even an invalid one).
  let merged = Change(add: ["bug"], remove: ["stav:nový"]).then(Change(add: ["stav:hotovo"], remove: ["bug"]))
  assert(merged == Change(add: ["stav:hotovo"], remove: ["stav:nový"]))
  assert(
    Change(add: ["špatný štítek"], remove: []).then(Change(add: ["dobrý"], remove: ["špatný štítek"]))
      == Change(add: ["dobrý"], remove: []))
  assert(Change(add: [], remove: ["ui"]).then(Change(add: ["ui"], remove: [])).isEmpty)
  // Merging with the server tag by tag.
  assert(merged.applied(to: ["bug", "stav:nový", "ui"]) == ["stav:hotovo", "bug", "ui"])
  let previousHook = pendingTagChanges
  defer { pendingTagChanges = previousHook }
  var note = RemoteNote(
    id: UUID(), title: "T", comment: "", template: previousDefaultMarkdownTemplate, captions: ["A"],
    images: [.init(index: 1, path: "/1")])
  note.tags = ["ui", "cizí"].map { RemoteNote.Tag(label: $0) }
  pendingTagChanges = { $0 == note.id ? [Change(add: ["bug"], remove: ["ui"])] : [] }
  assert(
    note.markdownTags == ["bug", "cizí"] && cloudSessionBody(note, images: ["S-1.png"]).contains("Tags: bug, cizí\n"))
  // The change being sent and a newer one are applied in order (adding and then removing the same tag).
  pendingTagChanges = { _ in [Change(add: ["x"], remove: []), Change(add: [], remove: ["x"])] }
  assert(note.markdownTags == ["cizí", "ui"])
  // A pending invalid label stays in the file until the server responds.
  pendingTagChanges = { _ in [Change(add: ["špatný štítek"], remove: [])] }
  assert(note.markdownTags.contains("špatný štítek"))
  pendingTagChanges = { _ in [] }
  print("PASS: tag changes net out per label and merge with concurrent server tags")

  // Restoring tag lines: a change, a new line, a deleted line and two blocks of a combined file.
  let shots = "![Screenshot 1](<assets/a.png>)"
  func body(_ title: String, _ tags: [String]) -> String {
    renderSessionTemplate(previousDefaultMarkdownTemplate, title: title, screenshots: shots, text: "X", tags: tags)
  }
  let one = body("A", ["bug"])
  let edited = one.replacingOccurrences(of: "Tags: bug", with: "Tags: bug, stav:hotovo")
  let single = revertTagLines(
    edited,
    blocks: [
      TagBlock(
        start: 0, length: (edited as NSString).length, template: previousDefaultMarkdownTemplate, tags: ["bug"],
        hash: nil)
    ])
  assert(single?.restored == one && single?.tags == [["stav:hotovo", "bug"]])
  let bare = body("B", [])
  let added = bare.replacingOccurrences(of: "# B\n\n", with: "# B\n\nTags: nový\n\n")
  assert(
    revertTagLines(
      added,
      blocks: [
        TagBlock(
          start: 0, length: (added as NSString).length, template: previousDefaultMarkdownTemplate, tags: [], hash: nil)
      ])?.restored == bare)
  // A deleted line: without verification nothing; with fingerprint verification it is found with or without an extra empty line.
  let tagged = body("B", ["bug"])
  let length = (tagged as NSString).length
  let fingerprint = sessionFingerprint(Data(tagged.utf8))
  assert(
    revertTagLines(
      bare,
      blocks: [TagBlock(start: 0, length: length, template: previousDefaultMarkdownTemplate, tags: ["bug"], hash: nil)])
      == nil)
  let block = [
    TagBlock(start: 0, length: length, template: previousDefaultMarkdownTemplate, tags: ["bug"], hash: fingerprint)
  ]
  for deleted in [bare, tagged.replacingOccurrences(of: "Tags: bug\n", with: "")] {
    let back = revertTagLines(deleted, blocks: block)
    assert(
      back?.restored == tagged && back?.tags == [[]]
        && back?.ranges == [NSRange(location: 0, length: (deleted as NSString).length)])
  }
  assert(revertTagLines(bare.replacingOccurrences(of: "X", with: "Y"), blocks: block) == nil)
  // A custom template with the tags line at the end of the file.
  let tail = "# {title}\n\n{text}\n\nTags: {tags}"
  let ending = renderSessionTemplate(tail, title: "E", screenshots: "", text: "T", tags: ["bug"])
  let cut = String(ending.dropLast("\n\nTags: bug".count))
  // The first tag appended to the end of a note without tags.
  let plain = renderSessionTemplate(tail, title: "E", screenshots: "", text: "T")
  let appended = plain + "\nTags: bug"
  assert(
    revertTagLines(
      appended,
      blocks: [
        TagBlock(
          start: 0, length: (plain as NSString).length, template: tail, tags: [],
          hash: sessionFingerprint(Data(plain.utf8)))
      ]
    ).map { ($0.restored, $0.tags) }.map { $0.0 == plain && $0.1 == [["bug"]] } == true)
  assert(
    revertTagLines(
      cut,
      blocks: [
        TagBlock(
          start: 0, length: (ending as NSString).length, template: tail, tags: ["bug"],
          hash: sessionFingerprint(Data(ending.utf8)))
      ])?.restored == ending)
  let first = body("A", ["bug"])
  let second = body("B", [])
  let joined = first + "\n\n---\n\n" + second
  let secondStart = (first as NSString).length + 7
  let both = joined.replacingOccurrences(of: "Tags: bug", with: "Tags: ui").replacingOccurrences(
    of: "# B\n\n", with: "# B\n\nTags: x\n\n")
  let combined = revertTagLines(
    both,
    blocks: [
      TagBlock(
        start: 0, length: (first as NSString).length, template: previousDefaultMarkdownTemplate, tags: ["bug"],
        hash: nil),
      TagBlock(
        start: secondStart, length: (second as NSString).length, template: previousDefaultMarkdownTemplate, tags: [],
        hash: nil),
    ])
  assert(combined?.restored == joined && combined?.tags == [["ui"], ["x"]])
  assert(combined.map { (both as NSString).substring(with: $0.ranges[1]) }?.hasPrefix("# B\n\nTags: x") == true)
  // Two deleted lines in a combined file: each block is verified by its own fingerprint.
  let a2 = body("A", ["bug"])
  let b2 = body("B", ["ui"])
  let pair = a2 + "\n\n---\n\n" + b2
  let aStart = 0
  let bStart = (a2 as NSString).length + 7
  let stripped = pair.replacingOccurrences(of: "Tags: bug\n\n", with: "").replacingOccurrences(
    of: "Tags: ui\n\n", with: "")
  let twice = revertTagLines(
    stripped,
    blocks: [
      TagBlock(
        start: aStart, length: (a2 as NSString).length, template: previousDefaultMarkdownTemplate, tags: ["bug"],
        hash: sessionFingerprint(Data(a2.utf8))),
      TagBlock(
        start: bStart, length: (b2 as NSString).length, template: previousDefaultMarkdownTemplate, tags: ["ui"],
        hash: sessionFingerprint(Data(b2.utf8))),
    ])
  assert(
    twice?.restored == pair && twice?.tags == [[], []]
      && twice.map { (stripped as NSString).substring(with: $0.ranges[1]) } == body("B", []))
  print("PASS: tag lines revert to the written form for changed, added and deleted lines and shifted combined blocks")

  // Queue: the difference goes as a PATCH to /tags, waits while offline, errors are parked.
  let root = fm.temporaryDirectory.appendingPathComponent("sn-tag-sync-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let restore = ReviewStub.install()
  defer { restore() }
  let vault = CloudMemoryVault()
  vault.value = cloudFixtureConnection()
  let owner = vault.value!.ownerID!
  var clock = Date()
  let library = CloudLibrary(
    queue: root.appendingPathComponent("outbox"), vault: vault, endpoint: CloudEndpoint(vault.value!.endpoint)!,
    now: { clock })
  var conflicts: [UUID] = []
  var rejected: [UUID] = []
  var status = 503
  var code = "unavailable"
  var late: URL?
  var lateTags: [String: [String]] = ["add": [], "remove": ["první"]]
  library.onEditConflict = { id, _ in conflicts.append(id) }
  library.onTagsRejected = { id, _ in rejected.append(id) }
  func tagPatches() -> [(String, [String: Any])] {
    ReviewStub.log.filter { $0.0 == "PATCH" && $0.1.hasSuffix("/tags") }.map { ($0.1, json($0.2)) }
  }
  ReviewStub.log = []
  ReviewStub.handler = { method, path, data in
    if path == "/api/v1/me" { return (200, ["data": ["id": owner.uuidString]]) }
    guard method == "PATCH" else { return (404, ["error": ["code": "not_found"]]) }
    // A text edit always passes.
    if !path.hasSuffix("/tags") {
      return (
        200,
        [
          "data": [
            "id": UUID().uuidString, "title": "", "comment": "", "captions": [""], "revision": "2",
            "images": [["index": 1, "path": "/api/v1/sessions/x/images/1"]],
          ]
        ]
      )
    }
    // A newer tag change saved during sending.
    if let file = late, let data = try? Data(contentsOf: file),
      var edit = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    {
      edit["tags"] = lateTags
      try? JSONSerialization.data(withJSONObject: edit).write(to: file)
      late = nil
    }
    if status != 200 { return (status, ["error": ["code": code, "message": code]]) }
    let sent = json(data)
    let labels = Set(["ui"]).subtracting(sent["remove"] as? [String] ?? []).union(sent["add"] as? [String] ?? [])
    return (
      200,
      [
        "data": [
          "session_id": "x", "tags": labels.sorted().map { ["label": $0] }, "updated_at": "2026-12-07T20:00:00.001Z",
          "revision": "3",
        ]
      ]
    )
  }
  let fields = CloudLibrary.CloudEdit.Fields(title: "Relace", comment: "", captions: [""])
  let id = UUID()
  try library.enqueueTags(Change(add: ["bug"], remove: []), sessionID: id, folder: nil, base: fields)
  try library.enqueueTags(Change(add: ["stav:hotovo"], remove: ["ui"]), sessionID: id, folder: nil, base: fields)
  assert(
    library.pendingCount == 1 && library.queuedTags(id) == [Change(add: ["bug", "stav:hotovo"], remove: ["ui"])]
      && library.queuedEdit(id) == nil)
  await library.sync()
  assert(library.pendingCount == 1 && !library.queuedTags(id).isEmpty, "offline change must wait")
  // After an outage it is retried only after the backoff.
  status = 200
  clock = clock.addingTimeInterval(3600)
  await library.sync()
  let patch = tagPatches().last
  assert(
    patch?.0 == "/api/v1/sessions/\(id.uuidString.lowercased())/tags"
      && patch?.1["add"] as? [String] == ["bug", "stav:hotovo"] && patch?.1["remove"] as? [String] == ["ui"])
  assert(library.pendingCount == 0 && library.queuedTags(id).isEmpty)
  // Removing the same tag during sending is not lost: the sent part is not added to it.
  try library.enqueueTags(Change(add: ["první"], remove: []), sessionID: id, folder: nil, base: fields)
  late = root.appendingPathComponent("outbox/.tag-edits/" + id.uuidString.lowercased() + ".json")
  assert(fm.fileExists(atPath: late!.path))
  await library.sync()
  assert(
    tagPatches().last?.1["add"] as? [String] == ["první"]
      && library.queuedTags(id) == [Change(add: [], remove: ["první"])])
  clock = clock.addingTimeInterval(3600)
  await library.sync()
  assert(library.pendingCount == 0 && tagPatches().last?.1["remove"] as? [String] == ["první"])
  // An invalid label and a group conflict are parked with an error; another member's session with only tags does not trigger a text conflict.
  // tag_limit from the new web, resource_limit from the web before the code catalog.
  for (httpStatus, errorCode) in [
    (400, "invalid_label"), (409, "group_conflict"), (403, "role_forbidden"), (409, "tag_limit"),
    (409, "resource_limit"),
  ] {
    status = httpStatus
    code = errorCode
    let other = UUID()
    try library.enqueueTags(Change(add: ["špatný štítek"], remove: []), sessionID: other, folder: nil, base: fields)
    clock = clock.addingTimeInterval(3600)
    await library.sync()
    assert(library.pendingCount == 0 && library.lastError?.contains("Relace") == true, "\(errorCode)")
    if httpStatus == 409 && errorCode != "group_conflict" {
      assert(library.lastError?.contains("nejvíc štítků") == true, "tag limit text for \(errorCode)")
    }
    assert(conflicts.isEmpty && rejected.last == other)
  }
  // The park is not written (.conflicts is read-only): the change stays in the queue with a backoff and a message, nothing is lost.
  let conflictsDir = root.appendingPathComponent("outbox/.conflicts")
  try fm.createDirectory(at: conflictsDir, withIntermediateDirectories: true)
  try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: conflictsDir.path)
  status = 400
  code = "invalid_label"
  let stuck = UUID()
  let sentBefore = tagPatches().count
  try library.enqueueTags(Change(add: ["špatný"], remove: []), sessionID: stuck, folder: nil, base: fields)
  clock = clock.addingTimeInterval(3600)
  await library.sync()
  assert(
    library.queuedTags(stuck) == [Change(add: ["špatný"], remove: [])]
      && library.lastError?.contains("Server odmítl štítky") == true && rejected.last != stuck,
    "unparked tag edit stays queued")
  clock = clock.addingTimeInterval(5)
  await library.sync()
  assert(tagPatches().count == sentBefore + 1, "backoff before the next attempt")
  try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: conflictsDir.path)
  clock = clock.addingTimeInterval(3600)
  await library.sync()
  assert(library.queuedTags(stuck).isEmpty && rejected.last == stuck, "parks once .conflicts is writable")
  // Fixing a rejected tag during sending: removing a tag that does not exist is dropped from the request.
  status = 409
  code = "group_conflict"
  let fixed = UUID()
  try library.enqueueTags(Change(add: ["stav:a", "stav:b"], remove: []), sessionID: fixed, folder: nil, base: fields)
  late = root.appendingPathComponent("outbox/.tag-edits/" + fixed.uuidString.lowercased() + ".json")
  lateTags = ["add": ["stav:c"], "remove": ["stav:a", "stav:b"]]
  clock = clock.addingTimeInterval(3600)
  await library.sync()
  assert(library.queuedTags(fixed) == [Change(add: ["stav:c"], remove: [])])
  status = 200
  clock = clock.addingTimeInterval(3600)
  await library.sync()
  assert(
    library.pendingCount == 0 && tagPatches().last?.1["add"] as? [String] == ["stav:c"]
      && (tagPatches().last?.1["remove"] as? [String])?.isEmpty == true)
  func parked() -> Int {
    ((try? fm.contentsOfDirectory(atPath: root.appendingPathComponent("outbox/.conflicts").path)) ?? []).filter {
      $0.hasPrefix("edit-")
    }.count
  }
  assert(parked() == 7)
  // Rejected tags do not block a text edit of the same session.
  status = 409
  code = "group_conflict"
  let mixed = UUID()
  let shotDir = root.appendingPathComponent("shotDir")
  try fm.createDirectory(at: shotDir, withIntermediateDirectories: true)
  let png = cloudFixturePNG(0.4)
  try png.write(to: shotDir.appendingPathComponent("s.png"))
  try library.enqueueTags(Change(add: ["stav:a", "stav:b"], remove: []), sessionID: mixed, folder: nil, base: fields)
  try library.enqueueEdit(
    Draft(images: ["s.png"], comment: "Nový text", title: "Relace"), root: shotDir, sessionID: mixed,
    base: [sessionFingerprint(png)], original: fields, revision: "1")
  clock = clock.addingTimeInterval(3600)
  await library.sync()
  let text = ReviewStub.log.last { $0.0 == "PATCH" && !$0.1.hasSuffix("/tags") }
  assert(
    text?.1 == "/api/v1/sessions/\(mixed.uuidString.lowercased())" && json(text!.2)["comment"] as? String == "Nový text"
      && library.pendingCount == 0 && parked() == 8)
  // Stopping sync: pending tags are in the folder's queue and can be parked together with the part being sent.
  let stoppedID = UUID()
  try library.enqueueTags(Change(add: ["stav:d"], remove: []), sessionID: stoppedID, folder: nil, base: fields)
  let items = library.folderQueue(folder: UUID(), sessions: [stoppedID])
  assert(items.count == 1 && library.editFields(items[0]) == fields)
  try library.parkStopped(items[0])
  assert(library.pendingCount == 0 && parked() == 9)
  print(
    "PASS: tag diff waits offline, nets out in the outbox, goes via PATCH /tags, keeps changes queued in flight; rejected tags are set aside without blocking text, or stay queued with backoff when setting aside fails"
  )

  // A manual change of the tags line in a cloud .md: the difference goes into the queue, the file stays untouched for downloads.
  status = 503
  code = "unavailable"
  let base = root.appendingPathComponent("cloud")
  try fm.createDirectory(at: base, withIntermediateDirectories: true)
  let folderID = UUID()
  let sessionID = UUID()
  let file = base.appendingPathComponent("2026-12-07 Relace.md")
  let written = body("Relace", ["bug"])
  try written.write(to: file, atomically: true, encoding: .utf8)
  var topic = Topic(
    id: "cloud", name: "Cloud", detail: "", folder: base.path, combined: false, combinedFile: "N.md",
    cloudFolderID: folderID, cloudOwnerID: owner, cloudOrigin: vault.value!.endpoint)
  func record() -> SessionRecord? { SessionIndex.shared.cloud(sessionID, base: base) }
  var r = SessionRecord(
    id: sessionID.uuidString.lowercased(), file: SessionIndex.key(file), start: 0, length: (written as NSString).length,
    hash: sessionFingerprint(Data(written.utf8)), heading: "# Relace", title: "Relace", comment: "X",
    template: previousDefaultMarkdownTemplate, images: ["a.png"], notes: [:], combined: false, footer: "",
    files: [file.lastPathComponent: sessionFingerprint(Data(written.utf8))], seen: 0, base: SessionIndex.key(base),
    folder: folderID.uuidString.lowercased(), owner: owner.uuidString.lowercased(), origin: vault.value!.endpoint)
  r.tags = ["bug"]
  r.revision = "5"
  SessionIndex.shared.put(r)
  let folders = CloudFolders(
    file: root.appendingPathComponent("folders.json"), connection: { nil }, localTopics: { [] })
  let changedText = written.replacingOccurrences(of: "Tags: bug", with: "Tags: bug, stav:hotovo")
  try changedText.write(to: file, atomically: true, encoding: .utf8)
  folders.captureTagEdits(topic, base: base, library: library)
  assert(library.queuedTags(sessionID) == [Change(add: ["stav:hotovo"], remove: [])])
  // The file gets the tags line in the written form.
  let normalizedText = written.replacingOccurrences(of: "Tags: bug", with: "Tags: stav:hotovo, bug")
  assert(
    record()?.tags == ["stav:hotovo", "bug"] && (try! String(contentsOf: file, encoding: .utf8)) == normalizedText
      && record()?.files[file.lastPathComponent] == sessionFingerprint(Data(normalizedText.utf8)))
  // A repeated pass queues nothing more; another text edit is not taken as tags.
  folders.captureTagEdits(topic, base: base, library: library)
  assert(library.queuedTags(sessionID) == [Change(add: ["stav:hotovo"], remove: [])])
  try (normalizedText.replacingOccurrences(of: "Tags: stav:hotovo, bug", with: "Tags: stav:hotovo") + "\nPoznámka\n")
    .write(to: file, atomically: true, encoding: .utf8)
  folders.captureTagEdits(topic, base: base, library: library)
  assert(library.queuedTags(sessionID) == [Change(add: ["stav:hotovo"], remove: [])])
  // Deleting the whole line removes all tags.
  let withoutLine = normalizedText.replacingOccurrences(of: "Tags: stav:hotovo, bug\n\n", with: "")
  try withoutLine.write(to: file, atomically: true, encoding: .utf8)
  folders.captureTagEdits(topic, base: base, library: library)
  assert(
    library.queuedTags(sessionID) == [
      Change(add: ["stav:hotovo"], remove: []).then(Change(add: [], remove: ["stav:hotovo", "bug"]))
    ] && record()?.tags == nil && record()?.files[file.lastPathComponent] == sessionFingerprint(Data(withoutLine.utf8)))
  // A team folder without write permission: nothing is queued, the file stays changed.
  try withoutLine.replacingOccurrences(of: "# Relace\n\n", with: "# Relace\n\nTags: ui\n\n").write(
    to: file, atomically: true, encoding: .utf8)
  topic.cloudTeam = true
  topic.cloudRole = "member"
  folders.captureTagEdits(topic, base: base, library: library)
  assert(
    library.queuedTags(sessionID) == [Change(add: [], remove: ["bug"])] && record()?.tags == nil
      && folders.notices.contains { $0.contains("cizí relace") })
  // A rejected tag (in Set Aside) disappears from the file and the next edit is detected again.
  let rejectedText = body("Relace", ["bug", "zlý"])
  try rejectedText.write(to: file, atomically: true, encoding: .utf8)
  r = record()!
  r.tags = ["bug", "zlý"]
  r.files[file.lastPathComponent] = sessionFingerprint(Data(rejectedText.utf8))
  r.length = (rejectedText as NSString).length
  r.hash = r.files[file.lastPathComponent]!
  SessionIndex.shared.put(r)
  folders.tagsRejected(sessionID, Change(add: ["zlý"], remove: []))
  let backText = body("Relace", ["bug"])
  assert(
    (try! String(contentsOf: file, encoding: .utf8)) == backText && record()?.tags == ["bug"]
      && record()?.files[file.lastPathComponent] == sessionFingerprint(Data(backText.utf8)))
  print(
    "PASS: hand-edited or deleted tag line in a cloud .md is queued as a diff once, other edits and foreign team sessions are left alone"
  )
}
