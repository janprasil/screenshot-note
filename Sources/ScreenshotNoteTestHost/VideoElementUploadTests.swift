import AppKit

@testable import ScreenshotNoteKit

/// Element positions of a video (ADR 0007): the `elements` attachment next to the video, an old server, download back to assets/.
@MainActor func videoElementUploadTests() async throws {
  // Kind, file name, MIME type and limit.
  let item = CloudAttachment(index: 2, kind: "elements", bytes: 1, sha256: "a")
  assert(
    item.filename == "2.elements.json" && item.contentType == "application/json"
      && CloudAttachment.sizeLimit("elements", .old) == 8 * 1024 * 1024 && !item.isContext
      && CloudAttachment.validKind("elements"))
  // Any client rejection skips the sidecar; sign-in, timeout, rate limit and server errors retry.
  let rows: [(Int, OutboxDisposition)] = [
    (400, .skip), (403, .skip), (404, .skip), (409, .skip), (413, .skip), (422, .skip), (401, .retry), (408, .retry),
    (429, .retry), (500, .retry), (503, .retry),
  ]
  for (status, expected) in rows {
    let got = OutboxPolicy.disposition(for: CloudFailure("x", status: status), operation: .elements)
    assert(got == expected, "elements \(status): \(got)")
  }
  assert(OutboxPolicy.disposition(for: CloudFailure("x", status: 409), operation: .attachment) == .retry)
  // A folder without element texts gets the sidecar without them: neither `text` nor the accessible `name`.
  let stripped = json(
    elementsWithoutText(Data(#"{"version":1,"elements":{"e1":{"tag":"a","text":"secret","name":"n"}}}"#.utf8))!)
  assert((stripped["elements"] as? [String: [String: String]]) == ["e1": ["tag": "a"]], "\(stripped)")
  assert(elementsWithoutText(Data("[]".utf8)) == nil)
  print("PASS: elements attachment kind, limit, rejection table and stripping element texts")

  let root = fm.temporaryDirectory.appendingPathComponent("sn-elements-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let suite = "ScreenshotNoteTests.\(UUID().uuidString)"
  let previousDefaults = CloudContextPolicies.defaults
  CloudContextPolicies.defaults = UserDefaults(suiteName: suite)!
  defer {
    CloudContextPolicies.defaults.removePersistentDomain(forName: suite)
    CloudContextPolicies.defaults = previousDefaults
  }
  let restore = ReviewStub.install()
  defer { restore() }
  let vault = CloudMemoryVault()
  vault.value = cloudFixtureConnection()
  let c = vault.value!
  let topic = Topic(
    id: "cloud", name: "Cloud", detail: "", folder: "", combined: false, combinedFile: "N.md", cloudFolderID: UUID(),
    cloudOwnerID: c.ownerID!, cloudOrigin: c.endpoint)
  CloudContextPolicies.set(ContextPolicy(), for: topic.cloudFolderID!)

  // Server: accepts uploads and attachments; `oldServer` answers like the web before ADR 0007 (unknown kind = 404).
  var oldServer = false
  // `conflict`: the item has no active video with the sent hash (409 job_conflict).
  var conflict = false
  var elementPuts = 0
  var manifests: [String: [String: Any]] = [:]
  var puts: [String: Data] = [:]
  ReviewStub.handler = { method, path, body in
    let parts = path.split(separator: "/").map(String.init)
    if method == "GET", let answer = reviewSession(path) { return answer }
    if path == "/api/v1/me" { return (200, ["data": ["id": c.ownerID!.uuidString]]) }
    if parts.count == 7, parts[2] == "sessions", parts[4] == "attachments", method == "PUT" {
      if oldServer && parts[6] == "elements" { return (404, ["error": ["code": "not_found"]]) }
      if parts[6] == "elements" { elementPuts += 1 }
      if conflict && parts[6] == "elements" { return (409, ["error": ["code": "job_conflict"]]) }
      puts[parts[5] + "/" + parts[6]] = body
      return (200, ["data": ["confirmed": true]])
    }
    guard parts.count >= 4, parts[2] == "uploads" else { return (404, ["error": ["code": "not_found"]]) }
    let id = parts[3]
    if parts.count == 4 && method == "PUT" { manifests[id] = json(body) }
    if parts.count == 6 { return (200, ["data": [:]]) }
    let done = parts.last == "commit"
    let count = (manifests[id]?["images"] as? [Any])?.count ?? 1
    return (
      200,
      [
        "data": [
          "session_id": id, "state": done ? "committed" : "uploading",
          "manifest_digest": sessionFingerprint(
            (try? JSONSerialization.data(withJSONObject: manifests[id] ?? [:], options: .sortedKeys)) ?? Data()),
          "confirmed_indices": done ? Array(1...count) : [],
        ]
      ]
    )
  }
  let shots = root.appendingPathComponent("shots")
  try fm.createDirectory(at: shots, withIntermediateDirectories: true)
  let sidecar = Data(
    #"{"format":"screenshot-note-elements","version":1,"elements":{"e1":{"tag":"a","text":"Buy"}},"frames":[]}"#.utf8)
  /// A video item: poster, MP4, video.json and optionally the sidecar.
  func video(_ name: String, elements: Data?) throws {
    let poster = shots.appendingPathComponent(name)
    try cloudFixturePNG(0.5).write(to: poster)
    let sides = videoSidecars(poster)
    try Data([0, 0, 0, 8]).write(to: sides[0])
    try fm.createDirectory(at: sides[1], withIntermediateDirectories: true)
    try JSONEncoder().encode(VideoInfo(durationMs: 1000, width: 8, height: 6, frames: [])).write(
      to: sides[1].appendingPathComponent("video.json"))
    if let elements { try elements.write(to: videoElementsSidecar(poster)) }
  }
  func upload(_ name: String) async throws -> CloudLibrary {
    puts = [:]
    let lib = CloudLibrary(
      queue: root.appendingPathComponent("queue-" + name), vault: vault, endpoint: CloudEndpoint(c.endpoint)!,
      recycle: { try fm.removeItem(at: $0) })
    _ = try lib.enqueue(
      Draft(images: [name], comment: "", title: "Rec " + name, topic: topic), root: shots, folders: [topic])
    await lib.sync()
    await lib.videoTask?.value
    return lib
  }

  try video("with.png", elements: sidecar)
  var lib = try await upload("with.png")
  assert(puts["1/video"] != nil && puts["1/elements"] == sidecar, "\(puts.keys)")
  assert(lib.pendingCount == 0 && lib.parkedItems.isEmpty && lib.lastError == nil, "\(lib.lastError ?? "")")
  // The sidecar is bound to the item's active video like key frames: x-video-sha256 is the sha256 of the MP4, no time.
  let elementHeaders = ReviewStub.headers.first { $0.key.hasSuffix("/attachments/1/elements") }?.value ?? [:]
  assert(
    elementHeaders["x-video-sha256"] == sessionFingerprint(Data([0, 0, 0, 8]))
      && elementHeaders["x-timestamp-ms"] == nil && elementHeaders["x-sha256"] == sessionFingerprint(sidecar),
    "\(elementHeaders)")
  // 409 job_conflict (the video was replaced, deleted or not confirmed): the sidecar is dropped, not retried.
  conflict = true
  elementPuts = 0
  try video("conflict.png", elements: sidecar)
  lib = try await upload("conflict.png")
  await lib.sync()
  assert(
    puts["1/video"] != nil && elementPuts == 1 && lib.pendingCount == 0 && lib.parkedItems.isEmpty
      && lib.lastError == nil, "\(elementPuts) \(lib.lastError ?? "")")
  conflict = false
  try video("without.png", elements: nil)
  lib = try await upload("without.png")
  assert(puts["1/video"] != nil && puts["1/elements"] == nil && lib.pendingCount == 0)
  // Over 8 MiB the sidecar is skipped and the video goes alone.
  try video("big.png", elements: Data(count: CloudVideoLimits.old.elementsMaxBytes + 1))
  lib = try await upload("big.png")
  assert(puts["1/video"] != nil && puts["1/elements"] == nil && lib.pendingCount == 0 && lib.parkedItems.isEmpty)
  // Without element texts in the target folder the texts stay on the Mac.
  var noText = ContextPolicy()
  noText.includeElementText = false
  CloudContextPolicies.set(noText, for: topic.cloudFolderID!)
  try video("notext.png", elements: sidecar)
  lib = try await upload("notext.png")
  let sent = puts["1/elements"].map(json)
  assert((sent?["elements"] as? [String: [String: String]]) == ["e1": ["tag": "a"]])
  // Page elements off in the folder: nothing is sent.
  var noElements = ContextPolicy()
  noElements.includeElements = false
  CloudContextPolicies.set(noElements, for: topic.cloudFolderID!)
  try video("noelements.png", elements: sidecar)
  lib = try await upload("noelements.png")
  assert(puts["1/video"] != nil && puts["1/elements"] == nil)
  CloudContextPolicies.set(ContextPolicy(), for: topic.cloudFolderID!)
  // Context removed in the composer: the element sidecar goes with it and is not uploaded.
  try video("dropped.png", elements: sidecar)
  try Data("{}".utf8).write(to: contextSidecars(shots.appendingPathComponent("dropped.png"))[0])
  Composer(
    draft: Draft(
      images: ["dropped.png"], comment: "", title: "Dropped", topic: topic,
      contexts: ["dropped.png": "dropped.png.context.json"]), root: shots
  ).dropImageContext("dropped.png")
  lib = try await upload("dropped.png")
  assert(puts["1/video"] != nil && puts["1/elements"] == nil, "\(puts.keys)")
  // A sidecar that cannot be deleted keeps the context (and its badge), so the user sees the removal did not happen.
  let locked = root.appendingPathComponent("locked")
  try fm.createDirectory(at: locked, withIntermediateDirectories: true)
  try cloudFixturePNG(0.5).write(to: locked.appendingPathComponent("l.png"))
  try sidecar.write(to: videoElementsSidecar(locked.appendingPathComponent("l.png")))
  try Data("{}".utf8).write(to: contextSidecars(locked.appendingPathComponent("l.png"))[0])
  let lockedEditor = Composer(
    draft: Draft(
      images: ["l.png"], comment: "", title: "Locked", topic: topic, contexts: ["l.png": "l.png.context.json"]),
    root: locked)
  try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
  lockedEditor.dropImageContext("l.png")
  try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
  assert(
    lockedEditor.draft.contexts?["l.png"] != nil
      && fm.fileExists(atPath: videoElementsSidecar(locked.appendingPathComponent("l.png")).path),
    "context dropped although the sidecar stayed")
  // sn:track only when the sidecar goes out: not after a removed context, not in a folder without page elements.
  struct Annotated: Encodable {
    var marks: [Mark]
    var crop: NSRect
  }
  func bound(_ name: String) throws {
    try video(name, elements: sidecar)
    var mark = Mark(
      tool: .element, points: [NSPoint(x: 1, y: 1), NSPoint(x: 4, y: 4)], color: .red, width: 4, text: "Note",
      bold: false, italic: false, underline: false, fontSize: 28)
    mark.element = ElementInfo(number: 1, selector: "a", tag: "a", name: "", text: "", key: "e1")
    try JSONEncoder().encode(Annotated(marks: [mark], crop: NSRect(x: 0, y: 0, width: 8, height: 6))).write(
      to: annotationSidecar(shots.appendingPathComponent(name)))
  }
  func tracked(_ name: String) async throws -> Bool {
    manifests = [:]
    _ = try await upload(name)
    let sent = manifests.values.compactMap { try? JSONSerialization.data(withJSONObject: $0) }
    assert(!sent.isEmpty && sent.allSatisfy { String(decoding: $0, as: UTF8.self).contains("sn:area") })
    return sent.contains { String(decoding: $0, as: UTF8.self).contains("sn:track e1") }
  }
  try bound("tracked.png")
  let withTrack = try await tracked("tracked.png")
  assert(withTrack, "sn:track missing with the sidecar")
  try bound("untracked.png")
  Composer(draft: Draft(images: ["untracked.png"], comment: "", title: "U", topic: topic), root: shots)
    .dropImageContext("untracked.png")
  let afterRemoval = try await tracked("untracked.png")
  assert(!afterRemoval, "sn:track after the sidecar was removed")
  CloudContextPolicies.set(noElements, for: topic.cloudFolderID!)
  try bound("off.png")
  let policyOff = try await tracked("off.png")
  assert(!policyOff, "sn:track in a folder without page elements")
  CloudContextPolicies.set(ContextPolicy(), for: topic.cloudFolderID!)
  // Every file that travels with an image takes its name in assets/, a stale element sidecar too.
  let names = root.appendingPathComponent("names")
  try fm.createDirectory(at: names, withIntermediateDirectories: true)
  for ext in ["context.json", "har", "mp4", "frames", "elements.json"] + videoLayerExtensions {
    let file = names.appendingPathComponent("n." + ext)
    try Data().write(to: file)
    assert(assetStemTaken(names, "n"), "n.\(ext) does not take the name")
    try fm.removeItem(at: file)
  }
  try Data().write(to: names.appendingPathComponent("n.jpg"))
  assert(assetStemTaken(names, "n", ext: "jpg") && !assetStemTaken(names, "n"))
  print(
    "PASS: a failed element sidecar removal keeps the context, sn:track only when the sidecar goes out, every file next to an image takes its asset name"
  )
  // An old server rejects the kind: the session, video and frames are uploaded, the job is done without a message.
  oldServer = true
  try video("old.png", elements: sidecar)
  lib = try await upload("old.png")
  assert(
    puts["1/video"] != nil && puts["1/elements"] == nil && lib.pendingCount == 0 && lib.parkedItems.isEmpty
      && lib.lastError == nil, "\(lib.lastError ?? "")")
  oldServer = false
  print(
    "PASS: elements sidecar uploads with the video, skipped without it, over the limit, bound to the video hash, dropped on 409, by folder policy, after removed context and on an old server"
  )

  // Download: the session lists the sidecar, it is written as assets/<name>.elements.json and removed when it is gone.
  let path = "/api/v1/sessions/" + UUID().uuidString.lowercased()
  let note = RemoteNote(
    id: UUID(), title: "", comment: "", template: "", captions: [""],
    images: [
      .init(
        index: 1, path: path + "/images/1",
        attachments: [
          .init(
            kind: "elements", bytes: sidecar.count, sha256: sessionFingerprint(sidecar),
            path: path + "/attachments/1/elements"),
          .init(
            kind: "elements", bytes: CloudVideoLimits.old.elementsMaxBytes + 1, sha256: sessionFingerprint(sidecar),
            path: path + "/attachments/1/elements"),
        ])
    ])
  assert(CloudFolders.normalizedAttachments(note, path: path).images[0].attachments?.map(\.bytes) == [sidecar.count])
  let assets = root.appendingPathComponent("assets")
  try fm.createDirectory(at: assets, withIntermediateDirectories: true)
  let written = try CloudFolders.shared.writeContextAttachments(
    [1: ["elements": sidecar]], names: ["A.png"], assets: assets)
  let local = assets.appendingPathComponent("A.elements.json")
  assert(
    written == ["assets/A.elements.json": sessionFingerprint(sidecar)] && (try? Data(contentsOf: local)) == sidecar)
  _ = try CloudFolders.shared.writeContextAttachments([:], names: ["A.png"], assets: assets, previous: written)
  assert(!fm.fileExists(atPath: local.path))
  print("PASS: elements sidecar downloads to assets/<name>.elements.json and goes away with the cloud copy")

  // Local export: the sidecar goes to assets/ by the same element policy as the upload, with or without page context.
  func exported(_ name: String, policy: ContextPolicy, context: Bool) throws -> Data? {
    try video(name, elements: sidecar)
    try Data("{}".utf8).write(to: contextSidecars(shots.appendingPathComponent(name))[0])
    let dest = root.appendingPathComponent("local-" + name)
    var local = Topic(id: "local", name: "L", detail: "", folder: dest.path, combined: false, combinedFile: "N.md")
    local.contextPolicy = policy
    try finish(
      Draft(
        images: [name], comment: "", title: "Local", topic: local,
        contexts: context ? [name: name + ".context.json"] : nil), root: shots, dest: dest)
    let out = dest.appendingPathComponent("assets")
    let files = try fm.contentsOfDirectory(atPath: out.path).filter { $0.hasSuffix(".elements.json") }
    assert(files.count <= 1 && files.allSatisfy { $0.hasSuffix("-1.elements.json") }, "\(files)")
    return files.first.flatMap { try? Data(contentsOf: out.appendingPathComponent($0)) }
  }
  let full = try exported("L1.png", policy: ContextPolicy(), context: true)
  assert(full == sidecar, "\(String(describing: full))")
  let plain = try exported("L2.png", policy: noText, context: true).map(json)
  assert((plain?["elements"] as? [String: [String: String]]) == ["e1": ["tag": "a"]], "\(String(describing: plain))")
  let withoutElements = try exported("L3.png", policy: noElements, context: true)
  let withoutContext = try exported("L4.png", policy: ContextPolicy(), context: false)
  assert(withoutElements == nil && withoutContext == sidecar, "\(String(describing: withoutContext))")
  // A reopened session: removing the context deletes the sidecar from assets/ after saving.
  var reopenTopic = Topic(
    id: "local", name: "L", detail: "", folder: root.appendingPathComponent("local-L1.png").path, combined: false,
    combinedFile: "N.md")
  reopenTopic.contextPolicy = ContextPolicy()
  let work = root.appendingPathComponent("reopen")
  try fm.createDirectory(at: work, withIntermediateDirectories: true)
  let reopened = try workingDraft(from: previousSessions(for: reopenTopic)[0], topic: reopenTopic, root: work)
  let reopenedImage = reopened.images[0]
  assert(fm.fileExists(atPath: videoElementsSidecar(work.appendingPathComponent(reopenedImage)).path))
  let editor = Composer(draft: reopened, root: work)
  editor.dropImageContext(reopenedImage)
  try finishSession(editor.draft, root: work, folders: [reopenTopic])
  let reopenAssets = root.appendingPathComponent("local-L1.png/assets")
  let left = try fm.contentsOfDirectory(atPath: reopenAssets.path)
  assert(left.allSatisfy { !$0.hasSuffix(".elements.json") }, "\(left)")
  print(
    "PASS: elements sidecar exports to assets/ by folder policy with or without page context, without texts, and goes with removed context"
  )
}
