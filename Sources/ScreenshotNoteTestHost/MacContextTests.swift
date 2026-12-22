import AppKit

@testable import ScreenshotNoteKit

/// Black text on white, 2 lines; `covered` paints over the first one like an annotation.
private func textPNG(_ lines: [String], covered: Bool = false) -> Data {
  let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: 900, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  NSGraphicsContext.saveGraphicsState()
  defer { NSGraphicsContext.restoreGraphicsState() }
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
  NSColor.white.setFill()
  NSRect(x: 0, y: 0, width: 900, height: 200).fill()
  for (index, line) in lines.enumerated() {
    (line as NSString).draw(
      at: NSPoint(x: 40, y: 120 - CGFloat(index) * 90),
      withAttributes: [.font: NSFont.systemFont(ofSize: 44), .foregroundColor: NSColor.black])
  }
  if covered {
    NSColor.black.setFill()
    NSRect(x: 0, y: 100, width: 900, height: 100).fill()
  }
  NSGraphicsContext.current?.flushGraphics()
  return bitmap.representation(using: .png, properties: [:])!
}
private func textLines(_ context: [String: Any]) -> [String]? {
  ((context["mac"] as? [String: Any])?["text"] as? [String: Any]).map { text in
    (text["lines"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
  }
}

/// ADR 0010: app, system and image text in the context, with and without a browser.
@MainActor func macContextTests() async throws {
  func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw BrowserBridgeError(message: message) }
  }
  let root = fm.temporaryDirectory.appendingPathComponent("sn-mac-context-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  let suite = "ScreenshotNoteTests.\(UUID().uuidString)"
  let previousDefaults = CloudContextPolicies.defaults
  CloudContextPolicies.defaults = UserDefaults(suiteName: suite)!
  let language = AppLanguage.override
  AppLanguage.override = "en"
  let wait = ImageText.saveWait
  // The first recognition of a process loads the models.
  ImageText.saveWait = 60
  defer {
    SessionIndex.shared = previousIndex
    CloudContextPolicies.defaults.removePersistentDomain(forName: suite)
    CloudContextPolicies.defaults = previousDefaults
    AppLanguage.override = language
    ImageText.saveWait = wait
  }

  // The captured window: never this app, a region by its center, a display by the frontmost app.
  func window(_ pid: Int, _ rect: CGRect, _ title: String, layer: Int = 0) -> [String: Any] {
    [
      kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer, kCGWindowName as String: title,
      kCGWindowOwnerName as String: "Owner \(pid)",
      kCGWindowBounds as String: rect.dictionaryRepresentation as NSDictionary,
    ]
  }
  let windows = [
    window(1, CGRect(x: 0, y: 0, width: 1000, height: 1000), "own"),
    window(2, CGRect(x: 0, y: 0, width: 1000, height: 30), "menu bar", layer: 25),
    window(3, CGRect(x: 0, y: 0, width: 120, height: 120), "corner"),
    window(4, CGRect(x: 0, y: 0, width: 600, height: 600), "middle"),
    window(5, CGRect(x: 0, y: 0, width: 1000, height: 1000), "back"),
    window(6, CGRect(x: 2000, y: 0, width: 500, height: 500), "other display"),
  ]
  func title(_ area: CGRect, region: Bool, front: pid_t? = nil) -> String? {
    capturedWindow(windows, area: area, region: region, front: front, own: 1)?[kCGWindowName as String] as? String
  }
  let display = CGRect(x: 0, y: 0, width: 1000, height: 1000)
  try check(title(CGRect(x: 100, y: 100, width: 400, height: 400), region: true) == "middle", "region under its center")
  try check(
    title(CGRect(x: 700, y: 700, width: 100, height: 100), region: true) == "back", "region over the back window")
  try check(title(CGRect(x: 1200, y: 0, width: 50, height: 50), region: true) == nil, "region over the desktop")
  try check(title(display, region: false, front: 5) == "back", "display describes the frontmost app")
  try check(
    title(display, region: false) == "corner" && title(display, region: false, front: 6) == "corner",
    "without the frontmost app on the display its topmost window counts")
  // Facts: a process that is gone keeps its name from the window list; only strings within the limit.
  let gone = window(99_999_999, display, String(repeating: "é👍", count: 300))
  let facts = MacContext.current(area: display, region: true, windows: [gone])
  let app = facts["app"] as? [String: Any], system = facts["system"] as? [String: Any]
  try check(
    app?["name"] as? String == "Owner 99999999" && (app?["window"] as? String)?.utf16.count == 300
      && app?["version"] == nil && Set(facts.keys) == ["app", "system"], "app facts: \(facts)")
  try check(
    (system?["macos"] as? String)?.range(of: #"^\d+\.\d+(\.\d+)? \(\w+\)$"#, options: .regularExpression) != nil
      && ["arm64", "x86_64"].contains(system?["arch"] as? String)
      && ["light", "dark"].contains(system?["appearance"] as? String), "system facts: \(system ?? [:])")
  try check(
    MacContext.current(area: display, region: true, windows: [])["app"] == nil, "a region over the desktop has no app")
  print("PASS: the captured app is the window under a region or the frontmost one of a display, never this app")

  // Files: without a browser only the Mac part; with a bundle it is added; a `mac` key from the extension is dropped.
  let mac: [String: Any] = [
    "app": ["name": "Xco`de", "version": "26.1", "window": "Secret window"], "system": ["macos": "15.2 (24C101)"],
  ]
  let macOnly = CaptureContextFiles.combining(nil, mac: mac, text: true)!
  try check(
    Set(json(macOnly.context).keys) == ["format", "version", "capturedAt", "mac"] && macOnly.har == nil,
    "context without a browser: \(json(macOnly.context))")
  try check(CaptureContextFiles.combining(nil, mac: [:], text: false) == nil, "nothing to keep writes no file")
  let bundle = CaptureContextFiles(
    bundle: Data(
      #"{"format":"screenshot-note-context","version":1,"page":{"url":"https://app.test/x"},"mac":{"app":{"name":"fake"}}}"#
        .utf8))!
  try check(json(bundle.context)["mac"] == nil, "mac key from the extension accepted")
  let both = json(CaptureContextFiles.combining(bundle, mac: mac, text: true)!.context)
  try check(
    (both["page"] as? [String: Any])?["url"] as? String == "https://app.test/x"
      && NSDictionary(dictionary: both["mac"] as? [String: Any] ?? [:]).isEqual(to: mac),
    "browser bundle with the Mac part")

  // Policy: on by default for local folders, off for a cloud policy stored before the switches existed.
  let stored = #"{"enabled":true,"includeConsole":true}"#
  let localPolicy = try JSONDecoder().decode(ContextPolicy.self, from: Data(stored.utf8))
  try check(localPolicy.includeApp && localPolicy.includeImageText, "local folder policy without the new switches")
  let legacy = UUID(), partial = UUID(), broken = UUID()
  CloudContextPolicies.defaults.set(
    Data(
      """
      {"\(legacy.uuidString.lowercased())":\(stored),"\(broken.uuidString.lowercased())":"on",
      "\(partial.uuidString.lowercased())":{"enabled":true,"includeApp":true}}
      """.utf8), forKey: CloudContextPolicies.key)
  func off(_ id: UUID) -> Bool {
    let policy = CloudContextPolicies.policy(id)
    return !policy.includeApp && !policy.includeImageText
  }
  try check(off(legacy) && CloudContextPolicies.policy(legacy).enabled, "stored cloud policy starts sending Mac data")
  try check(off(broken), "damaged cloud policy starts sending Mac data")
  try check(
    CloudContextPolicies.policy(partial).includeApp && !CloudContextPolicies.policy(partial).includeImageText,
    "each switch counts on its own")
  // Writing another folder's policy must not turn the missing switches on.
  CloudContextPolicies.set(ContextPolicy(), for: UUID())
  try check(off(legacy), "stored cloud policy changed by another folder")
  print("PASS: a cloud folder policy stored before the Mac switches reads them as off, a local one as on")

  // Text: content, position, order and limits.
  let secret = textPNG(["Password hunter", "Visible message"])
  let edited = textPNG(["Password hunter", "Visible message"], covered: true)
  let read = ImageText.shared.text(of: secret, by: .now() + 60)
  let lines = read?["lines"] as? [[String: Any]] ?? []
  try check(
    lines.map { $0["text"] as? String } == ["Password hunter", "Visible message"] && read?["truncated"] == nil,
    "recognized text: \(lines)")
  let rect = lines.first?["rect"] as? [Int] ?? []
  try check(
    rect.count == 4 && (20...60).contains(rect[0]) && (10...60).contains(rect[1]) && (25...70).contains(rect[3]),
    "line position in pixels from the top left: \(rect)")
  let size = CGSize(width: 1000, height: 100_000)
  func many(_ count: Int, _ text: String) -> [String: Any]? {
    ImageText.json(
      (0..<count).reversed().map { (text, CGRect(x: 1, y: CGFloat($0) * 20, width: 50, height: 10)) }, size: size)
  }
  func count(_ value: [String: Any]?) -> Int { (value?["lines"] as? [Any])?.count ?? 0 }
  try check(count(many(500, "a")) == 500 && many(500, "a")?["truncated"] == nil, "500 lines fit")
  try check(count(many(501, "a")) == 500 && many(501, "a")?["truncated"] as? Bool == true, "501 lines are cut")
  let long = many(200, String(repeating: "x", count: 600))
  try check(
    count(long) == 131 && long?["truncated"] as? Bool == true
      && ((long?["lines"] as? [[String: Any]])?[0]["text"] as? String)?.count == 500, "line and total size limits")
  let row = ImageText.json(
    [
      ("right", CGRect(x: 500, y: 10, width: 50, height: 20)), ("below", CGRect(x: 0, y: 60, width: 50, height: 20)),
      ("left", CGRect(x: 0, y: 13, width: 50, height: 20)),
    ], size: size)
  try check(
    (row?["lines"] as? [[String: Any]])?.map { $0["text"] as? String } == ["left", "right", "below"], "reading order")
  try check(many(0, "a") == nil && ImageText.shared.text(of: Data([1]), by: .now() + 60) == nil, "no text, no key")
  print("PASS: image text has pixel positions, reading order and the contract's limits")

  // Staleness: a slow recognition of the original must not end up at the edited image, whatever finishes when.
  let release = DispatchSemaphore(value: 0)
  let slow = ImageText { image in
    release.wait()
    return ["lines": [["text": image == secret ? "old" : "new"]]]
  }
  func first(_ value: [String: Any]?) -> String? { (value?["lines"] as? [[String: Any]])?.first?["text"] as? String }
  try check(slow.text(of: secret, by: .now()) == nil && slow.text(of: edited, by: .now()) == nil, "text is not awaited")
  release.signal()
  _ = slow.text(of: secret, by: .now() + 10)
  try check(slow.text(of: edited, by: .now()) == nil, "text of the original given for the edited image")
  release.signal()
  try check(
    first(slow.text(of: edited, by: .now() + 10)) == "new" && first(slow.text(of: secret, by: .now())) == "old",
    "text belongs to the image bytes")

  // Export. The draft file holds text of an earlier version, as after reopening a session or an interrupted edit.
  let stale: [String: Any] = ["lines": [["text": "Password hunter", "rect": [1, 1, 1, 1]]]]
  func shot(_ name: String, _ image: Data, bundle: CaptureContextFiles? = nil) throws {
    let file = root.appendingPathComponent(name)
    try image.write(to: file)
    try CaptureContextFiles.combining(bundle, mac: mac.merging(["text": stale]) { a, _ in a }, text: true)!.write(
      besides: file)
  }
  func export(_ name: String, _ policy: ContextPolicy) throws -> (
    markdown: String, context: [String: Any]?, topic: Topic
  ) {
    let dest = root.appendingPathComponent("out-" + UUID().uuidString)
    var topic = Topic(id: name, name: "L", detail: "", folder: dest.path, combined: false, combinedFile: "N.md")
    topic.contextPolicy = policy
    topic.markdownTemplate = "# {title}\n\n{screenshots}\n\n{text}\n\n{context}\n"
    try finishSession(
      Draft(images: [name], comment: "Text", title: "Mac", topic: topic, contexts: [name: name + ".context.json"]),
      root: root, folders: [topic])
    let assets = dest.appendingPathComponent("assets")
    let file = try fm.contentsOfDirectory(atPath: assets.path).first { $0.hasSuffix(".context.json") }
    let note = try fm.contentsOfDirectory(atPath: dest.path).first { $0.hasSuffix(".md") }!
    return (
      try String(contentsOf: dest.appendingPathComponent(note), encoding: .utf8),
      try file.map { json(try Data(contentsOf: assets.appendingPathComponent($0))) }, topic
    )
  }
  var noApp = ContextPolicy(), noText = ContextPolicy(), nothing = ContextPolicy()
  noApp.includeApp = false
  noText.includeImageText = false
  nothing.includeApp = false
  nothing.includeImageText = false
  try shot("a.png", secret)
  let full = try export("a.png", ContextPolicy())
  try check(textLines(full.context ?? [:]) == ["Password hunter", "Visible message"], "exported text")
  try shot("b.png", edited)
  let covered = try export("b.png", ContextPolicy())
  try check(
    textLines(covered.context ?? [:]) == ["Visible message"], "covered text exported: \(covered.context ?? [:])")
  // An immediate save: the text is not ready and nothing older takes its place.
  ImageText.saveWait = 0
  try shot("c.png", textPNG(["Password hunter", "Another message"], covered: true))
  let hurried = try export("c.png", ContextPolicy())
  ImageText.saveWait = 60
  try check(
    hurried.context != nil && textLines(hurried.context ?? [:]) == nil, "immediate save exported stale text")
  try shot("d.png", secret)
  let withoutApp = try export("d.png", noApp).context?["mac"] as? [String: Any]
  try check(withoutApp.map { Set($0.keys) } == ["text"], "app and system switched off")
  try shot("e.png", secret)
  let withoutText = try export("e.png", noText).context?["mac"] as? [String: Any]
  try check(withoutText.map { Set($0.keys) } == ["app", "system"], "image text switched off")
  try shot("f.png", secret)
  let empty = try export("f.png", nothing)
  try check(empty.context == nil && !empty.markdown.contains("[!bug]"), "empty context exported")
  try shot("g.png", secret, bundle: bundle)
  let browser = try export("g.png", nothing)
  try check(
    browser.context?["mac"] == nil && browser.context?["page"] != nil
      && browser.markdown.contains("`https://app.test/x`"),
    "browser context without the Mac parts")
  try shot("v.png", secret)
  try Data([1]).write(to: videoSidecars(root.appendingPathComponent("v.png"))[0])
  let video = try export("v.png", ContextPolicy()).context?["mac"] as? [String: Any]
  try check(video.map { Set($0.keys) } == ["app", "system"], "a video has no image text")
  print("PASS: exported image text always describes the exported image, by folder switches, never for a video")

  // Markdown: the app instead of a page, and back.
  try check(
    full.markdown.contains("> [!bug]- Context: `Xco'de 26.1`\n> - [Context](<assets/")
      && full.markdown.contains("- Screenshot 1: `Xco'de 26.1` · [Context](<assets/")
      && !full.markdown.contains("no errors") && !full.markdown.contains("Secret window"),
    "Markdown without a browser:\n\(full.markdown)")
  func label(_ mac: [String: Any]) -> String? {
    ContextSummary(CaptureContextFiles.combining(nil, mac: mac, text: true)!.context)?.mac
  }
  try check(
    label(["system": ["macos": "15.2 (24C101)"]]) == "macOS 15.2 (24C101)" && label([:]) == "Text from the image"
      && ContextSummary(bundle.context)?.mac == nil, "labels without an app")
  let summary = ContextSummary(macOnly.context)!
  try check(
    stripContextCallout("Note\n\n" + contextCallout(summary, base: "A-1", har: false)) == "Note",
    "callout without a browser is not stripped")
  // Reopening and saving again keeps the context; removing it removes the Mac part from assets/ too.
  func reopen(_ topic: Topic) throws -> (Draft, URL) {
    let work = root.appendingPathComponent("work-" + UUID().uuidString)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    let found = try previousSessions(for: topic)
    try check(
      found.count == 1 && found[0].comment == "Text" && found[0].imageNotes.values.allSatisfy(\.isEmpty),
      "reopened session texts: \(found)")
    return (try workingDraft(from: found[0], topic: topic, root: work), work)
  }
  func saved(_ topic: Topic) throws -> [String: Any]? {
    let assets = URL(fileURLWithPath: topic.folder).appendingPathComponent("assets")
    return try fm.contentsOfDirectory(atPath: assets.path).first { $0.hasSuffix(".context.json") }.map {
      json(try Data(contentsOf: assets.appendingPathComponent($0)))
    }
  }
  var (again, work) = try reopen(full.topic)
  try check(again.contexts?.count == 1, "reopened draft lost the context")
  try finishSession(again, root: work, folders: [full.topic])
  try check(
    try NSDictionary(dictionary: saved(full.topic) ?? [:]).isEqual(to: full.context ?? [:]), "re-saved context differs")
  (again, work) = try reopen(full.topic)
  let composer = Composer(draft: again, root: work)
  composer.dropImageContext(again.images[0])
  try finishSession(composer.draft, root: work, folders: [full.topic])
  try check(try saved(full.topic) == nil, "removed context keeps the Mac part")
  print("PASS: a context without a browser shows the app in Markdown, survives reopening and goes with removed context")

  // Upload: the same rules, and custom redaction lists do not block a context without a browser.
  let vault = CloudMemoryVault()
  vault.value = cloudFixtureConnection()
  let folder = UUID()
  let topic = Topic(
    id: "cloud", name: "Cloud", detail: "", folder: "", combined: false, combinedFile: "N.md", cloudFolderID: folder,
    cloudOwnerID: vault.value!.ownerID, cloudOrigin: vault.value!.endpoint)
  let queue = root.appendingPathComponent("queue")
  let library = CloudLibrary(queue: queue, vault: vault, endpoint: CloudEndpoint("https://fixture.invalid")!)
  func upload(_ name: String, _ policy: ContextPolicy?) throws -> (directory: URL, context: [String: Any]?) {
    if let policy { CloudContextPolicies.set(policy, for: folder) }
    let id = try library.enqueue(
      Draft(images: [name], comment: "", title: "T", topic: topic), root: root, folders: [topic])
    let directory = queue.appendingPathComponent(id.uuidString.lowercased())
    let attachments = library.jobs().first { $0.1.sessionID == id }?.1.attachments ?? []
    let file = directory.appendingPathComponent("1.context.json")
    try check(
      attachments.contains { $0.kind == "context" } == fm.fileExists(atPath: file.path)
        && attachments.allSatisfy {
          $0.sha256 == fileHash(directory.appendingPathComponent($0.filename))
        }, "queued attachments")
    return (directory, (try? Data(contentsOf: file)).map(json))
  }
  var redacting = ContextPolicy()
  redacting.redactHeaders = ["X-Tenant"]
  try shot("u.png", edited)
  try shot("w.png", secret, bundle: bundle)
  let sent = try upload("u.png", redacting)
  try check(
    textLines(sent.context ?? [:]) == ["Visible message"] && (sent.context?["mac"] as? [String: Any])?["app"] != nil,
    "uploaded context: \(sent.context ?? [:])")
  try check(try upload("w.png", redacting).context == nil, "browser context without the folder's redaction uploaded")
  try check(cloudAttachmentAllowed(sent.directory, index: 1, folder: folder), "queued context passes its own policy")
  for policy in [noApp, noText] {
    CloudContextPolicies.set(policy, for: folder)
    try check(!cloudAttachmentAllowed(sent.directory, index: 1, folder: folder), "switched off after queueing")
  }
  func parts(_ context: [String: Any]?) -> Set<String>? { (context?["mac"] as? [String: Any]).map { Set($0.keys) } }
  try check(parts(try upload("u.png", noApp).context) == ["text"], "upload without app and system")
  try check(parts(try upload("u.png", noText).context) == ["app", "system"], "upload without image text")
  try check(try upload("u.png", nothing).context == nil, "empty context uploaded")
  // The stored policy from before the update.
  CloudContextPolicies.defaults.set(
    Data(#"{"\#(folder.uuidString.lowercased())":\#(stored)}"#.utf8), forKey: CloudContextPolicies.key)
  try check(try upload("u.png", nil).context == nil, "an update starts uploading Mac data")
  let old = try upload("w.png", nil).context
  try check(old?["page"] != nil && old?["mac"] == nil, "an update adds Mac data to browser context")
  ImageText.saveWait = 0
  try textPNG(["Password hunter", "Third message"], covered: true).write(to: root.appendingPathComponent("u.png"))
  let early = try upload("u.png", ContextPolicy()).context
  try check(early != nil && textLines(early ?? [:]) == nil, "immediate upload sent stale text")
  print(
    "PASS: uploaded Mac context follows the folder switches also after queueing, custom redaction and stored policies")
}
