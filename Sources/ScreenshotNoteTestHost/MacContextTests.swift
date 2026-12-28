import AppKit

@testable import ScreenshotNoteKit

/// Black text on white, 2 lines; `covered` paints over the first one like an annotation.
func textPNG(_ lines: [String], covered: Bool = false) -> Data {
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
    window(7, CGRect(x: 0, y: 0, width: 1000, height: 1000), "overlay", layer: 101),
    window(8, CGRect(x: 50, y: 700, width: 300, height: 250), "floating panel", layer: 3),
    window(9, CGRect(x: 650, y: 50, width: 300, height: 200), "modal panel", layer: 8),
    window(3, CGRect(x: 280, y: 280, width: 99, height: 300), "helper"),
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
  try check(
    title(CGRect(x: 60, y: 710, width: 200, height: 200), region: true) == "floating panel"
      && title(CGRect(x: 660, y: 60, width: 100, height: 100), region: true) == "modal panel",
    "region inside a panel")
  try check(title(CGRect(x: 60, y: 710, width: 400, height: 200), region: true) == "back", "region larger than a panel")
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
  // The frontmost app has no window at all: it is named, not the app behind it. With a window elsewhere the display counts.
  let this = NSRunningApplication.current, behind = window(99_999_999, display, "behind")
  func named(_ windows: [[String: Any]], region: Bool = false) -> String? {
    (MacContext.current(area: display, region: region, windows: windows, front: this)["app"] as? [String: Any])?["name"]
      as? String
  }
  try check(
    named([behind]) == this.localizedName && named([behind], region: true) == "Owner 99999999",
    "frontmost app without a window: \(named([behind]) ?? "none")")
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

  var noApp = ContextPolicy(), noText = ContextPolicy(), nothing = ContextPolicy()
  noApp.includeApp = false
  noText.includeImageText = false
  nothing.includeApp = false
  nothing.includeImageText = false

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

  // After the deadline nothing new is started: each recognition holds the whole image in memory.
  var recognized = 0
  let late = ImageText { _ in
    recognized += 1
    return nil
  }
  for index in 0..<5 { _ = late.text(of: Data([UInt8(index)]), by: .now()) }
  _ = late.text(of: Data([9]), by: .now() + 10)
  try check(
    recognized == 1 && late.missed == 5,
    "recognitions started after the deadline: \(recognized - 1), missed \(late.missed)")

  // A Mac part that is off: the image is not read for its text and a file that cannot be cleaned does not go out.
  var asked = 0
  let kept = outgoingContext(macOnly.context, policy: noText) { _ in
    asked += 1
    return nil
  }
  try check(asked == 0 && kept == macOnly.context, "text switched off still asks for it")
  try check(
    outgoingContext(Data("{".utf8), policy: noText, text: { $0 }) == nil
      && outgoingContext(Data("{".utf8), policy: ContextPolicy(), text: { $0 }) != nil, "unreadable context")

  // "Save now" waits for the text without holding the app; quitting saves right away, each only once.
  let delegate = AppDelegate()
  let reading = DispatchSemaphore(value: 0)
  let reader = ImageText { _ in
    reading.wait()
    return nil
  }
  try textPNG(["Quick"]).write(to: root.appendingPathComponent("quick.png"))
  var saves = 0
  let quickImage = root.appendingPathComponent("quick.png")
  delegate.quickSave(afterTextOf: quickImage, limit: 60, reader: reader)({ saves += 1 })
  try check(saves == 0 && delegate.waitingQuickSaves.count == 1, "quick save did not wait for the text")
  let started = Date()
  reading.signal()
  while saves == 0, Date().timeIntervalSince(started) < 10 { try await Task.sleep(nanoseconds: 10_000_000) }
  try check(saves == 1 && delegate.waitingQuickSaves.isEmpty, "quick save after the text: \(saves)")
  let stuck = ImageText { _ in
    reading.wait()
    return nil
  }
  delegate.quickSave(afterTextOf: quickImage, limit: 0.2, reader: stuck)({ saves += 1 })
  _ = delegate.applicationShouldTerminate(.shared)
  try check(saves == 2, "quitting lost a quick save")
  try await Task.sleep(nanoseconds: 400_000_000)
  try check(saves == 2, "quick save ran twice")
  reading.signal()
  print("PASS: a quick save waits for the text without holding the app and is not lost by quitting")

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
  var redacting = everyPart
  redacting.redactHeaders = ["X-Tenant"]
  setGlobalContext(redacting)
  try shot("u.png", edited)
  try shot("w.png", secret, bundle: bundle)
  let sent = try upload("u.png", redacting)
  try check(
    textLines(sent.context ?? [:]) == ["Visible message"] && (sent.context?["mac"] as? [String: Any])?["app"] != nil,
    "uploaded context: \(sent.context ?? [:])")
  try check(try upload("w.png", redacting).context == nil, "browser context without the redaction uploaded")
  setGlobalContext(everyPart)
  try check(cloudAttachmentAllowed(sent.directory, index: 1, folder: folder), "queued context passes its own policy")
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
  ImageText.saveWait = 60
  print("PASS: uploaded Mac context follows the folder switches, custom redaction and stored policies")

  // Switches changed between queueing and sending: the browser part and the HAR go as they are, only the Mac part shrinks.
  let restore = ReviewStub.install()
  defer { restore() }
  let web = AttachmentWeb(owner: vault.value!.ownerID!)
  ReviewStub.handler = web.reply
  let recording = CaptureContextFiles(
    bundle: Data(
      #"{"format":"screenshot-note-context","version":1,"page":{"url":"https://app.test/x"},"har":{"log":{}}}"#.utf8))!
  try shot("h.png", secret, bundle: recording)
  var clock = Date()
  func sending(_ name: String) -> CloudLibrary {
    CloudLibrary(
      queue: root.appendingPathComponent(name), vault: vault, endpoint: CloudEndpoint(vault.value!.endpoint)!,
      now: { clock })
  }
  func queued(_ library: CloudLibrary, _ name: String, _ policy: ContextPolicy) throws -> String {
    CloudContextPolicies.set(policy, for: folder)
    return try library.enqueue(
      Draft(images: [name], comment: "", title: "T", topic: topic), root: root, folders: [topic]
    ).uuidString.lowercased()
  }
  let switched: [(ContextPolicy, Set<String>?)] = [(noApp, ["text"]), (noText, ["app", "system"]), (nothing, nil)]
  for (policy, left) in switched {
    let library = sending("switched")
    let id = try queued(library, "h.png", ContextPolicy())
    CloudContextPolicies.set(policy, for: folder)
    await library.sync()
    let context = web.files[id + "/context"].map(json)
    try check(
      context?["page"] != nil && parts(context) == left && web.files[id + "/har"] != nil && library.pendingCount == 0,
      "switched off after queueing: \(web.files.keys) \(context ?? [:])")
  }
  let quiet = sending("mac-only")
  try shot("bare.png", secret)
  let bare = try queued(quiet, "bare.png", ContextPolicy())
  CloudContextPolicies.set(nothing, for: folder)
  await quiet.sync()
  try check(
    web.files[bare + "/context"] == nil && quiet.pendingCount == 0 && quiet.lastError == nil,
    "a context without a browser has nothing left to send")
  // The context is over the limit and stays here; its HAR does not depend on the Mac switches.
  try shot("big.png", secret, bundle: recording)
  try Data(count: CloudAttachment.limit + 1).write(to: contextSidecars(root.appendingPathComponent("big.png"))[0])
  let oversized = sending("oversized")
  let harOnly = try queued(oversized, "big.png", nothing)
  await oversized.sync()
  try check(
    web.files[harOnly + "/har"] != nil && web.files[harOnly + "/context"] == nil, "HAR without its context not sent")

  // The first attempt ends at the HAR. What the web took is not replaced by another version, whatever the switches say.
  func interrupted(_ first: ContextPolicy, _ then: ContextPolicy, refuse: String) async throws -> [String: Any]? {
    let name = "retry-" + UUID().uuidString
    let library = sending(name)
    let id = try queued(library, "h.png", ContextPolicy())
    CloudContextPolicies.set(first, for: folder)
    web.refused = refuse
    await library.sync()
    try check(library.pendingCount == 1, "interrupted upload stays queued")
    web.refused = nil
    CloudContextPolicies.set(then, for: folder)
    clock = clock.addingTimeInterval(4000)
    // Like after a relaunch.
    let relaunched = sending(name)
    await relaunched.sync()
    try check(relaunched.pendingCount == 0 && web.files[id + "/har"] != nil, "upload finished after a relaunch")
    return web.files[id + "/context"].map(json)
  }
  try check(
    parts(try await interrupted(ContextPolicy(), noApp, refuse: "har")) == ["app", "system", "text"],
    "accepted context replaced after a switch went off")
  try check(
    parts(try await interrupted(noApp, ContextPolicy(), refuse: "har")) == ["text"],
    "accepted context replaced after a switch went on")
  try check(
    parts(try await interrupted(ContextPolicy(), noApp, refuse: "context")) == ["text"],
    "context the web did not take is sent by the current switches")
  print("PASS: Mac parts switched off after queueing are left out, the browser part and the HAR still go")

  // Saved locally from the queue: the text of the job belongs to its images and is not read again.
  func parked(_ policy: ContextPolicy?, steps: Bool = false) throws -> [String: Any]? {
    let library = sending("parked-" + UUID().uuidString)
    let id = try queued(library, "h.png", ContextPolicy())
    let (directory, job) = library.jobs().first { $0.1.sessionID.uuidString.lowercased() == id }!
    let file = directory.appendingPathComponent("1.context.json")
    var context = json(try Data(contentsOf: file))
    var mac = context["mac"] as? [String: Any] ?? [:]
    mac["text"] = ["lines": [["text": "Text of the job", "rect": [1, 1, 1, 1]]]]
    if steps {
      let button = ClickTarget(role: "button", name: "Clicked")
      mac["steps"] = macSteps(
        [RecordedStep(t: 1, app: "A", click: .init(t: 1, x: 1, y: 1, button: .left), target: button)], names: true)
    }
    context["mac"] = mac
    try JSONSerialization.data(withJSONObject: context).write(to: file)
    if let policy {
      CloudContextPolicies.set(policy, for: folder)
    } else {
      CloudContextPolicies.defaults.removeObject(forKey: CloudContextPolicies.key)
    }
    try library.park(directory, job, reason: "test")
    let dest = root.appendingPathComponent("parked-out-" + UUID().uuidString)
    try library.saveParkedLocally(library.parkedItems[0], to: dest)
    let assets = dest.appendingPathComponent("assets")
    let saved = try fm.contentsOfDirectory(atPath: assets.path)
    try check(saved.contains { $0.hasSuffix(".har") }, "HAR of a parked upload")
    return try saved.first { $0.hasSuffix(".context.json") }.map {
      json(try Data(contentsOf: assets.appendingPathComponent($0)))
    }
  }
  ImageText.saveWait = 0
  let whole = try parked(ContextPolicy())
  try check(
    textLines(whole ?? [:]) == ["Text of the job"] && parts(whole) == ["app", "system", "text"],
    "parked upload lost its text: \(whole ?? [:])")
  try check(parts(try parked(noApp)) == ["text"], "parked upload saved with the app switched off")
  try check(parts(try parked(noText)) == ["app", "system"], "parked upload saved with the text switched off")
  func targets(_ context: [String: Any]?) -> [[String: String]] {
    let steps = (context?["mac"] as? [String: Any])?["steps"] as? [String: Any]
    return (steps?["items"] as? [[String: Any]] ?? []).compactMap { $0["target"] as? [String: String] }
  }
  try check(
    targets(try parked(ContextPolicy(), steps: true)) == [["role": "button", "name": "Clicked"]], "parked steps")
  for off in [\ContextPolicy.includeElements, \.includeElementText] {
    var policy = ContextPolicy()
    policy[keyPath: off] = false
    let context = try parked(policy, steps: true)
    try check(
      targets(context) == [["role": "button"]] && textLines(context ?? [:]) == ["Text of the job"],
      "parked upload saved with names of clicked elements: \(targets(context))")
  }
  var disabled = ContextPolicy()
  disabled.enabled = false
  for policy in [disabled, nil] {
    let context = try parked(policy)
    try check(context?["page"] != nil && parts(context) == nil, "parked upload saved with the context off")
  }
  print("PASS: a parked upload saved locally keeps the text of its images, within the folder switches")
}

/// Upload server that keeps the attachments by "<session>/<kind>".
private final class AttachmentWeb {
  let owner: UUID
  var files: [String: Data] = [:]
  /// This kind ends with 503.
  var refused: String?
  private var committed: Set<String> = []
  init(owner: UUID) { self.owner = owner }
  func reply(_ method: String, _ path: String, _ body: Data) -> (Int, Any) {
    let parts = path.split(separator: "/").map(String.init)
    if path == "/api/v1/me" { return (200, ["data": ["id": owner.uuidString]]) }
    guard parts.count >= 4 else { return (404, ["error": ["code": "not_found"]]) }
    let id = parts[3]
    if parts[2] == "uploads" {
      if parts.last == "commit" { committed.insert(id) }
      if parts.count == 6 { return (200, ["data": [:]]) }
      let done = committed.contains(id)
      return (
        200,
        [
          "data": [
            "session_id": id, "state": done ? "committed" : "uploading",
            "manifest_digest": String(repeating: "a", count: 64), "confirmed_indices": done ? [1] : [],
          ]
        ]
      )
    }
    if parts.count == 7, method == "PUT" {
      if parts[6] == refused { return (503, ["error": ["code": "unavailable"]]) }
      let sent = ReviewStub.headers[path] ?? [:]
      guard sent["x-sha256"] == sessionFingerprint(body), sent["x-bytes"] == String(body.count) else {
        return (409, ["error": ["code": "job_conflict"]])
      }
      files[id + "/" + parts[6]] = body
      return (200, ["data": [:]])
    }
    guard parts.count == 4, method == "GET" else { return (404, ["error": ["code": "not_found"]]) }
    let attachments = files.filter { $0.key.hasPrefix(id + "/") }.map { key, data in
      [
        "kind": String(key.dropFirst(id.count + 1)), "bytes": data.count, "sha256": sessionFingerprint(data),
        "path": path + "/attachments/1/" + key.dropFirst(id.count + 1),
      ] as [String: Any]
    }
    return (
      200,
      [
        "data": [
          "id": id, "title": "T", "comment": "", "template": "", "captions": [""],
          "images": [["index": 1, "path": path + "/images/1", "attachments": attachments] as [String: Any]],
        ] as [String: Any]
      ]
    )
  }
}
