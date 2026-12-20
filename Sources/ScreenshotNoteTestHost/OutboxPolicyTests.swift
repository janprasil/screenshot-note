import AppKit

@testable import ScreenshotNoteKit

/// One "what to do with an API error" table for all outbox queues (M1), without a network.
func outboxDispositionTableTests() {
  func f(_ status: Int, _ code: CloudErrorCode? = nil) -> CloudFailure { CloudFailure("x", status: status, code: code) }
  let bare = f(404)
  let api = f(404, .notFound)
  let html = CloudFailure("x", status: 404, code: .unknown("html"))
  let upload = OutboxOperation.upload(addition: false, team: false)
  let addition = OutboxOperation.upload(addition: true, team: false)
  let team = OutboxOperation.upload(addition: false, team: true)
  let rows: [(CloudFailure, OutboxOperation, OutboxDisposition, String)] = [
    // 404: final only when verified from the API; bare, HTML and 405 are retried everywhere.
    (api, .removal, .done, "removal api 404"), (bare, .removal, .retry, "removal bare 404"),
    (html, .removal, .retry, "removal html 404"),
    (api, .edit, .park(.notFound), "edit api 404"), (bare, .edit, .retry, "edit bare 404"),
    (f(405), .edit, .retry, "edit 405"),
    (api, .tags, .park(.notFound), "tags api 404"), (bare, .tags, .retry, "tags bare 404"),
    (f(405), .tags, .retry, "tags 405"),
    (api, team, .park(.teamUnavailable), "team upload api 404"), (bare, team, .retry, "team upload bare 404"),
    (api, addition, .park(.cannotExtend), "addition api 404"), (bare, addition, .retry, "addition bare 404"),
    (api, upload, .retry, "new upload 404"),
    // Trash: uploads and edits are parked, attachment removals wait in the queue.
    (f(409, .sessionTrashed), upload, .park(.sessionTrashed), "upload session_trashed"),
    (f(409, .folderTrashed), upload, .park(.folderTrashed), "upload folder_trashed"),
    (f(409, .sessionTrashed), .edit, .park(.sessionTrashed), "edit session_trashed"),
    (f(409, .folderTrashed), .tags, .park(.sessionTrashed), "tags folder_trashed"),
    (f(409, .sessionTrashed), .removal, .retry, "removal session_trashed"),
    (f(409, .jobConflict), .removal, .retry, "removal job_conflict"),
    (f(409, .jobConflict), upload, .park(.conflict), "upload job_conflict"),
    // Race: an addition and an edit are merged; a new session with a change elsewhere is retried.
    (f(409, .sessionChanged), addition, .rebase, "addition session_changed"),
    (f(409, .sessionChanged), .edit, .rebase, "edit session_changed"),
    (f(409, .sessionChanged), upload, .retry, "upload session_changed"),
    (f(409, .subfolderNotFound), upload, .toFolderRoot, "subfolder gone"),
    // Rejection: 400 parks edits and removals; tags only with a known code, uploads after retrying (classify).
    (f(400, .invalidParameters), .edit, .park(.rejected), "edit 400"), (f(413), .edit, .park(.rejected), "edit 413"),
    (f(400, .invalidLabel), .tags, .park(.rejected), "tags invalid_label"), (f(400), .tags, .retry, "tags other 400"),
    (f(409, .tagLimit), .tags, .park(.rejected), "tags tag_limit"),
    (f(409, .resourceLimit), .tags, .park(.rejected), "tags legacy resource_limit"),
    (f(409, .groupConflict), .tags, .park(.rejected), "tags group_conflict"),
    (f(400, .invalidParameters), .removal, .park(.rejected), "removal 400"),
    (f(400, .folderRequired), upload, .park(.folderRequired), "upload folder_required"),
    (f(400), upload, .retry, "upload other 400"),
    // Role and device: another member's session is parked everywhere; a device without permission stops the queue, removals are parked (decision of 15 Dec).
    (f(403, .roleForbidden), .edit, .park(.roleForbidden), "edit role"),
    (f(403, .roleForbidden), .tags, .park(.roleForbidden), "tags role"),
    (f(403, .roleForbidden), .removal, .park(.roleForbidden), "removal role"),
    (f(403, .roleForbidden), team, .park(.roleForbidden), "upload role"),
    (f(403, .deviceForbidden), .edit, .retry, "edit device"),
    (f(403, .deviceForbidden), .removal, .park(.rejected), "removal device"),
    (f(403, .deviceForbidden), .attachment, .skip, "attachment device skipped"),
    // Quota: library backoff; removals have no quota (classify stops the queue).
    (f(402), upload, .cooldown, "upload 402"), (f(413, .billingStorageLimit), .edit, .cooldown, "edit storage"),
    (f(402), .tags, .cooldown, "tags 402"), (f(402), .removal, .retry, "removal 402"),
    // Attachment of a session being uploaded: a rejection skips it, a transient error is retried with the whole job.
    (f(415), .attachment, .skip, "attachment 415"), (f(404), .attachment, .skip, "attachment 404"),
    (f(409, .sessionTrashed), .attachment, .skip, "attachment trashed"),
    (f(503), .attachment, .retry, "attachment 503"),
    (f(503), .edit, .retry, "edit 503"), (f(429), .removal, .retry, "removal 429"),
  ]
  for (failure, operation, expected, name) in rows {
    assert(OutboxPolicy.disposition(for: failure, operation: operation) == expected, name)
  }
  assert(
    OutboxPolicy.disposition(for: URLError(.timedOut), operation: .edit) == .retry
      && OutboxPolicy.disposition(for: CloudFailure.invalid, operation: .removal) == .retry, "local errors retry")
  // The park/cooldown branches read the error via CloudFailure.of: an API error stays, any other is wrapped instead of crashing (as!).
  let quota = f(402)
  assert(
    CloudFailure.of(quota).status == 402 && CloudFailure.of(URLError(.timedOut)).status == 0
      && !CloudFailure.of(URLError(.timedOut)).message.isEmpty, "failure unwrap")
  print(
    "PASS: one outbox disposition table for uploads, additions, edits, tags, attachment removals and uploaded attachments"
  )
}

/// The shared reason.txt write of every park path: written next to the parked item; a missing directory only logs.
func writeParkedReasonTests() {
  let dir = fm.temporaryDirectory.appendingPathComponent("ScreenshotNote-ParkedReason-" + UUID().uuidString)
  try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: dir) }
  writeParkedReason("Důvod „x“", to: dir)
  assert((try? String(contentsOf: dir.appendingPathComponent("reason.txt"), encoding: .utf8)) == "Důvod „x“")
  let missing = dir.appendingPathComponent("missing")
  writeParkedReason("y", to: missing)
  assert(!fm.fileExists(atPath: missing.appendingPathComponent("reason.txt").path))
  print("PASS: parked reason is written next to the parked item; a missing directory leaves no file")
}

/// Postponed findings from the phase 2 review: edit race, identity of removed attachments, queue per account, device_forbidden, park that failed to write.
@MainActor func outboxFollowupTests() async throws {
  let language = AppLanguage.override
  AppLanguage.override = "cs"
  defer { AppLanguage.override = language }
  let root = fm.temporaryDirectory.appendingPathComponent("sn-outbox-policy-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let restore = ReviewStub.install()
  defer { restore() }
  let vault = CloudMemoryVault()
  vault.value = cloudFixtureConnection()
  let c = vault.value!
  let owner = c.ownerID!
  var clock = Date(timeIntervalSince1970: 1_800_000_000)
  let queue = root.appendingPathComponent("queue")
  let lib = CloudLibrary(
    queue: queue, vault: vault, endpoint: CloudEndpoint(c.endpoint)!, now: { clock },
    recycle: { try fm.removeItem(at: $0) })
  func pass() async {
    clock = clock.addingTimeInterval(4000)
    await lib.sync()
  }
  typealias Fields = CloudLibrary.CloudEdit.Fields

  // 1. Saving during sending (PATCH): the newer edit stays in the queue with the base and revision from the server, nothing is lost.
  let shots = root.appendingPathComponent("shots")
  try fm.createDirectory(at: shots, withIntermediateDirectories: true)
  let png = cloudFixturePNG(0.6)
  try png.write(to: shots.appendingPathComponent("old.png"))
  let id = UUID()
  let shas = [sessionFingerprint(png)]
  let editFile = queue.appendingPathComponent(".edits/" + id.uuidString.lowercased() + ".json")
  var server =
    [
      "id": UUID().uuidString, "title": "T0", "comment": "C0", "captions": [""], "revision": "4",
      "images": [["index": 1, "path": "/api/v1/sessions/x/images/1"]],
    ] as [String: Any]
  var patches: [[String: Any]] = []
  var inFlight: (() -> Void)? = nil
  ReviewStub.handler = { method, path, body in
    if path == "/api/v1/me" { return (200, ["data": ["id": owner.uuidString]]) }
    if method == "PATCH" {
      let sent = json(body)
      patches.append(sent)
      guard sent["revision"] as? String == server["revision"] as? String else {
        return (409, ["error": ["code": "session_changed", "message": "Změněno."]])
      }
      for key in ["title", "comment", "captions"] { server[key] = sent[key] }
      server["revision"] = String(Int(server["revision"] as! String)! + 1)
      inFlight?()
      inFlight = nil
    }
    return (200, ["data": server])
  }
  try lib.enqueueEdit(
    Draft(images: ["old.png"], comment: "C0", title: "T1"), root: shots, sessionID: id, base: shas,
    original: Fields(title: "T0", comment: "C0", captions: [""]), revision: "4")
  // During the PATCH the user saves again (comment); the write matches enqueueEdit with a higher generation.
  inFlight = {
    var newer = json(try! Data(contentsOf: editFile))
    newer["fields"] = ["title": "T1", "comment": "C2", "captions": [""]]
    newer["generation"] = 2
    try! JSONSerialization.data(withJSONObject: newer).write(to: editFile)
  }
  await pass()
  assert(
    patches.count == 1 && server["title"] as? String == "T1" && lib.pendingCount == 1
      && lib.queuedEdit(id)?.comment == "C2", "newer save during PATCH stays queued")
  await pass()
  assert(
    patches.count == 2 && patches[1]["revision"] as? String == "5" && server["comment"] as? String == "C2"
      && server["title"] as? String == "T1" && lib.pendingCount == 0, "newer save sent on top of the first")
  print(
    "PASS: a text edit saved again while its PATCH is in flight stays queued with the server revision and is sent next; nothing is deleted"
  )

  // 2. Attachment removals keep identity: a screenshot deleted on the web shifts positions, the context is deleted at the right screenshot.
  let s2 = UUID()
  let ctxA = Data("A".utf8)
  let ctxB = Data("B".utf8)
  let shaA = sessionFingerprint(ctxA)
  let shaB = sessionFingerprint(ctxB)
  let base = root.appendingPathComponent("cloud").path
  SessionIndex.shared.put(
    SessionRecord(
      id: s2.uuidString.lowercased(), file: base + "/S2/S2.md", start: 0, length: 0, hash: "", heading: "",
      title: "Dvě", comment: "", template: "", images: ["1.png", "2.png"], notes: [:], combined: false, footer: "",
      files: ["assets/1.context.json": shaA, "assets/2.context.json": shaB], seen: 0, base: base))
  var draft = Draft(images: ["a.png", "b.png"], comment: "", title: "Dvě")
  draft.previous = PreviousSessionTarget(
    path: "", start: 0, length: 0, original: "", fingerprint: "", imported: ["a.png": "1.png", "b.png": "2.png"])
  draft.removedContexts = ["2.png"]
  try lib.enqueueAttachmentRemoval(draft, sessionID: s2)
  // Meanwhile the first screenshot disappeared on the web: context B is now at screenshot 1.
  var deletes: [String] = []
  var detail: (Int, Any) = (
    200,
    [
      "data": [
        "id": s2.uuidString, "title": "Dvě", "comment": "", "template": "", "captions": [""],
        "images": [
          [
            "index": 1, "path": "/api/v1/sessions/\(s2.uuidString.lowercased())/images/1",
            "attachments": [["kind": "context", "bytes": 1, "sha256": shaB, "path": "/x"]],
          ]
        ],
      ]
    ] as [String: Any]
  )
  ReviewStub.handler = { method, path, _ in
    if path == "/api/v1/me" { return (200, ["data": ["id": owner.uuidString]]) }
    if method == "DELETE" {
      deletes.append(path)
      return (200, ["data": ["deleted": 1]])
    }
    if path.hasSuffix(s2.uuidString.lowercased()) { return detail }
    return (404, ["error": ["code": "not_found", "message": "Not found."]])
  }
  await pass()
  assert(
    deletes.count == 3 && deletes.allSatisfy { $0.contains("/attachments/1/") } && lib.pendingCount == 0,
    "removal follows the attachment identity: \(deletes)")
  // The attachment is no longer on the server (deleted elsewhere): nothing is deleted and the removal is done.
  try lib.enqueueAttachmentRemoval(draft, sessionID: s2)
  detail = (
    200,
    [
      "data": [
        "id": s2.uuidString, "title": "Dvě", "comment": "", "template": "", "captions": [""],
        "images": [["index": 1, "path": "/api/v1/sessions/\(s2.uuidString.lowercased())/images/1"]],
      ]
    ] as [String: Any]
  )
  deletes = []
  await pass()
  assert(deletes.isEmpty && lib.pendingCount == 0 && lib.parkedItems.isEmpty, "attachment already gone")
  // The session verifiably does not exist (not_found on the detail): the removal is done; a bare detail 404 keeps it in the queue.
  try lib.enqueueAttachmentRemoval(draft, sessionID: s2)
  detail = (404, Data())
  await pass()
  assert(lib.pendingCount == 1 && lib.parkedItems.isEmpty, "bare 404 on the detail keeps the removal")
  detail = (404, ["error": ["code": "not_found", "message": "Not found."]])
  await pass()
  assert(
    lib.pendingCount == 0 && lib.parkedItems.isEmpty && deletes.isEmpty,
    "confirmed 404 on the detail finishes the removal")
  print(
    "PASS: attachment removals keep the attachment identity: a shifted image is found by sha256, a missing attachment or session needs no DELETE"
  )

  // 3. Removal queue per account: another account's pending removal of the same session stays, our own is written next to it (nothing goes to Set Aside).
  let removals = queue.appendingPathComponent(".attachment-removals")
  let shared = UUID()
  let foreign = UUID()
  let legacy = removals.appendingPathComponent(shared.uuidString.lowercased() + ".json")
  try JSONSerialization.data(withJSONObject: [
    "endpoint": c.endpoint, "ownerID": foreign.uuidString, "sessionID": shared.uuidString, "indices": [2],
  ]).write(to: legacy)
  var mine = draft
  mine.removedContexts = ["1.png"]
  try lib.enqueueAttachmentRemoval(mine, sessionID: shared)
  let files = try fm.contentsOfDirectory(atPath: removals.path).filter { $0.hasPrefix(shared.uuidString.lowercased()) }
  assert(
    files.count == 2 && fm.fileExists(atPath: legacy.path) && lib.parkedItems.isEmpty && lib.pendingCount == 1,
    "foreign removal untouched: \(files)")
  ReviewStub.handler = { method, path, _ in
    if path == "/api/v1/me" { return (200, ["data": ["id": owner.uuidString]]) }
    if method == "DELETE" {
      deletes.append(path)
      return (200, ["data": ["deleted": 1]])
    }
    return (404, ["error": ["code": "not_found", "message": "Not found."]])
  }
  deletes = []
  await pass()
  assert(
    deletes.count == 3 && fm.fileExists(atPath: legacy.path) && lib.pendingCount == 0,
    "own removal sent, foreign one kept for its account")
  print(
    "PASS: the attachment removal queue is keyed by session and account; another account's pending removal stays queued for that account"
  )

  // 4. 403 device_forbidden on a removal: parked, and the app verifies the connection (onDeviceForbidden).
  var verified: [String] = []
  lib.onDeviceForbidden = { verified.append($0) }
  let denied = UUID()
  var deniedDraft = mine
  deniedDraft.removedContexts = ["1.png"]
  try lib.enqueueAttachmentRemoval(deniedDraft, sessionID: denied)
  ReviewStub.handler = { method, path, _ in
    if path == "/api/v1/me" { return (200, ["data": ["id": owner.uuidString]]) }
    if method == "DELETE" {
      return (403, ["error": ["code": "device_forbidden", "message": "Zařízení nemá právo zápisu."]])
    }
    return (404, ["error": ["code": "not_found", "message": "Not found."]])
  }
  await pass()
  assert(
    verified == [c.token] && lib.parkedItems.count == 1 && lib.parkedItems[0].kind == .removal,
    "device_forbidden removal verifies the device")
  try lib.discardParked(lib.parkedItems[0])
  lib.onDeviceForbidden = nil
  print("PASS: 403 device_forbidden on an attachment removal parks it and asks the app to verify the device")

  // 5. The park is not written (Set Aside cannot be written): the edit stays in the queue with a backoff and the message does not claim it is parked.
  let stuck = UUID()
  try lib.enqueueEdit(
    Draft(images: ["old.png"], comment: "C0", title: "Zaseklá"), root: shots, sessionID: stuck, base: shas,
    original: Fields(title: "T0", comment: "C0", captions: [""]), revision: "4")
  let conflicts = queue.appendingPathComponent(".conflicts")
  try? fm.createDirectory(at: conflicts, withIntermediateDirectories: true)
  try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: conflicts.path)
  defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: conflicts.path) }
  var patched = 0
  ReviewStub.handler = { method, path, _ in
    if path == "/api/v1/me" { return (200, ["data": ["id": owner.uuidString]]) }
    if method == "PATCH" {
      patched += 1
      return (409, ["error": ["code": "session_trashed", "message": "Relace je v koši."]])
    }
    return (
      200,
      [
        "data": [
          "id": UUID().uuidString, "title": "T0", "comment": "C0", "captions": [""], "revision": "4",
          "images": [["index": 1, "path": "/api/v1/sessions/x/images/1"]],
        ]
      ]
    )
  }
  await pass()
  assert(
    patched == 1 && lib.pendingCount == 1 && lib.parkedItems.isEmpty && lib.lastError?.contains("ani odložit") == true
      && lib.lastError?.contains("zůstala odložená") == false, "unparked edit: \(lib.lastError ?? "")")
  // Backoff: the very next pass does not send the edit again.
  clock = clock.addingTimeInterval(5)
  await lib.sync()
  assert(patched == 1, "unparked edit backs off")
  try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: conflicts.path)
  await pass()
  assert(
    patched == 2 && lib.pendingCount == 0 && lib.parkedItems.count == 1
      && lib.lastError?.contains("zůstala odložená") == true, "edit parks once the folder is writable")
  print(
    "PASS: an edit whose parked copy cannot be written stays queued with a backoff and a message that does not claim it was parked"
  )
}

/// Findings from the phase 4 Codex review: attachment identity match, a new identity at the same position, reverting text during a PATCH,
/// a stale merge and removal backoff per account.
@MainActor func outboxReviewTests() async throws {
  let language = AppLanguage.override
  AppLanguage.override = "cs"
  defer { AppLanguage.override = language }
  let root = fm.temporaryDirectory.appendingPathComponent("sn-outbox-review-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let restore = ReviewStub.install()
  defer { restore() }
  let vault = CloudMemoryVault()
  vault.value = cloudFixtureConnection()
  let c = vault.value!
  let owner = c.ownerID!
  var clock = Date(timeIntervalSince1970: 1_800_000_000)
  let queue = root.appendingPathComponent("queue")
  let lib = CloudLibrary(
    queue: queue, vault: vault, endpoint: CloudEndpoint(c.endpoint)!, now: { clock },
    recycle: { try fm.removeItem(at: $0) })
  func pass() async {
    clock = clock.addingTimeInterval(4000)
    await lib.sync()
  }
  typealias Fields = CloudLibrary.CloudEdit.Fields
  let base = root.appendingPathComponent("cloud").path
  func record(_ id: UUID, _ files: [String: String]) {
    SessionIndex.shared.put(
      SessionRecord(
        id: id.uuidString.lowercased(), file: base + "/S/S.md", start: 0, length: 0, hash: "", heading: "",
        title: "Relace", comment: "", template: "", images: ["1.png", "2.png"], notes: [:], combined: false, footer: "",
        files: files, seen: 0, base: base))
  }
  func image(_ session: UUID, _ index: Int, _ attachments: [(String, String)]) -> [String: Any] {
    [
      "index": index, "path": "/api/v1/sessions/\(session.uuidString.lowercased())/images/\(index)",
      "attachments": attachments.map { ["kind": $0.0, "bytes": 1, "sha256": $0.1, "path": "/x"] },
    ]
  }
  func detail(_ session: UUID, _ images: [[String: Any]]) -> [String: Any] {
    [
      "data": [
        "id": session.uuidString, "title": "Relace", "comment": "", "template": "", "captions": images.map { _ in "" },
        "images": images,
      ]
    ]
  }
  var draft = Draft(images: ["a.png", "b.png"], comment: "", title: "Relace")
  draft.previous = PreviousSessionTarget(
    path: "", start: 0, length: 0, original: "", fingerprint: "", imported: ["a.png": "1.png", "b.png": "2.png"])
  draft.removedContexts = ["2.png"]
  let removals = queue.appendingPathComponent(".attachment-removals")

  // 1. The same HAR on two screenshots: the screenshot whose context also matches wins, not the first one with a matching HAR.
  let s1 = UUID()
  let har = "h-shared"
  let ctx = "c-two"
  record(s1, ["assets/2.context.json": ctx, "assets/2.har": har])
  try lib.enqueueAttachmentRemoval(draft, sessionID: s1)
  var deletes: [String] = []
  ReviewStub.handler = { method, path, _ in
    if path == "/api/v1/me" { return (200, ["data": ["id": owner.uuidString]]) }
    if method == "DELETE" {
      deletes.append(path)
      return (200, ["data": ["deleted": 1]])
    }
    return (200, detail(s1, [image(s1, 1, [("har", har)]), image(s1, 2, [("context", ctx), ("har", har)])]))
  }
  await pass()
  assert(
    deletes.count == 3 && deletes.allSatisfy { $0.contains("/attachments/2/") } && lib.pendingCount == 0
      && deletes.contains { $0.hasSuffix("/attachments/2/elements") },
    "best attachment match wins, the element sidecar goes with the context: \(deletes)")
  print(
    "PASS: an attachment removal picks the image matching the most attachment hashes, not the first image sharing a HAR hash"
  )

  // 2. A new identity at the same position queued during sending stays in the queue and is sent next time.
  let s2 = UUID()
  record(s2, ["assets/2.context.json": "c-old"])
  try lib.enqueueAttachmentRemoval(draft, sessionID: s2)
  var queuedDuring = false
  deletes = []
  ReviewStub.handler = { method, path, _ in
    if path == "/api/v1/me" { return (200, ["data": ["id": owner.uuidString]]) }
    if method == "DELETE" {
      deletes.append(path)
      if !queuedDuring {
        queuedDuring = true
        record(s2, ["assets/2.context.json": "c-new"])
        try! lib.enqueueAttachmentRemoval(draft, sessionID: s2)
      }
      return (200, ["data": ["deleted": 1]])
    }
    return (200, detail(s2, [image(s2, 1, [("context", "c-new")]), image(s2, 2, [("context", "c-old")])]))
  }
  await pass()
  assert(
    deletes.count == 3 && deletes.allSatisfy { $0.contains("/attachments/2/") } && lib.pendingCount == 1,
    "new identity at the same index stays queued: \(deletes)")
  deletes = []
  await pass()
  assert(
    deletes.count == 3 && deletes.allSatisfy { $0.contains("/attachments/1/") } && lib.pendingCount == 0,
    "new identity sent next: \(deletes)")
  print(
    "PASS: a removal queued for a different attachment at the same position while another is being sent stays queued and is sent next"
  )

  // 3. The removal backoff belongs to the account: a 409 in one account does not delay the removal of the same team session in another.
  let s3 = UUID()
  record(s3, ["assets/2.context.json": "c-team"])
  try lib.enqueueAttachmentRemoval(draft, sessionID: s3)
  var current = owner
  deletes = []
  ReviewStub.handler = { method, path, _ in
    if path == "/api/v1/me" { return (200, ["data": ["id": current.uuidString]]) }
    if method == "DELETE" {
      deletes.append(path)
      return current == owner
        ? (409, ["error": ["code": "job_conflict", "message": "Souběh."]]) : (200, ["data": ["deleted": 1]])
    }
    return (200, detail(s3, [image(s3, 1, []), image(s3, 2, [("context", "c-team")])]))
  }
  clock = clock.addingTimeInterval(4000)
  await lib.sync()
  assert(deletes.count == 1 && lib.pendingCount == 1, "first account backs off: \(deletes)")
  // A second account over the same queue (shared backoff file): its removal of the same session does not wait for the first account's backoff.
  let otherVault = CloudMemoryVault()
  otherVault.value = cloudFixtureConnection()
  current = otherVault.value!.ownerID!
  let otherLib = CloudLibrary(
    queue: queue, vault: otherVault, endpoint: CloudEndpoint(c.endpoint)!, now: { clock },
    recycle: { try fm.removeItem(at: $0) })
  try otherLib.enqueueAttachmentRemoval(draft, sessionID: s3)
  deletes = []
  clock = clock.addingTimeInterval(5)
  await otherLib.sync()
  assert(
    deletes.count == 3
      && ((try? fm.contentsOfDirectory(atPath: removals.path)) ?? []).filter {
        $0.hasPrefix(s3.uuidString.lowercased())
      }.count == 1, "other account not deferred: \(deletes)")
  current = owner
  for file in (try? fm.contentsOfDirectory(at: removals, includingPropertiesForKeys: nil)) ?? [] {
    try? fm.removeItem(at: file)
  }
  print(
    "PASS: the attachment removal backoff belongs to the account: a 409 in one account does not defer the same team session in another"
  )

  // 4. Reverting text during a PATCH (T0 → T1 is being sent, the user saves T0 again): the revert is sent, the server does not end up with T1.
  let shots = root.appendingPathComponent("shots")
  try fm.createDirectory(at: shots, withIntermediateDirectories: true)
  let png = cloudFixturePNG(0.6)
  try png.write(to: shots.appendingPathComponent("old.png"))
  let shas = [sessionFingerprint(png)]
  let t0 = Fields(title: "T0", comment: "C0", captions: [""])
  let t1 = Fields(title: "T1", comment: "C0", captions: [""])
  let s4 = UUID()
  var server =
    [
      "id": UUID().uuidString, "title": "T0", "comment": "C0", "captions": [""], "revision": "4",
      "images": [["index": 1, "path": "/api/v1/sessions/x/images/1"]],
    ] as [String: Any]
  var patches = 0
  var inFlight: (() -> Void)? = nil
  ReviewStub.handler = { method, path, body in
    if path == "/api/v1/me" { return (200, ["data": ["id": owner.uuidString]]) }
    if method == "PATCH" {
      let sent = json(body)
      patches += 1
      guard sent["revision"] as? String == server["revision"] as? String else {
        return (409, ["error": ["code": "session_changed", "message": "Změněno."]])
      }
      for key in ["title", "comment", "captions"] { server[key] = sent[key] }
      server["revision"] = String(Int(server["revision"] as! String)! + 1)
      inFlight?()
      inFlight = nil
    }
    return (200, ["data": server])
  }
  try lib.enqueueEdit(
    Draft(images: ["old.png"], comment: "C0", title: "T1"), root: shots, sessionID: s4, base: shas, original: t0,
    revision: "4")
  // The reopened session shows the pending T1 (draftBase) and the user reverts to T0.
  inFlight = {
    try! lib.enqueueEdit(
      Draft(images: ["old.png"], comment: "C0", title: "T0"), root: shots, sessionID: s4, base: shas, original: t0,
      revision: "4", draftBase: t1)
  }
  await pass()
  assert(patches == 1 && server["title"] as? String == "T1" && lib.pendingCount == 1, "undo during PATCH stays queued")
  await pass()
  assert(patches == 2 && server["title"] as? String == "T0" && lib.pendingCount == 0, "undo sent: \(server)")
  print(
    "PASS: undoing a text edit while its PATCH is in flight is sent afterwards, so the server does not keep the undone text"
  )

  // 5. Stale merge: a newer save during the load for the merge resolves the conflict; nothing is parked and the local file is not overwritten.
  let s5 = UUID()
  let editFile = queue.appendingPathComponent(".edits/" + s5.uuidString.lowercased() + ".json")
  var conflicts: [CloudLibrary.CloudEdit.Fields] = []
  lib.onEditConflict = { conflicts.append($1) }
  server = [
    "id": s5.uuidString, "title": "T2", "comment": "C0", "captions": [""], "revision": "5",
    "images": [["index": 1, "path": "/api/v1/sessions/x/images/1"]],
  ]
  patches = 0
  var onGet: (() -> Void)? = nil
  ReviewStub.handler = { method, path, body in
    if path == "/api/v1/me" { return (200, ["data": ["id": owner.uuidString]]) }
    if method == "PATCH" {
      let sent = json(body)
      patches += 1
      guard sent["revision"] as? String == server["revision"] as? String else {
        return (409, ["error": ["code": "session_changed", "message": "Změněno."]])
      }
      for key in ["title", "comment", "captions"] { server[key] = sent[key] }
      server["revision"] = String(Int(server["revision"] as! String)! + 1)
    } else {
      onGet?()
      onGet = nil
    }
    return (200, ["data": server])
  }
  try lib.enqueueEdit(
    Draft(images: ["old.png"], comment: "C0", title: "T1"), root: shots, sessionID: s5, base: shas, original: t0,
    revision: "4")
  // During the load the user takes over the cloud title T2 and changes the comment (higher generation, like enqueueEdit).
  onGet = {
    var newer = json(try! Data(contentsOf: editFile))
    newer["fields"] = ["title": "T2", "comment": "C3", "captions": [""]]
    newer["generation"] = ((newer["generation"] as? Int) ?? 1) + 1
    try! JSONSerialization.data(withJSONObject: newer).write(to: editFile)
  }
  await pass()
  await pass()
  assert(
    conflicts.isEmpty && lib.parkedItems.isEmpty && server["title"] as? String == "T2"
      && server["comment"] as? String == "C3" && lib.pendingCount == 0,
    "stale merge: \(server) \(conflicts) \(lib.parkedItems.count)")
  lib.onEditConflict = nil
  print(
    "PASS: a newer save during the merge read is sent on its own; the stale merge neither parks it nor writes older text to the local file"
  )
}
