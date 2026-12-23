import AppKit

@testable import ScreenshotNoteKit

/// F6: context attachments in the cloud queue, download, removal and limits.
@MainActor func cloudAttachmentTests() throws {
  func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw BrowserBridgeError(message: message) }
  }
  let suite = "ScreenshotNoteTests.\(UUID().uuidString)"
  let previousDefaults = CloudContextPolicies.defaults
  CloudContextPolicies.defaults = UserDefaults(suiteName: suite)!
  defer {
    CloudContextPolicies.defaults.removePersistentDomain(forName: suite)
    CloudContextPolicies.defaults = previousDefaults
  }
  let root = fm.temporaryDirectory.appendingPathComponent("sn-cloud-attach-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  try cloudFixturePNG(0.2).write(to: root.appendingPathComponent("a.png"))
  try cloudFixturePNG(0.6).write(to: root.appendingPathComponent("b.png"))
  let bundle = Data(#"{"format":"screenshot-note-context","version":1,"page":{"url":"https://app.test/x"}}"#.utf8)
  let har = Data(#"{"log":{"entries":[]}}"#.utf8)
  let sides = contextSidecars(root.appendingPathComponent("b.png"))
  try bundle.write(to: sides[0])
  try har.write(to: sides[1])
  let vault = CloudMemoryVault()
  vault.value = cloudFixtureConnection()
  let fixture = vault.value!
  let folder = UUID()
  let topic = Topic(
    id: "cloud", name: "Cloud", detail: "", folder: "", combined: false, combinedFile: "N.md", cloudFolderID: folder,
    cloudOwnerID: fixture.ownerID, cloudOrigin: fixture.endpoint)
  let queue = root.appendingPathComponent("queue")
  let lib = CloudLibrary(queue: queue, vault: vault, endpoint: CloudEndpoint("https://fixture.invalid")!)
  func job(_ id: UUID) throws -> (URL, [String: Any]) {
    let dir = queue.appendingPathComponent(id.uuidString.lowercased())
    return (
      dir,
      try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("job.json"))) as? [String: Any]
        ?? [:]
    )
  }

  // Default state of a cloud folder: no attachments, Element captions without page data.
  let off = try lib.enqueue(
    Draft(images: ["a.png", "b.png"], comment: "", title: "Off", topic: topic), root: root, folders: [topic])
  let (offDir, offJob) = try job(off)
  try check(
    offJob["attachments"] == nil && !fm.fileExists(atPath: offDir.appendingPathComponent("2.context.json").path),
    "disabled cloud folder queues no attachments")

  // Context turned on: attachments only for a screenshot with context; hashes and sizes match the job's files.
  CloudContextPolicies.set(ContextPolicy(), for: folder)
  let on = try lib.enqueue(
    Draft(images: ["a.png", "b.png"], comment: "", title: "On", topic: topic), root: root, folders: [topic])
  let (onDir, onJob) = try job(on)
  let items = try JSONDecoder().decode(
    [CloudAttachment].self, from: JSONSerialization.data(withJSONObject: onJob["attachments"] ?? []))
  try check(
    items.map(\.index) == [2, 2] && Set(items.map(\.kind)) == ["context", "har"],
    "attachments belong to the screenshot with context")
  for item in items {
    let data = try Data(contentsOf: onDir.appendingPathComponent(item.filename))
    try check(
      data.count == item.bytes && sessionFingerprint(data) == item.sha256
        && data == (item.kind == "har" ? har : bundle), "attachment hash in the job matches the staged file")
  }
  // An old job without the attachments field still loads.
  try check(lib.pendingCount == 2, "job without attachments still decodes")

  // Adding to a session: the original screenshots do not send attachments again, removed context goes to the removal queue.
  let shaA = sessionFingerprint(try Data(contentsOf: root.appendingPathComponent("a.png")))
  try bundle.write(to: contextSidecars(root.appendingPathComponent("a.png"))[0])
  var extended = Draft(images: ["a.png", "b.png"], comment: "", title: "Ext", topic: topic)
  extended.previous = PreviousSessionTarget(
    path: "/x.md", start: 0, length: 1, original: "", fingerprint: "", imported: ["a.png": "Old-1.png"])
  extended.removedContexts = ["Old-1.png"]
  try check(CloudLibrary.removedAttachmentIndices(extended) == [1], "removed context maps to the cloud image index")
  let ext = try lib.enqueue(extended, root: root, sessionID: UUID(), folders: [topic], base: [shaA])
  let extItems = try JSONDecoder().decode(
    [CloudAttachment].self, from: JSONSerialization.data(withJSONObject: try job(ext).1["attachments"] ?? []))
  try check(extItems.allSatisfy { $0.index == 2 }, "extension uploads attachments only for new screenshots")
  // The removal queue file is per session and account: <session>-<account>.json.
  let removals = queue.appendingPathComponent(".attachment-removals")
  let removal = removals.appendingPathComponent(
    (try fm.contentsOfDirectory(atPath: removals.path)).first { $0.hasPrefix(ext.uuidString.lowercased() + "-") }
      ?? "missing")
  let removed = try JSONSerialization.jsonObject(with: Data(contentsOf: removal)) as? [String: Any]
  try check(removed?["indices"] as? [Int] == [1], "attachment removal is queued for the session")
  try check(lib.pendingCount == 4, "queued removal keeps the sync loop running")
  try fm.removeItem(at: contextSidecars(root.appendingPathComponent("a.png"))[0])

  // 16 MiB limit: a larger attachment is skipped, the session is saved without it.
  try Data(count: CloudAttachment.limit + 1).write(to: sides[1])
  let big = try lib.enqueue(
    Draft(images: ["b.png"], comment: "", title: "Big", topic: topic), root: root, folders: [topic])
  let bigItems = try JSONDecoder().decode(
    [CloudAttachment].self, from: JSONSerialization.data(withJSONObject: try job(big).1["attachments"] ?? []))
  try check(bigItems.map(\.kind) == ["context"], "oversized attachment is skipped, the session still queues")
  try har.write(to: sides[1])
  // Custom redaction of the target folder that the context does not cover: attachments are skipped, the session is saved.
  var strict = ContextPolicy()
  strict.redactHeaders = ["X-Tenant"]
  CloudContextPolicies.set(strict, for: folder)
  let strictJob = try lib.enqueue(
    Draft(images: ["b.png"], comment: "", title: "Strict", topic: topic), root: root, folders: [topic])
  try check(try job(strictJob).1["attachments"] == nil, "context without the folder's custom redaction is not uploaded")
  CloudContextPolicies.set(ContextPolicy(), for: folder)
  // Sending checks the current policy again: a job from before the redaction is not sent once it is added.
  try check(
    cloudAttachmentAllowed(onDir, index: 2, folder: folder) && cloudAttachmentAllowed(onDir, index: 2, folder: nil),
    "queued attachment passes the current policy")
  CloudContextPolicies.set(strict, for: folder)
  try check(
    !cloudAttachmentAllowed(onDir, index: 2, folder: folder), "redaction added after queueing blocks the upload")
  var disabled = ContextPolicy()
  disabled.enabled = false
  CloudContextPolicies.set(disabled, for: folder)
  try check(
    !cloudAttachmentAllowed(onDir, index: 2, folder: folder), "context turned off after queueing blocks the upload")
  CloudContextPolicies.set(ContextPolicy(), for: folder)

  // Download: invalid records are dropped; a session without attachments has the same fingerprint as before.
  let path = "/api/v1/sessions/" + on.uuidString.lowercased()
  typealias A = RemoteNote.Image.Attachment
  let sha = sessionFingerprint(bundle)
  let note = RemoteNote(
    id: on, title: "T", comment: "", template: "", captions: ["", ""],
    images: [
      RemoteNote.Image(index: 1, path: path + "/images/1", attachments: []),
      RemoteNote.Image(
        index: 2, path: path + "/images/2",
        attachments: [
          A(kind: "context", bytes: bundle.count, sha256: sha, path: path + "/attachments/2/context"),
          A(kind: "evil", bytes: 1, sha256: sha, path: path + "/attachments/2/evil"),
          A(kind: "har", bytes: 1, sha256: sha, path: "/elsewhere"),
          A(kind: "har", bytes: CloudAttachment.limit + 1, sha256: sha, path: path + "/attachments/2/har"),
        ]),
    ])
  let normalized = CloudFolders.normalizedAttachments(note, path: path)
  try check(
    normalized.images[0].attachments == nil && normalized.images[1].attachments?.map(\.kind) == ["context"],
    "invalid attachment entries are dropped")
  let plain = RemoteNote(
    id: on, title: "T", comment: "", template: "", captions: [""],
    images: [RemoteNote.Image(index: 1, path: path + "/images/1")])
  try check(
    try JSONEncoder.sorted.encode(CloudFolders.normalizedAttachments(plain, path: path))
      == JSONEncoder.sorted.encode(plain), "old sessions keep their fingerprint")

  // The MD of a downloaded session has a callout with links into assets/ below a screenshot with context; the others are unchanged.
  let shown = RemoteNote(
    id: on, title: "T", comment: "", template: "{screenshots}", captions: [""],
    images: [RemoteNote.Image(index: 1, path: path + "/images/1")])
  let withContext = cloudSessionBody(shown, images: ["S-1.png"], contexts: [1: ["context": bundle, "har": har]])
  try check(
    withContext.contains("[!bug]-") && withContext.contains("<assets/S-1.context.json>")
      && withContext.contains("<assets/S-1.har>"), "downloaded context gets the callout in Markdown")
  try check(
    cloudSessionBody(shown, images: ["S-1.png"])
      == cloudSessionBody(shown, images: ["S-1.png"], contexts: [2: ["context": bundle]]),
    "sessions without context keep their Markdown")
  // Writing to assets/: the attachment sits next to the image; one removed on the server disappears only if it came from the cloud.
  let assets = root.appendingPathComponent("assets")
  try fm.createDirectory(at: assets, withIntermediateDirectories: true)
  let files = try CloudFolders.shared.writeContextAttachments(
    [2: ["context": bundle, "har": har]], names: ["S-1.png", "S-2.png"], assets: assets)
  try check(
    files.keys.sorted() == ["assets/S-2.context.json", "assets/S-2.har"]
      && (try? Data(contentsOf: assets.appendingPathComponent("S-2.har"))) == har,
    "downloaded attachments land next to the image")
  let mode =
    (try fm.attributesOfItem(atPath: assets.appendingPathComponent("S-2.har").path)[.posixPermissions] as? NSNumber)?
    .intValue
  try check(mode == 0o600, "downloaded attachments stay private")
  try Data("local".utf8).write(to: assets.appendingPathComponent("S-1.har"))
  let after = try CloudFolders.shared.writeContextAttachments(
    [2: ["context": bundle]], names: ["S-1.png", "S-2.png"], assets: assets, previous: files)
  try check(
    after.keys.sorted() == ["assets/S-2.context.json"]
      && !fm.fileExists(atPath: assets.appendingPathComponent("S-2.har").path)
      && fm.fileExists(atPath: assets.appendingPathComponent("S-1.har").path),
    "removed cloud attachments are deleted, local files stay")
  // A locally edited attachment is neither overwritten by a newer cloud version nor deleted when the cloud drops it.
  let local = assets.appendingPathComponent("S-2.context.json")
  try Data("edited".utf8).write(to: local)
  let edited = try CloudFolders.shared.writeContextAttachments(
    [2: ["context": Data("newer".utf8)]], names: ["S-1.png", "S-2.png"], assets: assets, previous: after)
  try check(
    (try? Data(contentsOf: local)) == Data("edited".utf8)
      && edited["assets/S-2.context.json"] == after["assets/S-2.context.json"],
    "a locally edited attachment is not overwritten")
  _ = try CloudFolders.shared.writeContextAttachments(
    [:], names: ["S-1.png", "S-2.png"], assets: assets, previous: after)
  try check(fm.fileExists(atPath: local.path), "a locally edited attachment is not deleted")
}

/// The target folder's policy trims attachments captured for another folder.
func cloudAttachmentPolicyTests() throws {
  func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw BrowserBridgeError(message: message) }
  }
  let dir = fm.temporaryDirectory.appendingPathComponent("sn-restrict-" + UUID().uuidString)
  try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: dir) }
  let context = dir.appendingPathComponent("c.json")
  let har = dir.appendingPathComponent("h.har")
  try Data(
    #"{"format":"screenshot-note-context","version":1,"policy":{"includeConsole":true,"includeNetwork":true,"includeBodies":true,"redactHeaders":["X-Other"],"redactQueryParams":["token","other","mine"]},"hiddenForAllFolders":{"redactHeaders":["X-Other"],"redactQueryParams":["other","Mine"]},"capture":{"rect":[0,0,1,1]},"console":[{"kind":"error","message":"x"}],"summary":{"consoleErrors":1,"requestCount":2,"failedRequests":[{"url":"https://s/t"}]},"trimmed":{"bodies":true,"console":3,"network":4},"elements":[{"selector":"a","name":"secret","text":"t"}]}"#
      .utf8
  ).write(to: context)
  try Data(
    #"{"log":{"entries":[{"request":{"postData":{"text":"pw"}},"response":{"content":{"text":"body","size":4}}}]}}"#
      .utf8
  ).write(to: har)
  var policy = ContextPolicy()
  policy.includeConsole = false
  policy.includeElementText = false
  policy.includeBodies = false
  policy.redactQueryParams = ["mine"]
  try check(
    restrictContextFile(context, har: false, policy: policy) && restrictContextFile(har, har: true, policy: policy),
    "restricted files stay")
  let c = String(decoding: try Data(contentsOf: context), as: UTF8.self)
  let h = String(decoding: try Data(contentsOf: har), as: UTF8.self)
  try check(
    !c.contains("\"message\"") && !c.contains("secret") && c.contains("\"selector\""),
    "console and element texts are stripped")
  // What the other folders took and hid does not show either.
  var object = json(try Data(contentsOf: context))
  func part(_ key: String) -> NSDictionary { object[key] as? NSDictionary ?? [:] }
  try check(
    part("policy") == [
      "includeConsole": false, "includeNetwork": true, "includeBodies": false, "redactHeaders": [String](),
      "redactQueryParams": ["token", "mine"],
    ] && object["hiddenForAllFolders"] == nil && object["capture"] != nil, "policy of the file: \(part("policy"))")
  try check(
    part("summary")["consoleErrors"] as? Int == 0 && part("summary")["requestCount"] as? Int == 2
      && part("trimmed") == ["bodies": false, "console": 0, "network": 4], "counts of the file: \(object)")
  try check(!h.contains("pw") && !h.contains("body") && h.contains("\"size\":0"), "HAR bodies are stripped")
  policy.includeNetwork = false
  try check(!restrictContextFile(har, har: true, policy: policy), "HAR is skipped without network")
  policy.includeElements = false
  try check(restrictContextFile(context, har: false, policy: policy), "restricted again")
  object = json(try Data(contentsOf: context))
  try check(
    object["capture"] == nil && part("summary")["requestCount"] as? Int == 0
      && (part("summary")["failedRequests"] as? [Any])?.isEmpty == true, "network and elements off: \(object)")
  // The target folder's custom headers and parameters must be in the capture policy (case-insensitive).
  let bundle = dir.appendingPathComponent("p.json")
  try Data(
    #"{"format":"screenshot-note-context","version":1,"policy":{"redactHeaders":["x-tenant"],"redactQueryParams":["token","email"]}}"#
      .utf8
  ).write(to: bundle)
  var custom = ContextPolicy()
  try check(contextRedactionCovers(bundle, policy: custom), "no custom lists always pass")
  custom.redactHeaders = ["X-Tenant"]
  custom.redactQueryParams = ["Email"]
  try check(contextRedactionCovers(bundle, policy: custom), "covered lists pass")
  custom.redactQueryParams = ["phone"]
  try check(!contextRedactionCovers(bundle, policy: custom), "missing query param blocks the context")
  try check(
    !contextRedactionCovers(context, policy: custom), "bundle without policy is blocked when custom lists exist")
}
