import AppKit

@testable import ScreenshotNoteKit

// Browser context: window target, bundle split, export, collisions, deletion, reopening and an old draft.
@MainActor func captureContextTests() async throws {
  func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw BrowserBridgeError(message: message) }
  }
  let root = fm.temporaryDirectory.appendingPathComponent("sn-context-" + UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let language = AppLanguage.override
  AppLanguage.override = "cs"
  defer { AppLanguage.override = language }

  // Target: the topmost layer-0 window of the given process; small and other windows are skipped.
  func window(_ pid: Int, _ layer: Int, _ rect: CGRect, _ title: String? = nil) -> [String: Any] {
    var item: [String: Any] = [
      kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer,
      kCGWindowBounds as String: rect.dictionaryRepresentation as NSDictionary,
    ]
    if let title { item[kCGWindowName as String] = title }
    return item
  }
  let windows = [
    window(7, 25, CGRect(x: 0, y: 0, width: 800, height: 30)),
    window(9, 0, CGRect(x: 5, y: 5, width: 500, height: 500)), window(7, 0, CGRect(x: 1, y: 2, width: 40, height: 20)),
    window(7, 0, CGRect(x: 10, y: 20, width: 1200, height: 800), "Orders – Chrome"),
    window(7, 0, CGRect(x: 0, y: 0, width: 900, height: 900)),
  ]
  let target = captureTarget(windows: windows, pid: 7)
  let bounds = target?["windowBounds"] as? [String: CGFloat]
  try check(
    bounds == ["x": 10, "y": 20, "width": 1200, "height": 800]
      && target?["windowTitle"] as? String == "Orders – Chrome",
    "capture target is not the topmost layer-0 browser window")
  try check(captureTarget(windows: windows, pid: 8) == nil, "capture target for an app without windows")
  // Chrome in full screen: window strips cover the display, the target is the content strip (that is what both the window and Chrome report); a normal window does not change.
  let screen = CGRect(x: 0, y: 0, width: 1800, height: 1169)
  let full = [
    window(7, 0, CGRect(x: 0, y: 0, width: 1800, height: 39)),
    window(7, 0, CGRect(x: 0, y: 39, width: 1800, height: 158)),
    window(7, 0, CGRect(x: 99, y: 65, width: 1112, height: 458)),
    window(7, 0, CGRect(x: 0, y: 161, width: 1800, height: 1008)),
  ]
  try check(
    captureTarget(windows: full, pid: 7, screens: [screen])?["windowBounds"] as? [String: CGFloat] == [
      "x": 0, "y": 161, "width": 1800, "height": 1008,
    ], "fullscreen browser targets the content strip Chrome reports as its window")
  // Display with a notch: strips start below the menu bar (y 39), Chrome reports the same content strip.
  try check(
    captureTarget(windows: Array(full.dropFirst()), pid: 7, screens: [screen])?["windowBounds"] as? [String: CGFloat]
      == ["x": 0, "y": 161, "width": 1800, "height": 1008],
    "fullscreen browser below the menu bar targets the content strip")
  // A normal full-width window in front of a maximized window of the same browser stays the target.
  try check(
    captureTarget(
      windows: [
        window(7, 0, CGRect(x: 0, y: 39, width: 1800, height: 600)),
        window(7, 0, CGRect(x: 0, y: 39, width: 1800, height: 1130)),
      ], pid: 7, screens: [screen])?["windowBounds"] as? [String: CGFloat] == [
        "x": 0, "y": 39, "width": 1800, "height": 600,
      ], "front window is not swapped for a maximized window behind it")
  try check(
    captureTarget(windows: windows, pid: 7, screens: [CGRect(x: 0, y: 0, width: 1920, height: 1080)])?["windowBounds"]
      as? [String: CGFloat] == ["x": 10, "y": 20, "width": 1200, "height": 800],
    "windowed browser keeps its window bounds")
  try check(
    ["com.google.Chrome", "com.microsoft.edgemac", "company.thebrowser.Browser", "org.chromium.Chromium"].allSatisfy(
      chromiumBundleIDs.contains) && !chromiumBundleIDs.contains("com.apple.Safari"), "Chromium bundle IDs")

  // Without a running bridge nothing waits and no window is looked up.
  let stopped = BrowserBridge(socketPath: root.appendingPathComponent("none.sock").path)
  let local = Topic(id: "start", name: "S", detail: "", folder: root.path, combined: false, combinedFile: "N.md")
  let started = Date()
  try check(
    PendingCaptureContext.start(policy: ContextPolicy(), bridge: stopped, target: { [:] }) == nil
      && Date().timeIntervalSince(started) < 0.2, "capture context waits without a bridge")
  let empty = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
    PendingCaptureContext(bridge: stopped, target: nil).wait(upTo: 1) { c.resume(returning: $0 == nil) }
  }
  try check(empty, "failed request must deliver no context")

  // Folder policy: roundtrip, old config without a policy, corrupt fields and mapping to CapturePolicy.
  var custom = ContextPolicy()
  custom.includeConsole = false
  custom.includeBodies = true
  custom.includeElementText = false
  custom.redactHeaders = ["X-Tenant"]
  custom.redactQueryParams = ["email", "phone"]
  var stored = local
  stored.contextPolicy = custom
  let decoded = try JSONDecoder().decode(Topic.self, from: JSONEncoder().encode(stored))
  try check(decoded.contextPolicy == custom && decoded == stored, "context policy roundtrip")
  let legacyTopic = try JSONDecoder().decode(
    [Topic].self,
    from: Data(#"[{"id":"a","name":"A","detail":"","folder":"/tmp/a","combined":false,"combinedFile":"N.md"}]"#.utf8))[
      0]
  try check(
    legacyTopic.contextPolicy == nil && legacyTopic.effectiveContextPolicy == ContextPolicy(),
    "old topic without a context policy")
  let damaged = try JSONDecoder().decode(
    Topic.self,
    from: Data(
      #"{"id":"b","name":"B","detail":"","folder":"/tmp/b","combined":false,"combinedFile":"N.md","contextPolicy":{"enabled":"yes","includeConsole":false,"redactHeaders":[" X-A ","x-a","",7],"future":1}}"#
        .utf8))
  try check(
    damaged.contextPolicy?.enabled == true && damaged.contextPolicy?.includeConsole == false
      && damaged.contextPolicy?.includeNetwork == true && damaged.contextPolicy?.redactHeaders == []
      && damaged.contextPolicy?.redactQueryParams == [],
    "damaged context policy fields: \(String(describing:damaged.contextPolicy))")
  let reshaped = try JSONDecoder().decode(
    [Topic].self,
    from: Data(
      #"[{"id":"c","name":"C","detail":"","folder":"/tmp/c","combined":false,"combinedFile":"N.md","contextPolicy":"off"},{"id":"d","name":"D","detail":"","folder":"/tmp/d","combined":false,"combinedFile":"N.md","contextPolicy":[]}]"#
        .utf8))
  try check(
    reshaped.count == 2 && reshaped.allSatisfy { $0.contextPolicy == ContextPolicy() },
    "context policy of another shape breaks the folder list")
  try check(
    ContextPolicy.names([" X-A , x-a;\nX-B,,"]) == ["X-A", "X-B"]
      && ContextPolicy.names([String(repeating: "h", count: 201)]).isEmpty
      && ContextPolicy.names([(0..<300).map { "h\($0)" }.joined(separator: ",")]).count == 200, "policy name lists")
  let wire = custom.protocolJSON
  try check(
    wire["includeConsole"] as? Bool == false && wire["includeNetwork"] as? Bool == true
      && wire["includeBodies"] as? Bool == true && wire["includeElements"] as? Bool == true
      && wire["includeElementText"] as? Bool == false, "policy flags for the protocol")
  try check(
    wire["redactCookies"] as? Bool == true && wire["redactAuthHeaders"] as? Bool == true
      && wire["redactHeaders"] as? [String] == ["X-Tenant"]
      && wire["redactQueryParams"] as? [String] == ["email", "phone"] && wire["enabled"] == nil,
    "policy redaction for the protocol")
  var dependent = ContextPolicy()
  dependent.includeNetwork = false
  dependent.includeBodies = true
  dependent.includeElements = false
  try check(
    dependent.protocolJSON["includeBodies"] as? Bool == false
      && dependent.protocolJSON["includeElementText"] as? Bool == false
      && JSONSerialization.isValidJSONObject(ContextPolicy().protocolJSON), "dependent policy flags")
  var disabled = local
  disabled.contextPolicy = ContextPolicy()
  disabled.contextPolicy?.enabled = false
  // Cloud folder: off without a local setting, turning it on applies only to this Mac, the draft's snapshot takes precedence.
  let suite = "ScreenshotNoteTests.\(UUID().uuidString)"
  let previousDefaults = CloudContextPolicies.defaults
  CloudContextPolicies.defaults = UserDefaults(suiteName: suite)!
  defer {
    CloudContextPolicies.defaults.removePersistentDomain(forName: suite)
    CloudContextPolicies.defaults = previousDefaults
  }
  var cloudFolder = local
  cloudFolder.cloudFolderID = UUID()
  cloudFolder.contextPolicy = nil
  try check(
    disabled.effectiveContextPolicy == nil && cloudFolder.effectiveContextPolicy == nil
      && stored.ownContextPolicy == custom, "disabled and unset cloud folders send no policy")
  try check(!CloudContextPolicies.announcesPages(), "no notice about video pages without a cloud folder with context")
  CloudContextPolicies.set(custom, for: cloudFolder.cloudFolderID!)
  try check(!CloudContextPolicies.announcesPages(), "context turned on later shows no notice about video pages")
  CloudContextPolicies.defaults.removeObject(forKey: "CloudContextPagesAnnounced")
  try check(
    CloudContextPolicies.announcesPages() && !CloudContextPolicies.announcesPages(),
    "the notice about video pages is shown once after an update")
  var otherCloud = cloudFolder
  otherCloud.cloudFolderID = UUID()
  try check(
    cloudFolder.ownContextPolicy == custom && otherCloud.effectiveContextPolicy == nil,
    "cloud folder policy is stored per folder on this Mac")
  var snapshot = cloudFolder
  snapshot.contextPolicy = disabled.contextPolicy
  try check(snapshot.effectiveContextPolicy == nil, "draft snapshot policy wins over the stored cloud policy")

  try await globalContextTests()
  try check(
    contextPolicySummary(ContextPolicy())
      == "Konzole, network, prvky s texty, aplikace a systém, text z obrázku, kroky v nahrávce · cookies a tokeny vždy skryté",
    "policy summary: \(contextPolicySummary(ContextPolicy()))")

  // A response from another window is not accepted; page zoom changes the geometry scale.
  func geometry(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> Data {
    try! JSONSerialization.data(withJSONObject: [
      "page": ["geometry": ["screenX": x, "screenY": y, "outerWidth": w, "outerHeight": h]]
    ])
  }
  let frame: [String: CGFloat] = ["x": 10, "y": 20, "width": 1200, "height": 800]
  try check(
    bundleMatches(geometry(12, 25, 1200, 800), bounds: frame) && bundleMatches(geometry(8, 16, 960, 640), bounds: frame)
      && bundleMatches(Data("{}".utf8), bounds: nil), "matching window rejected")
  try check(
    !bundleMatches(geometry(400, 20, 1200, 800), bounds: frame)
      && !bundleMatches(geometry(10, 20, 1200, 500), bounds: frame) && !bundleMatches(Data("{}".utf8), bounds: frame),
    "other window accepted")
  // The bundle is split into context without HAR and the HAR; an unknown format is rejected.
  let bundle: [String: Any] = [
    "format": "screenshot-note-context", "version": 1, "capturedAt": "2026-11-21T10:00:00Z",
    "extensionVersion": "0.1.0",
    "page": ["url": "https://app.example.com/orders?id=1", "title": "Orders"], "policy": ["includeBodies": false],
    "summary": [
      "consoleErrors": 1, "consoleWarnings": 0, "uncaughtErrors": 1,
      "failedRequests": [
        ["method": "POST", "url": "https://app.example.com/api/orders?token=x", "status": 500],
        ["method": "GET", "url": "https://cdn.example.com/a.js", "error": "net::ERR_FAILED"],
      ], "requestCount": 4,
    ],
    "console": [
      ["kind": "console", "level": "log", "args": ["ok"], "time": 1, "url": "u"],
      ["kind": "error", "time": 2, "message": "TypeError: `x` is\nundefined", "unhandledRejection": false, "url": "u"],
    ],
    "har": ["log": ["version": "1.2", "entries": []]], "elements": [],
    "trimmed": ["bodies": true, "network": 2, "console": 0, "elements": 0],
  ]
  let files = CaptureContextFiles(bundle: try JSONSerialization.data(withJSONObject: bundle))
  let context = files.flatMap { (try? JSONSerialization.jsonObject(with: $0.context)) as? [String: Any] }
  try check(
    context != nil && context?["har"] == nil && (context?["summary"] as? [String: Any]) != nil
      && files?.har.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }?["log"] != nil,
    "bundle split into context and HAR")
  try check(
    CaptureContextFiles(bundle: Data(#"{"format":"other","version":1}"#.utf8)) == nil
      && CaptureContextFiles(bundle: Data("[]".utf8)) == nil
      && CaptureContextFiles(bundle: Data(#"{"format":"screenshot-note-context","version":2}"#.utf8)) == nil,
    "foreign bundle accepted")
  try check(
    inlineCode("a`b\nc") == "`a'b c`" && inlineCode("") == "`?`"
      && inlineCode(String(repeating: "x", count: 300)).count == 203, "inline code sanitizing")

  // Export: assets/<name>.png, .context.json and .har; callout below the caption and {context}.
  let capture = root.appendingPathComponent("capture")
  try fm.createDirectory(at: capture, withIntermediateDirectories: true)
  func shot(_ name: String, _ byte: UInt8, context: Bool) throws {
    let url = capture.appendingPathComponent(name)
    try Data([byte]).write(to: url)
    if context { try files!.write(besides: url) }
  }
  try shot("a.png", 1, context: true)
  try shot("b.png", 2, context: false)
  let sides = contextSidecars(capture.appendingPathComponent("a.png"))
  try check(
    sides.allSatisfy { fm.fileExists(atPath: $0.path) }
      && (try fm.attributesOfItem(atPath: sides[0].path)[.posixPermissions] as? Int) == 0o600, "draft context sidecars")
  let template = "# {title}\n\n{screenshots}\n\n## Kontext\n\n{context}\n\n{text}\n"
  let folder = root.appendingPathComponent("local")
  var topic = Topic(id: "ctx", name: "Ctx", detail: "", folder: folder.path, combined: false, combinedFile: "N.md")
  topic.markdownTemplate = template
  // With the bodies on, so that the callout says they are missing.
  topic.contextPolicy = everyPart
  let draft = Draft(
    images: ["a.png", "b.png"], comment: "Popis", title: "Bug", topic: topic,
    imageNotes: ["a.png": "Chyba při uložení"], contexts: ["a.png": "a.png.context.json"])
  try finishSession(draft, root: capture, folders: [topic])
  let stem = readableSessionName("Bug", created: Date())
  let assets = folder.appendingPathComponent("assets")
  let markdown = folder.appendingPathComponent(stem + ".md")
  let text = try String(contentsOf: markdown, encoding: .utf8)
  let exported = assetContextFiles(assets, stem + "-1.png")
  try check(
    exported.allSatisfy { fm.fileExists(atPath: $0.path) }
      && !assetContextFiles(assets, stem + "-2.png").contains { fm.fileExists(atPath: $0.path) },
    "context files next to the exported PNG")
  try check(
    ((try? JSONSerialization.jsonObject(with: Data(contentsOf: exported[0]))) as? [String: Any])?["har"] == nil,
    "exported context.json contains HAR")
  try check(
    text.contains(
      "Chyba při uložení\n\n> [!bug]- Kontext: `https://app.example.com/orders?id=1` (2 chyby, 2 selhané requesty)\n> - `POST /api/orders` → 500\n> - `GET /a.js` → `net::ERR_FAILED`\n> - `TypeError: 'x' is undefined`\n> - Zmenšeno kvůli velikosti: bez těl, 2 requesty\n> - [HAR](<assets/\(stem)-1.har>) · [konzole](<assets/\(stem)-1.context.json>)\n\n![Screenshot 2]"
    ), "callout under the image note:\n\(text)")
  try check(
    text.contains(
      "## Kontext\n\n- Screenshot 1: `https://app.example.com/orders?id=1` (2 chyby, 2 selhané requesty) · [HAR](<assets/\(stem)-1.har>)"
    ) && !text.contains("Screenshot 2: "), "{context} session summary")
  try check(
    !draft.images.contains { fm.fileExists(atPath: capture.appendingPathComponent($0).path) }
      && !sides.contains { fm.fileExists(atPath: $0.path) }, "draft files left after export")
  let record = SessionIndex.shared.records(file: markdown).first
  try check(
    record?.files["assets/\(stem)-1.context.json"] == fileHash(exported[0])
      && record?.files["assets/\(stem)-1.har"] == fileHash(exported[1])
      && record?.notes[stem + "-1.png"] == "Chyba při uložení", "index hashes of context files")

  // {context} after the text does not swallow images or the comment; an empty summary passes too.
  let tail = "{screenshots}\n\n# Popis\n\n{text}\n\n{context}\n"
  for names in [[stem + "-1.png", stem + "-2.png"], [stem + "-2.png"]] {
    let parts = screenshotsWithContext(names, names.map { _ in "Pozn" }, assets: assets)
    let parsed = parsedSession(
      tail,
      renderSessionTemplate(
        tail, title: "T", screenshots: parts.screenshots, text: "Komentář\n\nDruhý odstavec", context: parts.context))
    try check(
      parsed?.2 == names && parsed?.1 == "Komentář\n\nDruhý odstavec" && names.allSatisfy { parsed?.3[$0] == "Pozn" },
      "{context} template parsing: \(String(describing:parsed))")
  }
  // Collision: a leftover context file blocks the name just like a PNG.
  let other = root.appendingPathComponent("other")
  let otherAssets = other.appendingPathComponent("assets")
  try fm.createDirectory(at: otherAssets, withIntermediateDirectories: true)
  try Data("stale".utf8).write(to: otherAssets.appendingPathComponent(stem + "-1.har"))
  var second = topic
  second.id = "other"
  second.folder = other.path
  try shot("c.png", 3, context: true)
  try finishSession(
    Draft(images: ["c.png"], comment: "", title: "Bug", topic: second, contexts: ["c.png": "c.png.context.json"]),
    root: capture, folders: [second])
  try check(
    fm.fileExists(atPath: otherAssets.appendingPathComponent(stem + "-1 2.png").path)
      && assetContextFiles(otherAssets, stem + "-1 2.png").allSatisfy { fm.fileExists(atPath: $0.path) }
      && !fm.fileExists(atPath: otherAssets.appendingPathComponent(stem + "-1.png").path),
    "collision with a leftover context file")
  try check(
    String(data: try Data(contentsOf: otherAssets.appendingPathComponent(stem + "-1.har")), encoding: .utf8) == "stale",
    "leftover file overwritten")

  // Reopening: caption without the callout, context back in the draft, a new export keeps it without copies.
  var found = try previousSessions(for: topic)
  try check(
    found.count == 1 && found[0].imageNotes[stem + "-1.png"] == "Chyba při uložení",
    "reopened note contains the callout")
  let reopen = root.appendingPathComponent("reopen")
  try fm.createDirectory(at: reopen, withIntermediateDirectories: true)
  var reopened = try workingDraft(from: found[0], topic: topic, root: reopen)
  let first = reopened.images[0]
  try check(
    reopened.contexts == [first: first + ".context.json"]
      && contextSidecars(reopen.appendingPathComponent(first)).allSatisfy { fm.fileExists(atPath: $0.path) },
    "reopened draft lost the context")
  try Data([4]).write(to: reopen.appendingPathComponent("d.png"))
  reopened.images.append("d.png")
  reopened.comment = "Doplněno"
  let before = try fm.contentsOfDirectory(atPath: assets.path).count
  try finishSession(reopened, root: reopen, folders: [topic])
  let updated = try String(contentsOf: markdown, encoding: .utf8)
  try check(
    updated.contains("> - [HAR](<assets/\(stem)-1.har>)") && updated.components(separatedBy: "[!bug]-").count == 2
      && updated.contains("Doplněno"), "reopen and save keeps the callout:\n\(updated)")
  try check(try fm.contentsOfDirectory(atPath: assets.path).count == before + 1, "reopen duplicated context files")
  found = try previousSessions(for: topic)
  try check(
    found.count == 1 && found[0].images.count == 3 && found[0].imageNotes[stem + "-1.png"] == "Chyba při uložení",
    "second reopen")
  // A caption with its own callout without a context link stays.
  try check(
    stripContextCallout("Text\n\n> [!bug]- Moje\n> - bod") == "Text\n\n> [!bug]- Moje\n> - bod"
      && stripContextCallout("> [!bug]- K\n> - [konzole](<assets/x.context.json>)") == "", "callout stripping")

  // Re-rendering the folder with a new template keeps the callout and the summary.
  var retemplated = topic
  retemplated.markdownTemplate = "# {title}\n\n{context}\n\n{screenshots}\n\n{text}\n"
  _ = rerenderFolder(retemplated, previous: topic)
  let rerendered = try String(contentsOf: markdown, encoding: .utf8)
  try check(
    rerendered.hasPrefix("# Bug\n\n- Screenshot 1: ") && rerendered.contains("> [!bug]- Kontext: "),
    "rerender drops context:\n\(rerendered)")

  // Removing context without redrawing thumbnails (NSButton hangs in the test host without a run loop). For a reopened image it also deletes the files in assets/ after saving.
  found = try previousSessions(for: topic)
  let again = root.appendingPathComponent("again")
  try fm.createDirectory(at: again, withIntermediateDirectories: true)
  let reopenedAgain = try workingDraft(from: found[0], topic: topic, root: again)
  let firstAgain = reopenedAgain.images[0]
  let editor = Composer(draft: reopenedAgain, root: again)
  editor.dropImageContext(firstAgain)
  try check(
    editor.draft.contexts?[firstAgain] == nil && editor.draft.images.contains(firstAgain)
      && !contextSidecars(again.appendingPathComponent(firstAgain)).contains { fm.fileExists(atPath: $0.path) },
    "remove context from a reopened image")
  try check(exported.allSatisfy { fm.fileExists(atPath: $0.path) }, "asset context removed before saving")
  try finishSession(editor.draft, root: again, folders: [topic])
  let without = try String(contentsOf: markdown, encoding: .utf8)
  let cleared = SessionIndex.shared.records(file: markdown).first
  try check(
    !exported.contains { fm.fileExists(atPath: $0.path) } && !without.contains("[!bug]-")
      && !without.contains("Screenshot 1: ")
      && fm.fileExists(atPath: assets.appendingPathComponent(stem + "-1.png").path),
    "removed context stays in assets:\n\(without)")
  try check(
    cleared?.files["assets/\(stem)-1.context.json"] == nil && cleared?.files["assets/\(stem)-1.har"] == nil
      && cleared?.files["assets/\(stem)-1.png"] != nil, "index keeps hashes of removed context")
  found = try previousSessions(for: topic)
  let third = root.appendingPathComponent("third")
  try fm.createDirectory(at: third, withIntermediateDirectories: true)
  try check(
    try workingDraft(from: found[0], topic: topic, root: third).contexts == nil, "reopen brings removed context back")
  // Without an explicit removal the context in assets/ stays; removal also applies to an annotated image and counts as unsaved work.
  var annotated = topic
  annotated.id = "annotated"
  annotated.folder = root.appendingPathComponent("annotated").path
  try shot("k.png", 9, context: true)
  try finishSession(
    Draft(images: ["k.png"], comment: "", title: "Anot", topic: annotated, contexts: ["k.png": "k.png.context.json"]),
    root: capture, folders: [annotated])
  let annotatedAssets = URL(fileURLWithPath: annotated.folder).appendingPathComponent("assets")
  let annotatedName = readableSessionName("Anot", created: Date()) + "-1.png"
  let kept = root.appendingPathComponent("kept")
  try fm.createDirectory(at: kept, withIntermediateDirectories: true)
  var reuse = try workingDraft(from: previousSessions(for: annotated)[0], topic: annotated, root: kept)
  reuse.contexts = nil
  for url in contextSidecars(kept.appendingPathComponent(reuse.images[0])) { try? fm.removeItem(at: url) }
  try finishSession(reuse, root: kept, folders: [annotated])
  try check(
    assetContextFiles(annotatedAssets, annotatedName).allSatisfy { fm.fileExists(atPath: $0.path) },
    "context deleted without an explicit removal")
  let painted = root.appendingPathComponent("painted")
  try fm.createDirectory(at: painted, withIntermediateDirectories: true)
  let reopenedPainted = try workingDraft(from: previousSessions(for: annotated)[0], topic: annotated, root: painted)
  let paintEditor = Composer(draft: reopenedPainted, root: painted)
  let unchanged = draftSignature(reopenedPainted, root: painted)
  paintEditor.dropImageContext(reopenedPainted.images[0])
  try check(
    draftSignature(paintEditor.draft, root: painted) != unchanged
      && paintEditor.draft.removedContexts == [annotatedName], "context removal is not unsaved work")
  try Data([10]).write(to: painted.appendingPathComponent(reopenedPainted.images[0]))
  try finishSession(paintEditor.draft, root: painted, folders: [annotated])
  try check(
    !assetContextFiles(annotatedAssets, annotatedName).contains { fm.fileExists(atPath: $0.path) },
    "annotated image keeps removed context")

  // A folder with context turned off, or a folder that no longer exists, does not export context.
  for (index, folders) in [[Topic](), [disabled]].enumerated() {
    let gone = root.appendingPathComponent("gone-\(index)")
    try shot("m\(index).png", UInt8(20 + index), context: true)
    var target = local
    target.folder = gone.path
    try finishSession(
      Draft(
        images: ["m\(index).png"], comment: "", title: "Pryč", topic: target,
        contexts: ["m\(index).png": "m\(index).png.context.json"]), root: capture,
      folders: folders.map {
        var value = $0
        value.folder = gone.path
        return value
      })
    let names = try fm.contentsOfDirectory(atPath: gone.appendingPathComponent("assets").path)
    try check(names.count == 1 && names[0].hasSuffix(".png"), "context exported for a folder without context: \(names)")
  }
  // Cloud folder: the context is dropped, nothing is uploaded or exported.
  let cloud = root.appendingPathComponent("cloud")
  try shot("e.png", 5, context: true)
  var cloudTopic = topic
  cloudTopic.id = "cloud"
  cloudTopic.folder = cloud.path
  cloudTopic.cloudFolderID = UUID()
  cloudTopic.contextPolicy = nil
  try finish(
    Draft(images: ["e.png"], comment: "", title: "Cloud", topic: cloudTopic, contexts: ["e.png": "e.png.context.json"]),
    root: capture, dest: cloud)
  let cloudAssets = try fm.contentsOfDirectory(atPath: cloud.appendingPathComponent("assets").path)
  try check(
    cloudAssets.count == 1 && cloudAssets[0].hasSuffix(".png")
      && !contextSidecars(capture.appendingPathComponent("e.png")).contains { fm.fileExists(atPath: $0.path) },
    "cloud folder kept context")

  // Deleting an image in the composer also deletes its context.
  let work = root.appendingPathComponent("work")
  try fm.createDirectory(at: work, withIntermediateDirectories: true)
  try Data([6]).write(to: work.appendingPathComponent("f.png"))
  try files!.write(besides: work.appendingPathComponent("f.png"))
  let composer = Composer(
    draft: Draft(images: ["f.png"], comment: "", contexts: ["f.png": "f.png.context.json"]), root: work)
  let button = NSButton()
  button.tag = 0
  composer.removeImage(button)
  try check(
    composer.draft.images.isEmpty && composer.draft.contexts?.isEmpty != false
      && !contextSidecars(work.appendingPathComponent("f.png")).contains { fm.fileExists(atPath: $0.path) },
    "removing an image keeps its context")

  // Removing context from a new image: the image stays, the sidecars are gone.
  try Data([8]).write(to: work.appendingPathComponent("h.png"))
  try files!.write(besides: work.appendingPathComponent("h.png"))
  let fresh = Composer(
    draft: Draft(images: ["h.png"], comment: "", contexts: ["h.png": "h.png.context.json"]), root: work)
  fresh.dropImageContext("h.png")
  try check(
    fresh.draft.images == ["h.png"] && fresh.draft.contexts == nil
      && fm.fileExists(atPath: work.appendingPathComponent("h.png").path)
      && !contextSidecars(work.appendingPathComponent("h.png")).contains { fm.fileExists(atPath: $0.path) },
    "remove context from a new image")

  // Draft from an older version without the contexts field; an invalid mapping is dropped.
  let old = root.appendingPathComponent("old")
  try fm.createDirectory(at: old, withIntermediateDirectories: true)
  try Data([7]).write(to: old.appendingPathComponent("g.png"))
  try Data(#"{"images":["g.png"],"comment":"Starý","imageNotes":{"g.png":"pozn"}}"#.utf8).write(
    to: old.appendingPathComponent("draft.json"))
  let legacy = try readDraft(old)
  try check(
    legacy.images == ["g.png"] && legacy.contexts == nil && legacy.imageNotes?["g.png"] == "pozn",
    "old draft without contexts")
  try Data(
    #"{"images":["g.png"],"comment":"","contexts":{"g.png":"g.png.context.json","x.png":"x.png.context.json"}}"#.utf8
  ).write(to: old.appendingPathComponent("draft.json"))
  try check(try readDraft(old).contexts?.isEmpty == true, "draft keeps context mapping without files")
  try files!.write(besides: old.appendingPathComponent("g.png"))
  try check(try readDraft(old).contexts == ["g.png": "g.png.context.json"], "draft drops valid context mapping")
}

/// Every part on and no names, the global setting of the tests.
var everyPart: ContextPolicy {
  var policy = ContextPolicy()
  policy.includeBodies = true
  return policy
}
/// Stores the global setting without its propagation to folders.
func setGlobalContext(_ policy: ContextPolicy) {
  GlobalContext.defaults.set(try! JSONEncoder().encode(policy), forKey: GlobalContext.key)
}
/// The global setting: what is collected, what it changes in folders, and the first one made from the folders.
@MainActor private func globalContextTests() async throws {
  var problems = Problems()
  let previous = (GlobalContext.defaults, CloudContextPolicies.defaults)
  let suites = [UUID().uuidString, UUID().uuidString].map { "ScreenshotNoteTests." + $0 }
  (GlobalContext.defaults, CloudContextPolicies.defaults) = (
    UserDefaults(suiteName: suites[0])!, UserDefaults(suiteName: suites[1])!
  )
  defer {
    for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
    (GlobalContext.defaults, CloudContextPolicies.defaults) = previous
  }
  func policy(_ change: (inout ContextPolicy) -> Void) -> ContextPolicy {
    var policy = everyPart
    change(&policy)
    return policy
  }
  func nothing(_ change: (inout ContextPolicy) -> Void = { _ in }) -> ContextPolicy {
    policy {
      for part in ContextPolicy.parts { $0[keyPath: part] = false }
      change(&$0)
    }
  }
  func folder(_ name: String, _ policy: ContextPolicy?, cloud: Bool = false, team: Bool = false) -> Topic {
    var topic = Topic(
      id: name, name: name, detail: "", folder: "/tmp/" + name, combined: false, combinedFile: "N.md",
      cloudFolderID: cloud ? UUID() : nil)
    if team { topic.cloudTeam = true }
    if cloud {
      if let policy { CloudContextPolicies.set(policy, for: topic.cloudFolderID!) }
    } else {
      topic.contextPolicy = policy
    }
    return topic
  }

  // Off globally wins over a folder that has it on; the names to hide are the global ones.
  let whole = folder("whole", policy { $0.redactHeaders = ["X-Folder"] })
  for part in ContextPolicy.parts {
    setGlobalContext(
      policy {
        $0[keyPath: part] = false; $0.redactHeaders = ["X-Global"]
      })
    let effective = whole.effectiveContextPolicy
    problems.expect(
      effective?[keyPath: part] == false && effective?.redactHeaders == ["X-Global"], "a part off globally: \(part)")
  }
  setGlobalContext(nothing())
  problems.expect(
    GlobalContext.collected == nil && whole.effectiveContextPolicy == nil, "collected although every part is off")
  // Moving a folder to the cloud: nothing to agree to, so nothing is agreed.
  var questions = 0
  func moved(_ topic: Topic) async -> ContextPolicy {
    await FolderDialogs.movedContextPolicy(topic) {
      questions += 1
      return true
    }
  }
  let silent = await moved(whole)
  problems.expect(questions == 0 && !silent.enabled, "asked about context that is not collected")
  setGlobalContext(nothing { $0.includeConsole = true })
  let agreed = await moved(whole)
  problems.expect(questions == 1 && agreed.enabled, "context goes to the cloud without a question")
  problems.expect(
    folder("off", policy { $0.enabled = false }).effectiveContextPolicy == nil
      && GlobalContext.collected?.includeConsole == true, "the global setting without a folder that takes it")
  var limit = nothing { $0.redactQueryParams = (0..<200).map { "p\($0)" } }
  problems.expect(limit.fitsExtension, "200 names")
  limit.redactQueryParams.append("p200")
  problems.expect(!limit.fitsExtension, "201 names")

  // Switching on and off.
  setGlobalContext(nothing { ($0.includeConsole, $0.includeSteps) = (true, true) })
  let local = folder("local", nothing { $0.includeSteps = true }), plain = folder("plain", nil)
  let off = folder("off", nothing { $0.enabled = false })
  let cloud = folder("cloud", policy { $0.includeSteps = false }, cloud: true)
  let cloudOff = folder("cloud-off", nothing { $0.enabled = false }, cloud: true)
  let team = folder("team", nothing { $0.includeConsole = true }, cloud: true, team: true)
  let unset = folder("unset", nil, cloud: true)
  let locals = [local, plain, off], clouds = [cloud, cloudOff, team, unset]
  func stored(_ topic: Topic) -> ContextPolicy { CloudContextPolicies.policy(topic.cloudFolderID!) }
  let before = clouds.map(\.effectiveContextPolicy)
  var saved: [Topic] = []
  func save(_ setting: ContextPolicy, everywhere: Bool = false) throws {
    saved = locals
    try GlobalContext.save(
      setting, everywhere: everywhere, local: locals, cloud: clouds, storeLocal: { saved = $0 })
  }
  try save(nothing { ($0.includeConsole, $0.includeApp, $0.redactHeaders) = (true, true, ["X-New"]) })
  problems.expect(
    saved[0].contextPolicy == nothing { $0.includeApp = true } && saved[2] == off,
    "local folders: \(saved.map(\.contextPolicy))")
  problems.expect(
    saved[1].contextPolicy?.includeApp == true && saved[1].contextPolicy?.includeSteps == false,
    "a local folder with the default setting")
  problems.expect(
    zip(before, clouds.map(\.effectiveContextPolicy)).allSatisfy { old, new in
      ContextPolicy.parts.allSatisfy { old?[keyPath: $0] == new?[keyPath: $0] }
    } && !stored(cloud).includeApp && !CloudContextPolicies.has(unset.cloudFolderID!), "a cloud folder uploads more")
  problems.expect(
    GlobalContext.policy == nothing { ($0.includeConsole, $0.includeApp, $0.redactHeaders) = (true, true, ["X-New"]) },
    "the saved setting")

  // For all folders: what the confirmation lists is what changes; asking alone changes nothing.
  let setting = nothing { ($0.includeConsole, $0.includeImageText) = (true, true) }
  let asked = CloudContextPolicies.all
  let uploads = GlobalContext.newUploads(setting, cloud: clouds + [team])
  problems.expect(uploads.map(\.folder.id) == ["cloud", "team"], "listed: \(uploads.map(\.folder.id))")
  problems.expect(
    CloudContextPolicies.all == asked && GlobalContext.policy.includeApp, "the confirmation changed something")
  let what = ": " + contextPolicySummary(setting)
  problems.expect(
    everywhereInfo(uploads).hasSuffix("• cloud" + what + "\n• " + team.displayName + what)
      && !everywhereInfo([]).contains("•"), "confirmation: \(everywhereInfo(uploads))")
  let gone = folder("gone", nothing { $0.includeConsole = true }, cloud: true)
  try save(setting, everywhere: true)
  problems.expect(
    saved[0].contextPolicy == setting && saved[1].contextPolicy == setting && saved[2] == off,
    "all local folders: \(saved.map(\.contextPolicy))")
  problems.expect(
    stored(cloud) == setting && stored(team) == setting && !stored(cloudOff).enabled
      && stored(cloudOff) == nothing { $0.enabled = false } && !CloudContextPolicies.has(unset.cloudFolderID!)
      && !stored(gone).includeImageText,
    "all cloud folders")
  problems.expect(GlobalContext.newUploads(setting, cloud: clouds).isEmpty, "listed again")

  // The first global setting: nothing goes out of any folder that did not before, and no name is lost.
  CloudContextPolicies.defaults.removeObject(forKey: CloudContextPolicies.key)
  GlobalContext.defaults.removeObject(forKey: GlobalContext.key)
  let old = [
    folder("a", nothing { ($0.includeConsole, $0.includeBodies, $0.redactHeaders) = (true, true, ["X-A", "X-B"]) }),
    folder(
      "b", nothing { ($0.includeElements, $0.redactQueryParams) = (true, (0..<150).map { "b\($0)" }) }),
    folder("c", policy { ($0.enabled, $0.redactHeaders, $0.redactQueryParams) = (false, ["x-a", "X-C"], ["c"]) }),
  ]
  let oldCloud = folder(
    "d", nothing { ($0.includeSteps, $0.redactQueryParams) = (true, (0..<150).map { "d\($0)" }) }, cloud: true)
  let oldStored = CloudContextPolicies.all
  let first = GlobalContext.merged(local: old, stored: old)
  setGlobalContext(first)
  problems.expect(
    first.normalized == first
      && ContextPolicy.parts.filter { first[keyPath: $0] }
        == [\.includeConsole, \.includeElements, \.includeSteps],
    "first parts: \(first)")
  problems.expect(
    first.redactHeaders == ["X-A", "X-B", "X-C"] && first.redactQueryParams.count == 301
      && GlobalContext.policy == first && !GlobalContext.policy.fitsExtension,
    "first names: \(first.redactHeaders), \(first.redactQueryParams.count)")
  for topic in old + [oldCloud] {
    let (own, now) = (topic.ownContextPolicy?.normalized, topic.effectiveContextPolicy?.normalized)
    problems.expect(
      (own == nil) == (now == nil) && ContextPolicy.parts.allSatisfy { own?[keyPath: $0] == now?[keyPath: $0] },
      "\(topic.id) after the update: \(String(describing: now))")
  }
  problems.expect(CloudContextPolicies.all == oldStored, "the update changed a cloud folder")
  let none = GlobalContext.merged(local: [old[2]], stored: [old[2]], cloud: [])
  problems.expect(!none.hasParts && none.redactQueryParams == ["c"], "no folder with the context on")
  problems.report(
    "PASS: the global context setting limits every folder, reaches cloud folders only when confirmed, and starts from the folders without widening one or losing a name"
  )
}

/// Runs with the window tests: controls need the main thread.
func contextDialogTests() {
  var problems = Problems()
  var setting = ContextPolicy()
  setting.includeNetwork = false
  setting.redactQueryParams = (0...200).map { "p\($0)" }
  setting.redactHeaders = ["X-A"]
  let form = GlobalContextForm(setting)
  problems.expect(form.policy == setting, "the dialog changes the setting: \(form.policy)")
  form.parts.boxes.first { $0.part == \.includeElements }!.button.state = .off
  problems.expect(!form.policy.includeElementText && !form.policy.includeElements, "element texts without elements")
  // A folder offers only what is on globally and leaves the rest of its setting alone.
  let rows = ContextPartsView(everyPart, offered: setting)
  problems.expect(
    rows.boxes.map(\.part) == ContextPolicy.parts.filter { ![\.includeNetwork, \.includeBodies].contains($0) },
    "offered parts")
  rows.boxes[0].button.state = .off
  var chosen = everyPart
  rows.apply(to: &chosen)
  var expected = everyPart
  expected.includeConsole = false
  problems.expect(chosen == expected, "folder setting: \(chosen)")
  problems.report(
    "PASS: the global context dialog keeps every name to hide; a folder offers only the parts that are on globally")
}
