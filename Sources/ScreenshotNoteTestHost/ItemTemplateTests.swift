import Foundation

@testable import ScreenshotNoteKit

// The same input and output as web tests/item-templates.test.mjs; a change here = a change there.
@MainActor func itemTemplateTests() throws {
  let utc = TimeZone(identifier: "UTC")!
  let at = parseServerDate("2026-11-22T14:05:00Z")!
  assert(formatTemplateDate(at, language: "cs", timeZone: utc) == "22. 11. 2026 14:05")
  assert(formatTemplateDate(at, language: "en", timeZone: utc) == "Nov 22, 2026, 14:05")
  assert(
    formatTemplateDate(
      parseServerDate("2026-01-02T03:04:00Z")!, language: "cs", timeZone: TimeZone(identifier: "Europe/Prague")!)
      == "2. 1. 2026 04:04")
  var note = RemoteNote(
    id: UUID(), title: "Relace ![x](https://e.test/x.png)\nDruhý", comment: "Text\n---\n![a](b)",
    template: defaultMarkdownTemplate,
    captions: ["Popis 1", "Popis 2\n\n- **[1] Element** `#btn`: klik"],
    images: [.init(index: 1, path: "/1"), .init(index: 2, path: "/2")])
  note.comments = [
    RemoteNote.Comment(author_name: "Jan `x`", body: "Celá relace", created_at: "2026-11-22T13:05:00Z"),
    RemoteNote.Comment(
      author_name: "Eva", body: "K obrázku ![p](q)", created_at: "2026-03-05T08:07:00Z", image_index: 2),
  ]
  note.author = CloudAuthor(id: nil, name: "Autor")
  let parityCs =
    "# Relace !\\[x\\](https://e.test/x.png) Druhý\n\n# Screenshots\n\n![Screenshot 1](<assets/S-1.png>)\n\nPopis 1\n\n![Screenshot 2](<assets/S-2.png>)\n\nPopis 2\n\n- **[1] Element** `#btn`: klik\n\nK obrázku !\\[p](q)\n\n`Eva` - `5. 3. 2026 08:07`\n\n# Description\n\nText\n\\---\n!\\[a](b)\n\nCelá relace\n\n`Jan 'x'` - `22. 11. 2026 13:05`\n"
  let body = cloudSessionBody(note, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc)
  assert(body == parityCs, body)
  assert(
    cloudSessionBody(note, images: ["S-1.png", "S-2.png"], language: "en", timeZone: utc).contains(
      "`Eva` - `Mar 5, 2026, 08:07`"))
  var custom = RemoteNote(
    id: note.id, title: note.title, comment: note.comment, template: "# {title}\n\n{issues}\n\n{screenshots}\n",
    captions: note.captions, images: note.images)
  custom.comments = note.comments
  custom.image_template = "### {number}\n\n{image}\n\n{description}\n\n{elements}\n\n{comments}"
  custom.comment_template = "> {text} ({name}, {date})"
  custom.issues = [
    .init(url: "https://github.com/o/r/issues/1", label: "o/r#1", title: "Bug ![t](u)"),
    .init(url: "https://x.test/a", label: "x.test", title: nil),
  ]
  let parityCustom =
    "# Relace !\\[x\\](https://e.test/x.png) Druhý\n\n- [o/r#1](<https://github.com/o/r/issues/1>) — Bug !\\[t\\](u)\n- [x.test](<https://x.test/a>)\n\n### 1\n\n![Screenshot 1](<assets/S-1.png>)\n\nPopis 1\n\n### 2\n\n![Screenshot 2](<assets/S-2.png>)\n\nPopis 2\n\n- **[1] Element** `#btn`: klik\n\n> K obrázku !\\[p](q) (Eva, 5. 3. 2026 08:07)\n"
  let customBody = cloudSessionBody(custom, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc)
  assert(customBody == parityCustom, customBody)
  // Square brackets in the title (IN-2): neither a link nor an image is created, same as on the web.
  func titled(_ title: String) -> String {
    cloudSessionBody(
      RemoteNote(id: note.id, title: title, comment: "", template: "{title}", captions: [], images: []), images: [])
  }
  assert(
    titled("[x](https://e.test) a ![y](z)") == "\\[x\\](https://e.test) a !\\[y\\](z)\n",
    titled("[x](https://e.test) a ![y](z)"))
  var issue = RemoteNote(id: note.id, title: "T", comment: "", template: "{issues}", captions: [], images: [])
  issue.issues = [.init(url: "https://x.test/1", label: "X-1", title: "T [u](https://evil.example)")]
  assert(cloudSessionBody(issue, images: []) == "- [X-1](<https://x.test/1>) — T \\[u\\](https://evil.example)\n")
  // The author name also inserts no link or image (IN-2); the output matches web exportMarkdown.
  var authored = RemoteNote(id: note.id, title: "T", comment: "", template: "{author}", captions: [], images: [])
  authored.author = CloudAuthor(id: nil, name: "Eva [win](https://evil.example) ![p](q)")
  assert(
    cloudSessionBody(authored, images: []) == "Eva \\[win\\](https://evil.example) !\\[p\\](q)\n",
    cloudSessionBody(authored, images: []))
  // Reading back returns the original title including backslashes (like marked.parseInline on the web).
  for title in ["![x](u) [v](w)", "RegEx \\[draft]", "a \\\\[b]\\", "---", "\\---", "!\\[literal]"] {
    let line = titled(title).trimmingCharacters(in: .newlines)
    assert(unescapeTitle(line) == title && imageLinkNames(line).isEmpty && !line.hasPrefix("---"), line)
  }
  // An older Note.md (only ![ and --- escaped) reads the same as before.
  for (old, title) in [
    ("Relace !\\[x](https://e.test/x.png) Druhý", "Relace ![x](https://e.test/x.png) Druhý"), ("\\---", "---"),
    ("Plain title", "Plain title"), ("a\\b", "a\\b"), ("!\\\\[literal]", "!\\[literal]"),
  ] {
    assert(unescapeTitle(old) == title, old)
  }
  try reopenedTitleTests()
  print(
    "PASS: session and issue titles escape \\ [ ] like the web (no links or images), and both new and older Note.md titles read back unchanged"
  )
  // Without the new fields (older server) nothing extra is encoded and the built-in templates are rendered.
  let plain = RemoteNote(
    id: note.id, title: "T", comment: "", template: defaultMarkdownTemplate, captions: ["A", ""],
    images: [.init(index: 1, path: "/1"), .init(index: 2, path: "/2")])
  let encoded = String(data: try JSONEncoder().encode(plain), encoding: .utf8)!
  assert(!encoded.contains("issues") && !encoded.contains("image_template"), encoded)
  assert(
    cloudSessionBody(plain, images: ["S-1.png", "S-2.png"])
      == "# T\n\n# Screenshots\n\n![Screenshot 1](<assets/S-1.png>)\n\nA\n\n![Screenshot 2](<assets/S-2.png>)\n\n# Description\n"
  )
  print(
    "PASS: comment and image templates match the web export byte for byte ({date} cs/en, image comments, {elements}, {issues}, escaping)"
  )

  assert(renderParagraphs("{a}\n\nX {b}\n\n{b}\n\n{c}", ["a": "1", "b": "", "c": "{a}"]) == "1\n\nX \n\n{a}")
  assert(
    splitElements("A\n\n- **[1] Kresba**: x\n  dál\n- **[2] Element**") == (
      "A", "- **[1] Kresba**: x\n  dál\n- **[2] Element**"
    ))
  assert(splitElements("A\n\n- seznam") == ("A\n\n- seznam", ""))
  assert(checkItemTemplate("image", defaultImageTemplate).valid && !checkItemTemplate("image", "{description}").valid)
  assert(
    checkItemTemplate("comment", defaultCommentTemplate + " {foo}").unknown == ["foo"]
      && !checkItemTemplate("comment", "").valid)
  // Local export and reading back captions with a custom image template.
  let template = "### {number}\n\n{image}\n\n**{description}**\n\n{elements}"
  let screenshots = renderImageBlocks(
    [ImageBlock(name: "a.png", caption: "První\n\n- **[1] Kresba**: x"), ImageBlock(name: "b.png", caption: "Druhý")],
    template: template)
  assert(
    screenshots
      == "### 1\n\n![Screenshot 1](<assets/a.png>)\n\n**První**\n\n- **[1] Kresba**: x\n\n### 2\n\n![Screenshot 2](<assets/b.png>)\n\n**Druhý**",
    screenshots)
  let session = renderSessionTemplate(defaultMarkdownTemplate, title: "T", screenshots: screenshots, text: "X")
  let parsed = parsedSession(defaultMarkdownTemplate, session, imageTemplate: template)
  assert(
    parsed?.2 == ["a.png", "b.png"] && parsed?.3["a.png"] == "První\n\n- **[1] Kresba**: x"
      && parsed?.3["b.png"] == "Druhý", String(describing: parsed))
  // The default template reads captions as before.
  let simple = renderSessionTemplate(
    defaultMarkdownTemplate, title: "T",
    screenshots: renderImageBlocks([ImageBlock(name: "a.png", caption: "Popis")], template: nil), text: "X")
  assert(parsedSession(defaultMarkdownTemplate, simple)?.3["a.png"] == "Popis")
  // A description before the image belongs to the following link.
  let before = "{description}\n\n{image}"
  let reversed = renderSessionTemplate(
    defaultMarkdownTemplate, title: "T",
    screenshots: renderImageBlocks(
      [ImageBlock(name: "a.png", caption: "Jedna"), ImageBlock(name: "b.png", caption: "Dvě")], template: before),
    text: "X")
  let reread = parsedSession(defaultMarkdownTemplate, reversed, imageTemplate: before)
  assert(reread?.3["a.png"] == "Jedna" && reread?.3["b.png"] == "Dvě", String(describing: reread))
  // Image comments of a cloud session are not part of the caption.
  let withImageComment = cloudSessionBody(note, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc)
  let cloudRead = parsedSession(
    defaultMarkdownTemplate, withImageComment,
    comments: cloudImageComments(note, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc))
  assert(
    cloudRead?.3["S-2.png"] == "Popis 2\n\n- **[1] Element** `#btn`: klik" && cloudRead?.3["S-1.png"] == "Popis 1",
    String(describing: cloudRead))
  let customRead = parsedSession(
    custom.template, customBody, imageTemplate: custom.image_template,
    comments: cloudImageComments(custom, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc))
  assert(customRead?.3["S-2.png"] == "Popis 2\n\n- **[1] Element** `#btn`: klik", String(describing: customRead))
  // A comment template without literals does not delete captions; fields on both sides of the image, and the previous image's comments.
  var plainComments = custom
  plainComments.comment_template = "{text}"
  plainComments.image_template = "{description}\n\n{image}\n\n{elements}\n\n{comments}"
  let both = cloudSessionBody(plainComments, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc)
  let bothRead = parsedSession(
    plainComments.template, both, imageTemplate: plainComments.image_template,
    comments: cloudImageComments(plainComments, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc))
  assert(
    bothRead?.3["S-1.png"] == "Popis 1" && bothRead?.3["S-2.png"] == "Popis 2\n\n- **[1] Element** `#btn`: klik",
    String(describing: bothRead))
  var shifted = plainComments
  shifted.comments = [
    RemoteNote.Comment(author_name: "Eva", body: "K prvnímu", created_at: "2026-03-05T08:07:00Z", image_index: 1)
  ]
  let shiftedRead = parsedSession(
    shifted.template, cloudSessionBody(shifted, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc),
    imageTemplate: shifted.image_template,
    comments: cloudImageComments(shifted, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc))
  assert(
    shiftedRead?.3["S-2.png"] == "Popis 2\n\n- **[1] Element** `#btn`: klik" && shiftedRead?.3["S-1.png"] == "Popis 1",
    String(describing: shiftedRead))
  // The first image's annotations do not belong to the second image's description.
  let around = "{description}\n\n{image}\n\n{elements}"
  let aroundRead = parsedSession(
    defaultMarkdownTemplate,
    renderSessionTemplate(
      defaultMarkdownTemplate, title: "T",
      screenshots: renderImageBlocks(
        [
          ImageBlock(name: "a.png", caption: "Jedna\n\n- **[1] Kresba**: x"), ImageBlock(name: "b.png", caption: "Dvě"),
        ], template: around), text: "X"), imageTemplate: around)
  assert(
    aroundRead?.3["a.png"] == "Jedna\n\n- **[1] Kresba**: x" && aroundRead?.3["b.png"] == "Dvě",
    String(describing: aroundRead))
  let leading = parsedSession(
    defaultMarkdownTemplate,
    renderSessionTemplate(
      defaultMarkdownTemplate, title: "T",
      screenshots: renderImageBlocks(
        [ImageBlock(name: "a.png", caption: "- **[1] Kresba**: x\n\nVýklad")], template: around), text: "X"),
    imageTemplate: around)
  assert(leading?.3["a.png"] == "- **[1] Kresba**: x\n\nVýklad", String(describing: leading))
  let spaced = "\n\n**{description}** {image}"
  let spacedRead = parsedSession(
    defaultMarkdownTemplate,
    renderSessionTemplate(
      defaultMarkdownTemplate, title: "T",
      screenshots: renderImageBlocks(
        [ImageBlock(name: "a.png", caption: "Jedna"), ImageBlock(name: "b.png", caption: "Dvě")], template: spaced),
      text: "X"), imageTemplate: spaced)
  assert(spacedRead?.3["a.png"] == "Jedna" && spacedRead?.3["b.png"] == "Dvě", String(describing: spacedRead))
  // A comment equal to part of the description, and the next image's comments before it.
  var echo = custom
  echo.comment_template = "{text}"
  echo.image_template = "{comments}\n\n{image}\n\n{description}"
  echo.comments = [
    RemoteNote.Comment(author_name: "Eva", body: "1", created_at: "2026-03-05T08:07:00Z", image_index: 1),
    RemoteNote.Comment(author_name: "Eva", body: "Další", created_at: "2026-03-05T08:07:00Z", image_index: 2),
  ]
  let echoRead = parsedSession(
    echo.template, cloudSessionBody(echo, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc),
    imageTemplate: echo.image_template,
    comments: cloudImageComments(echo, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc))
  assert(
    echoRead?.3["S-1.png"] == "Popis 1" && echoRead?.3["S-2.png"] == "Popis 2\n\n- **[1] Element** `#btn`: klik",
    String(describing: echoRead))
  // A comment equal to another image's description deletes nothing; a comment with a literal in a paragraph is removed.
  var same = custom
  same.comment_template = "{text}"
  same.image_template = nil
  same.comments = [
    RemoteNote.Comment(author_name: "Eva", body: "Popis 1", created_at: "2026-03-05T08:07:00Z", image_index: 2)
  ]
  let sameRead = parsedSession(
    same.template, cloudSessionBody(same, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc),
    imageTemplate: same.image_template,
    comments: cloudImageComments(same, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc))
  assert(
    sameRead?.3["S-1.png"] == "Popis 1" && sameRead?.3["S-2.png"] == "Popis 2\n\n- **[1] Element** `#btn`: klik",
    String(describing: sameRead))
  var labeled = same
  labeled.image_template = "{image}\n\n{description}\n\nComment: {comments}"
  let labeledRead = parsedSession(
    labeled.template, cloudSessionBody(labeled, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc),
    imageTemplate: labeled.image_template,
    comments: cloudImageComments(labeled, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc))
  assert(
    labeledRead?.3["S-1.png"] == "Popis 1" && labeledRead?.3["S-2.png"] == "Popis 2\n\n- **[1] Element** `#btn`: klik",
    String(describing: labeledRead))
  var tight = same
  tight.image_template = "{image}\n{comments}\n\n{description}"
  let tightRead = parsedSession(
    tight.template, cloudSessionBody(tight, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc),
    imageTemplate: tight.image_template,
    comments: cloudImageComments(tight, images: ["S-1.png", "S-2.png"], language: "cs", timeZone: utc))
  assert(tightRead?.3["S-2.png"] == "Popis 2\n\n- **[1] Element** `#btn`: klik", String(describing: tightRead))
  var echoLine = RemoteNote(
    id: note.id, title: "T", comment: "X", template: defaultMarkdownTemplate, captions: ["First\necho\nLast"],
    images: [.init(index: 1, path: "/1")])
  echoLine.comment_template = "{text}"
  echoLine.image_template = "{image}\n\n{comments}\n\n{description}"
  echoLine.comments = [
    RemoteNote.Comment(author_name: "Eva", body: "echo", created_at: "2026-03-05T08:07:00Z", image_index: 1)
  ]
  let echoLineRead = parsedSession(
    echoLine.template, cloudSessionBody(echoLine, images: ["S-1.png"], language: "cs", timeZone: utc),
    imageTemplate: echoLine.image_template,
    comments: cloudImageComments(echoLine, images: ["S-1.png"], language: "cs", timeZone: utc))
  assert(echoLineRead?.3["S-1.png"] == "First\necho\nLast", String(describing: echoLineRead))
  let numbered = "{image}\n\n{description}\n\n{number}"
  let numberedRead = parsedSession(
    defaultMarkdownTemplate,
    renderSessionTemplate(
      defaultMarkdownTemplate, title: "T",
      screenshots: renderImageBlocks(
        [ImageBlock(name: "a.png", caption: "Caption"), ImageBlock(name: "b.png", caption: "Dvě")], template: numbered),
      text: "X"), imageTemplate: numbered)
  assert(numberedRead?.3["a.png"] == "Caption" && numberedRead?.3["b.png"] == "Dvě", String(describing: numberedRead))
  // A description on the same line before the image.
  let inline = "**{description}** {image}"
  let inlineRead = parsedSession(
    defaultMarkdownTemplate,
    renderSessionTemplate(
      defaultMarkdownTemplate, title: "T",
      screenshots: renderImageBlocks(
        [ImageBlock(name: "a.png", caption: "Jedna"), ImageBlock(name: "b.png", caption: "Dvě")], template: inline),
      text: "X"), imageTemplate: inline)
  assert(inlineRead?.3["a.png"] == "Jedna" && inlineRead?.3["b.png"] == "Dvě", String(describing: inlineRead))
  print(
    "PASS: image template paragraphs, {elements} split, template checks and caption parsing with a custom image template"
  )
}

/// A reopened cloud session has the same title in the draft as on the server, whether the block is found via the index or parsed from Markdown.
/// Otherwise saving without changes would send a rename.
@MainActor private func reopenedTitleTests() throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-title-tests-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  defer { SessionIndex.shared = previousIndex }
  var topic = Topic(
    id: "titles", name: "Titles", detail: "", folder: root.appendingPathComponent("cloud").path, combined: false,
    combinedFile: "N.md")
  topic.cloudFolderID = UUID()
  try fm.createDirectory(at: root.appendingPathComponent("cloud/assets"), withIntermediateDirectories: true)
  try Data([1]).write(to: root.appendingPathComponent("cloud/assets/s.png"))
  for title in ["a\\[b]", "[draft] \\x", "Plain", "x !\\[y"] {
    for render in [titleWithoutLinks, serverTitle] {
      // Text from the server is raw; escaped in Markdown, not in the index.
      let comment = "c !\\[d"
      let caption = "e !\\[f"
      SessionIndex.shared = SessionIndex(file: root.appendingPathComponent(UUID().uuidString + ".json"))
      let id = UUID().uuidString.lowercased()
      let file = root.appendingPathComponent("cloud/" + id + ".md")
      let body = renderSessionTemplate(
        defaultMarkdownTemplate, title: render(title),
        screenshots: renderImageBlocks(
          [ImageBlock(name: "s.png", caption: escapeServerMarkdown(caption))], template: nil),
        text: escapeServerMarkdown(comment))
      try Data(body.utf8).write(to: file)
      writeSessionTag(file, id)
      SessionIndex.shared.put(
        SessionRecord(
          id: id, file: SessionIndex.key(file), start: 0, length: (body as NSString).length,
          hash: sessionFingerprint(Data(body.utf8)), heading: firstLine(body), title: title, comment: comment,
          template: defaultMarkdownTemplate, images: ["s.png"], notes: ["s.png": caption], combined: false, footer: "",
          files: [file.lastPathComponent: fileHash(file) ?? ""], seen: 0,
          base: SessionIndex.key(URL(fileURLWithPath: topic.folder))))
      let indexed = try previousSessions(for: topic).first { $0.target.session == id }!
      let indexedDraft = try workingDraft(from: indexed, topic: topic, root: try temp(root))
      assert(indexed.titleFromIndex && indexedDraft.title == title, "index title " + title)
      assert(
        indexedDraft.comment == comment && indexedDraft.imageNotes?[indexedDraft.images[0]] == caption,
        "index text " + indexedDraft.comment)
      // A locally edited block (fingerprint does not match, the block is parsed): the title is still taken from the record, in the new and the older form.
      let escapedComment = escapeServerMarkdown(comment)
      assert(body.contains(escapedComment), "comment in body")
      try Data(body.replacingOccurrences(of: escapedComment, with: escapedComment + " upraveno").utf8).write(to: file)
      let edited = try previousSessions(for: topic).first { $0.target.session == id }!
      let editedDraft = try workingDraft(from: edited, topic: topic, root: try temp(root))
      assert(edited.titleFromIndex && editedDraft.title == title, "edited block title " + title)
      // A parsed block: text from Markdown is unescaped.
      assert(
        !edited.textFromIndex && editedDraft.comment == comment + " upraveno"
          && editedDraft.imageNotes?[editedDraft.images[0]] == caption, "edited text " + editedDraft.comment)
      // Without the index (xattr only) the title is parsed from Markdown.
      SessionIndex.shared = SessionIndex(file: root.appendingPathComponent(UUID().uuidString + ".json"))
      let parsed = try previousSessions(for: topic).first { $0.target.session == id }!
      let parsedDraft = try workingDraft(from: parsed, topic: topic, root: try temp(root))
      // Without the index only the new form reads titles exactly (an older literal \[ loses its backslash, see the PR description).
      assert(
        !parsed.titleFromIndex
          && (parsedDraft.title == title || render(title) == serverTitle(title) && title.contains("\\")),
        "parsed title " + title)
      try fm.removeItem(at: file)
    }
  }
  // Render version 6: only records with a title or issue containing [ ] or \ are rendered again.
  assert(
    renderUpToDate(5, title: "Plain *x* ---", combined: false)
      && !renderUpToDate(5, title: "[x](https://e.test)", combined: false)
      && !renderUpToDate(5, title: "a\\b", combined: false) && renderUpToDate(6, title: "[x]", combined: false)
      && !renderUpToDate(4, title: "Plain", combined: false))
  var old = SessionRecord(
    id: "x", file: "", start: 0, length: 0, hash: "", heading: "", title: "Plain", comment: "", template: "",
    images: [], notes: [:], combined: false, footer: "", files: [:], seen: 0)
  old.render = 5
  var withIssue = RemoteNote(id: UUID(), title: "Plain", comment: "", template: "", captions: [], images: [])
  withIssue.issues = [.init(url: "https://x.test/1", label: "X-1", title: "T [u](https://evil.example)")]
  assert(
    CloudFolders.renderCurrent(
      old, RemoteNote(id: UUID(), title: "Plain", comment: "", template: "", captions: [], images: []), combined: false)
      && !CloudFolders.renderCurrent(old, withIssue, combined: false)
      && CloudFolders.renderCurrent(old, withIssue, combined: true)
      && renderUpToDate(5, title: "[x](https://e.test)", combined: true))
  // Version 5 already escaped an issue label with [ ]: nothing is rendered again because of it.
  var bracketLabel = RemoteNote(id: UUID(), title: "Plain", comment: "", template: "", captions: [], images: [])
  bracketLabel.issues = [.init(url: "https://x.test/1", label: "X[1]", title: nil)]
  assert(CloudFolders.renderCurrent(old, bracketLabel, combined: false), "label escaped in v5")
  print(
    "PASS: a reopened cloud session keeps its server title via the index, after a local edit and in the older format; only notes whose titles need escaping render again"
  )
}
private func temp(_ root: URL) throws -> URL {
  let url = root.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: url, withIntermediateDirectories: true)
  return url
}
