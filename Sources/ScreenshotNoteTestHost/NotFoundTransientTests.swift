import AppKit

@testable import ScreenshotNoteKit

/// Server for 404s without the API envelope: move, trash and the context attachment go through the real transport with a stub;
/// the session detail can return a bare 404 (undecided session) and not_found without a reason (deleted).
@MainActor final class NotFoundFixture {
  enum Reply: String, CaseIterable { case bare, html, notFound }
  let c = cloudFixtureConnection(), folderID = UUID(), archive = UUID(), root: URL, png = cloudFixturePNG(0.6)
  let ids: [UUID], bundle = Data(#"{"format":"screenshot-note-context","version":1}"#.utf8)
  var failing: [String: Reply] = [:], states: [UUID: String] = [:], subfolders: [UUID: UUID] = [:],
    locations: [UUID: Int] = [:]
  var titles: [UUID: String] = [:], stamps: [UUID: String] = [:], kinds = ["context"]
  var moves = 0, trashes = 0, lostTrash = false, trashListFails = false, trashFailure: CloudFailure? = nil,
    trashDelay: Double = 0, detailHits: [UUID] = [], clock = Date(timeIntervalSince1970: 1_800_000_000)
  var store: CloudFolders!
  init(_ root: URL, count: Int = 3) throws {
    self.root = root
    ids = (0..<count).map { _ in UUID() }
    for id in ids { states[id] = "active" }
    store = CloudFolders(
      file: root.appendingPathComponent("folders.json"), connection: { [unowned self] in self.c }, localTopics: { [] },
      request: { [unowned self] _, path, _, _ in
        if path == "/api/v1/me" { return try cloudFixtureMe(self.c.ownerID!) }
        if path.contains("/images/") { return self.png }
        if path.contains("/attachments/") {
          if let kind = self.failing["attachment"] { try await self.reply(kind, path, method: "GET") }
          return self.bundle
        }
        let data: Any
        if path == "/api/v1/folders" {
          data = [
            "data": [
              [
                "id": self.folderID.uuidString, "name": "Chyby", "revision": "1", "combined": false,
                "combined_file": "All.md", "subfolders_revision": "1",
                "subfolders": [
                  [
                    "id": self.archive.uuidString, "folder_id": self.folderID.uuidString, "parent_id": NSNull(),
                    "name": "Archiv", "revision": "1",
                  ]
                ],
              ]
            ]
          ]
        } else if path.contains("?") {
          if path.contains("state=trashed"), self.trashListFails { throw CloudFailure("503", status: 503) }
          let wanted = path.contains("state=trashed") ? "trashed" : "active"
          data = [
            "data": self.ids.filter { self.states[$0] == wanted }.map { self.item($0, trashed: wanted == "trashed") },
            "pagination": ["has_more": false],
          ]
        } else {
          let id = self.ids.first { path.contains($0.uuidString.lowercased()) }!
          let n = self.ids.firstIndex(of: id)!
          self.detailHits.append(id)
          if self.states[id] == "bare" { throw CloudFailure("404", status: 404) }
          if self.states[id] == "purged" { throw CloudFailure("404", status: 404, code: .notFound) }
          let p = "/api/v1/sessions/" + id.uuidString.lowercased()
          let attachments: [[String: Any]] =
            n == 0
            ? self.kinds.map {
              [
                "kind": $0, "bytes": self.bundle.count, "sha256": sessionFingerprint(self.bundle),
                "path": p + "/attachments/1/" + $0,
              ]
            } : []
          var detail = self.item(id, trashed: self.states[id] == "trashed")
          detail.merge([
            "title": self.titles[id] ?? "Relace \(n)", "comment": "Text", "template": defaultMarkdownTemplate,
            "captions": [""],
            "created_at": "2026-01-0\(n%9+1)T10:\(String(format:"%02d",n%60)):00Z",
            "images": [["index": 1, "path": p + "/images/1", "attachments": attachments]],
          ]) { $1 }
          data = ["data": detail]
        }
        return try JSONSerialization.data(withJSONObject: data)
      },
      send: { [unowned self] _, path, method, _, body in
        let id = self.ids.first { path.contains($0.uuidString.lowercased()) }!
        if path.hasSuffix("/move") {
          self.moves += 1
          if let kind = self.failing["move"] { try await self.reply(kind, path, method: method) }
          self.subfolders[id] = (json(body)["subfolder_id"] as? String).flatMap(UUID.init(uuidString:))
          self.locations[id, default: 1] += 1
          return try JSONSerialization.data(withJSONObject: [
            "data": [
              "id": id.uuidString, "folder_id": self.folderID.uuidString,
              "subfolder_id": self.subfolders[id].map { $0.uuidString as Any } ?? NSNull(),
              "location_revision": String(self.locations[id, default: 1]), "revision": "1",
            ]
          ])
        }
        if path.hasSuffix("/trash"), let failure = self.trashFailure {
          self.trashes += 1
          self.clock = self.clock.addingTimeInterval(self.trashDelay)
          throw failure
        }
        if path.hasSuffix("/trash"), self.lostTrash {
          self.trashes += 1
          self.states[id] = "trashed"
          throw CloudFailure("503", status: 503)
        }
        if path.hasSuffix("/trash") {
          self.trashes += 1
          if let kind = self.failing["trash"] { try await self.reply(kind, path, method: method) }
          self.states[id] = "trashed"
        } else {
          self.states[id] = "active"
        }
        return try JSONSerialization.data(withJSONObject: ["data": ["id": id.uuidString]])
      }, now: { [unowned self] in self.clock }, pending: { _ in false }, recycle: { try fm.removeItem(at: $0) })
  }
  private func item(_ id: UUID, trashed: Bool) -> [String: Any] {
    [
      "id": id.uuidString, "updated_at": stamps[id] ?? "t1", "trashed_at": trashed ? "2026-01-01T00:00:00Z" : NSNull(),
      "subfolder_id": subfolders[id].map { $0.uuidString as Any } ?? NSNull(),
      "location_revision": String(locations[id, default: 1]),
    ]
  }
  /// A 404 response of the given shape via CloudTransport (ReviewStub must be installed).
  private func reply(_ kind: Reply, _ path: String, method: String) async throws {
    ReviewStub.handler = { _, _, _ in
      switch kind {
      case .bare: return (404, Data())
      case .html: return (404, Data("<!DOCTYPE html><title>404: This page could not be found.</title>".utf8))
      case .notFound: return (404, ["error": ["code": "not_found", "message": "Not found."]])
      }
    }
    _ = try await CloudTransport.shared.request(
      CloudEndpoint("https://fixture.invalid")!, path, method: method, token: c.token, limit: CloudTransport.jsonLimit)
    throw CloudFailure.invalid
  }
  var target: URL { root.appendingPathComponent("cloud") }
  var base: URL { try! Topics.checkedDestination(target.path) }
  func record(_ id: UUID) -> SessionRecord? { SessionIndex.shared.cloud(id, base: base) }
  func file(_ id: UUID) -> URL { URL(fileURLWithPath: record(id)!.file) }
  func hasContext(_ id: UUID) -> Bool { record(id)?.files.keys.contains { $0.hasSuffix(".context.json") } == true }
  func start() async throws {
    await store.refresh(c)
    try store.setFolder(store.topics[0], path: target.path)
    await store.refresh(c)
  }
  func scan(after seconds: Double = 20) async {
    clock = clock.addingTimeInterval(seconds)
    await store.refresh(c)
  }
}

/// Bare and HTML 404s are transient (retried), only a 404 from the API is final; the limit of 20 detail checks rotates.
@MainActor func notFoundTransientTests() async throws {
  let language = AppLanguage.override
  AppLanguage.override = "cs"
  defer { AppLanguage.override = language }
  let root = fm.temporaryDirectory.appendingPathComponent("sn-not-found-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  defer { SessionIndex.shared = previousIndex }
  let restore = ReviewStub.install()
  defer { restore() }
  for kind in NotFoundFixture.Reply.allCases {
    let dir = root.appendingPathComponent(kind.rawValue)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    SessionIndex.shared = SessionIndex(file: dir.appendingPathComponent("index.json"))
    let f = try NotFoundFixture(dir)
    let final = kind == .notFound
    let s0 = f.ids[0]
    let s1 = f.ids[1]
    let s2 = f.ids[2]
    // Context attachment: a verified 404 skips the attachment, a bare one postpones the session download and the next pass downloads it.
    f.failing["attachment"] = kind
    try await f.start()
    assert(!f.hasContext(s0), kind.rawValue)
    assert(final ? f.record(s0) != nil && f.store.lastError == nil : f.record(s0) == nil, kind.rawValue)
    f.failing["attachment"] = nil
    await f.scan()
    assert(f.hasContext(s0) != final && f.record(s0) != nil && f.store.lastError == nil, kind.rawValue)
    // Move in Finder: a verified 404 puts the session back, a bare one leaves it and repeats the move.
    let archiveDir = f.target.appendingPathComponent("Archiv", isDirectory: true)
    try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)
    f.failing["move"] = kind
    try fm.moveItem(at: f.file(s1), to: archiveDir.appendingPathComponent(f.file(s1).lastPathComponent))
    await f.scan()
    let movedBack = f.store.notices.contains { $0.contains("nešlo v cloudu přesunout") }
    assert(
      f.moves == 1 && movedBack == final
        && f.file(s1).deletingLastPathComponent().lastPathComponent == (final ? "cloud" : "Archiv")
        && f.subfolders[s1] == nil, kind.rawValue)
    f.failing["move"] = nil
    await f.scan()
    assert(
      f.moves == (final ? 1 : 2) && (f.subfolders[s1] == f.archive) == (!final)
        && fm.fileExists(atPath: f.file(s1).path), kind.rawValue)
    // Move to .trash: a verified 404 drops the record, a bare one keeps it (the session stays active in the cloud).
    let trash = f.target.appendingPathComponent(".trash")
    try fm.createDirectory(at: trash, withIntermediateDirectories: true)
    let s2File = f.file(s2)
    let s2Trashed = trash.appendingPathComponent(s2File.lastPathComponent)
    f.failing["trash"] = kind
    try fm.moveItem(at: s2File, to: s2Trashed)
    await f.scan(after: 5)
    assert(
      f.trashes == 1 && f.states[s2] == "active" && (f.record(s2) == nil) == final
        && (final || f.record(s2)?.trashed != true), kind.rawValue)
    if !final {
      // A session active in the cloud is not downloaded back into the root: it stays in .trash and the next pass sends the trash again.
      assert(
        !fm.fileExists(atPath: s2File.path) && fm.fileExists(atPath: s2Trashed.path)
          && f.record(s2)?.trashPending != nil, kind.rawValue)
      f.failing["trash"] = nil
      await f.scan()
      assert(
        f.trashes == 2 && f.states[s2] == "trashed" && f.record(s2)?.trashed == true
          && f.record(s2)?.trashPending == nil && !fm.fileExists(atPath: s2File.path)
          && f.record(s2)?.file.contains("/.trash/") == true && fm.fileExists(atPath: s2Trashed.path), kind.rawValue)
    }
  }
  print(
    "PASS: bare and HTML 404 on context attachment download, session move and trash are transient; only the API not_found is final"
  )
  // The trash went through but the response was lost: the trash listing confirms it and the index takes over the copy in .trash (no further POST and no second copy).
  let lostDir = root.appendingPathComponent("lost")
  try fm.createDirectory(at: lostDir, withIntermediateDirectories: true)
  SessionIndex.shared = SessionIndex(file: lostDir.appendingPathComponent("index.json"))
  let l = try NotFoundFixture(lostDir)
  try await l.start()
  let lost = l.ids[2]
  let lostFile = l.file(lost)
  let lostTrash = l.target.appendingPathComponent(".trash")
  try fm.createDirectory(at: lostTrash, withIntermediateDirectories: true)
  l.lostTrash = true
  try fm.moveItem(at: lostFile, to: lostTrash.appendingPathComponent(lostFile.lastPathComponent))
  await l.scan(after: 5)
  assert(
    l.trashes == 1 && l.states[lost] == "trashed"
      && l.record(lost)?.trashPending?.hasSuffix("/.trash/" + lostFile.lastPathComponent) == true
      && !fm.fileExists(atPath: lostFile.path), "lost trash response")
  // The trash listing fails to load: the wait is not cancelled, the takeover waits for the next pass.
  l.lostTrash = false
  l.trashListFails = true
  await l.scan()
  assert(l.record(lost)?.trashPending != nil, "failed trash list keeps the pending trash")
  l.trashListFails = false
  await l.scan()
  assert(
    l.trashes == 1 && l.record(lost)?.trashed == true && l.record(lost)?.trashPending == nil
      && l.record(lost)?.file.hasSuffix("/.trash/" + lostFile.lastPathComponent) == true
      && !fm.fileExists(atPath: lostFile.path), "lost trash adopted")
  assert(
    ((try? fm.contentsOfDirectory(atPath: lostTrash.path)) ?? []).filter { $0.hasSuffix(".md") }.count == 1,
    "no second copy in .trash")
  // A device without write permission (403 device_forbidden): retrying does not help, the session is downloaded back as before and does not wait in .trash.
  let denied = l.ids[1]
  let deniedFile = l.file(denied)
  l.trashFailure = CloudFailure("403", status: 403, code: .deviceForbidden)
  try fm.moveItem(at: deniedFile, to: lostTrash.appendingPathComponent(deniedFile.lastPathComponent))
  await l.scan(after: 5)
  assert(
    l.trashes == 2 && l.record(denied)?.trashPending == nil && l.record(denied)?.trashed != true
      && fm.fileExists(atPath: l.file(denied).path) && !l.file(denied).path.contains("/.trash/"),
    "device_forbidden downloads back")
  // A transient error and then a permanent one: the pending trash gives up and the session is downloaded back (it does not get stuck in .trash).
  let stuck = l.ids[0]
  let stuckFile = l.file(stuck)
  l.trashFailure = CloudFailure("503", status: 503)
  try fm.moveItem(at: stuckFile, to: lostTrash.appendingPathComponent(stuckFile.lastPathComponent))
  await l.scan(after: 5)
  assert(
    l.record(stuck)?.trashPending != nil && !fm.fileExists(atPath: stuckFile.path), "transient trash failure waits")
  // A pending trash is not sent again during the backoff (15 s, then doubled); a permanent 5xx therefore does not call POST on every pass.
  let trashesBefore = l.trashes
  await l.scan(after: 5)
  await l.scan(after: 5)
  assert(l.trashes == trashesBefore && l.record(stuck)?.trashPending != nil, "pending trash backs off")
  await l.scan(after: 10)
  assert(l.trashes == trashesBefore + 1, "pending trash retried after the backoff")
  await l.scan(after: 20)
  assert(l.trashes == trashesBefore + 1, "second backoff is longer")
  l.trashFailure = CloudFailure("400", status: 400, code: .invalidParameters)
  await l.scan()
  assert(
    l.record(stuck)?.trashPending == nil && l.record(stuck)?.trashed != true
      && fm.fileExists(atPath: l.file(stuck).path) && !l.file(stuck).path.contains("/.trash/"),
    "permanent failure after a transient one downloads back")
  // A slow error (the POST took 20 s): the backoff is measured from when the error arrived, not from the start of the pass.
  let slowFile = l.file(stuck)
  l.trashFailure = CloudFailure("503", status: 503)
  l.trashDelay = 20
  try fm.moveItem(at: slowFile, to: lostTrash.appendingPathComponent(slowFile.lastPathComponent))
  await l.scan(after: 5)
  let slowBefore = l.trashes
  l.trashDelay = 0
  await l.scan(after: 5)
  assert(
    l.record(stuck)?.trashPending != nil && l.trashes == slowBefore, "backoff starts when the slow failure arrives")
  l.trashFailure = nil
  print(
    "PASS: a session moved to .trash stays there when the web trash fails transiently, a later pass sends it again after a backoff, and a lost response is adopted from the trash list"
  )
  // Limit of 20 checks per pass: undecided sessions go to the end; a deleted one outside the first 20 is handled in the next pass.
  let dir = root.appendingPathComponent("rotation")
  try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  SessionIndex.shared = SessionIndex(file: dir.appendingPathComponent("index.json"))
  let r = try NotFoundFixture(dir, count: 26)
  try await r.start()
  assert(r.store.lastError == nil && r.ids.allSatisfy { r.record($0) != nil })
  for id in r.ids { r.states[id] = "bare" }
  r.detailHits = []
  await r.scan()
  let pass1 = r.detailHits
  let first = Set(pass1)
  let waiting = r.ids.filter { !first.contains($0) }
  assert(
    r.detailHits.count == 20 && first.count == 20 && waiting.count == 6 && r.ids.allSatisfy { r.record($0) != nil })
  r.states[waiting.last!] = "purged"
  r.detailHits = []
  await r.scan()
  // First the 6 not checked yet, then the longest unchecked ones in the order from the previous pass.
  assert(
    Set(r.detailHits.prefix(6)) == Set(waiting) && Array(r.detailHits[6..<20]) == Array(pass1.prefix(14)), "rotation")
  // A deleted session from the root goes to .trash; undecided ones stay in place.
  assert(
    r.record(waiting.last!)?.trashed == true && r.record(waiting.last!)?.file.contains("/.trash/") == true,
    "deleted session not handled")
  assert(
    r.ids.filter { $0 != waiting.last! }.allSatisfy { r.record($0) != nil && r.record($0)?.trashed != true },
    "undecided session changed")
  // The third pass starts with the remaining 6 from the first.
  r.detailHits = []
  await r.scan()
  assert(Array(r.detailHits.prefix(6)) == Array(pass1.suffix(6)), "oldest first")
  print(
    "PASS: orphan detail checks rotate: 20 undecided sessions do not block the rest, a deleted one is handled on the next pass"
  )
}

/// Queue of attachment removals and text edits: only a verified 404 from the API is final; bare and HTML 404s and 405 are retried,
/// 409 (trash, race) waits in the queue, 400 and 403 park the removal in Set Aside. Nothing is dropped silently.
@MainActor func outboxNotFoundTests() async throws {
  let language = AppLanguage.override
  AppLanguage.override = "cs"
  defer { AppLanguage.override = language }
  let root = fm.temporaryDirectory.appendingPathComponent("sn-outbox-404-" + UUID().uuidString)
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
  let lib = CloudLibrary(
    queue: root.appendingPathComponent("queue"), vault: vault, endpoint: CloudEndpoint(c.endpoint)!, now: { clock },
    recycle: { try fm.removeItem(at: $0) })
  let bare = (404, Data()) as (Int, Any)
  let html = (404, Data("<!DOCTYPE html><title>404: This page could not be found.</title>".utf8)) as (Int, Any)
  let notFound = (404, ["error": ["code": "not_found", "message": "Not found."]]) as (Int, Any)
  let ok = (200, ["data": ["deleted": 1]]) as (Int, Any)
  func failure(_ status: Int, _ code: String) -> (Int, Any) {
    (status, ["error": ["code": code, "message": "Odmítnuto."]])
  }
  var deleteReply = ok
  var patchReply = ok
  var tagReply = ok
  var deletes = 0
  var patches = 0
  var tagPatches = 0
  var server =
    [
      "id": UUID().uuidString, "title": "T0", "comment": "C0", "captions": [""], "revision": "4",
      "images": [["index": 1, "path": "/api/v1/sessions/x/images/1"]],
    ] as [String: Any]
  ReviewStub.handler = { method, path, body in
    if path == "/api/v1/me" { return (200, ["data": ["id": owner.uuidString]]) }
    if method == "DELETE" {
      deletes += 1
      return deleteReply
    }
    if method == "PATCH", path.hasSuffix("/tags") {
      tagPatches += 1
      return tagReply
    }
    if method == "PATCH" {
      patches += 1
      if (patchReply.1 as? [String: Any])?["data"] == nil { return patchReply }
      let sent = json(body)
      for key in ["title", "comment", "captions"] { server[key] = sent[key] }
      server["revision"] = String(Int(server["revision"] as! String)! + 1)
    }
    return (200, ["data": server])
  }
  let removals = root.appendingPathComponent("queue/.attachment-removals")
  func enqueue(_ id: UUID, _ indices: [Int] = [1]) throws -> URL {
    try fm.createDirectory(at: removals, withIntermediateDirectories: true)
    let file = removals.appendingPathComponent(id.uuidString.lowercased() + ".json")
    try JSONSerialization.data(withJSONObject: [
      "endpoint": c.endpoint, "ownerID": owner.uuidString, "sessionID": id.uuidString, "indices": indices,
    ]).write(to: file)
    return file
  }
  func indices(_ file: URL) -> [Int]? { (try? Data(contentsOf: file)).flatMap { json($0)["indices"] as? [Int] } }
  func pass() async {
    clock = clock.addingTimeInterval(4000)
    await lib.sync()
  }

  // Bare and HTML 404 (proxy, deployment): the removal stays in the queue and passes once the API is back.
  for (name, reply) in [("bare", bare), ("html", html)] {
    let file = try enqueue(UUID())
    deleteReply = reply
    deletes = 0
    await pass()
    assert(deletes == 1 && fm.fileExists(atPath: file.path) && lib.parkedItems.isEmpty, name)
    // Not sent again before the backoff ends.
    deleteReply = ok
    clock = clock.addingTimeInterval(5)
    await lib.sync()
    assert(deletes == 1, name)
    await pass()
    assert(deletes == 4 && !fm.fileExists(atPath: file.path) && lib.parkedItems.isEmpty, name)
  }
  // An index added to the queue during sending stays in the queue and is sent next time.
  let growing = UUID()
  let growFile = try enqueue(growing)
  var grew = false
  let grown = try JSONSerialization.data(withJSONObject: [
    "endpoint": c.endpoint, "ownerID": owner.uuidString, "sessionID": growing.uuidString, "indices": [1, 2],
  ])
  let plainHandler = ReviewStub.handler
  ReviewStub.handler = { method, path, body in
    if method == "DELETE", !grew {
      grew = true
      try? grown.write(to: growFile)
    }
    return plainHandler(method, path, body)
  }
  deleteReply = ok
  deletes = 0
  await pass()
  ReviewStub.handler = plainHandler
  assert(deletes == 3 && indices(growFile) == [2], "index added in flight stays queued")
  await pass()
  assert(deletes == 6 && !fm.fileExists(atPath: growFile.path), "index added in flight sent next")
  // A verified 404 from the API: neither the attachment nor the session is on the server, the removal is done.
  let gone = try enqueue(UUID())
  deleteReply = notFound
  deletes = 0
  await pass()
  assert(
    deletes == 3 && !fm.fileExists(atPath: gone.path) && lib.parkedItems.isEmpty && lib.lastError == nil, "not_found")
  // A session in the trash and an upload race: the removal waits in the queue, is not parked, and passes after the restore.
  for code in ["session_trashed", "job_conflict"] {
    let file = try enqueue(UUID())
    deleteReply = failure(409, code)
    for _ in 0..<4 { await pass() }
    assert(fm.fileExists(atPath: file.path) && lib.parkedItems.isEmpty, code)
    deleteReply = ok
    await pass()
    assert(!fm.fileExists(atPath: file.path) && lib.parkedItems.isEmpty, code)
  }
  // Another member's team session: the removal is parked with a reason; Try Again puts it back in the queue.
  let team = UUID()
  let teamFile = try enqueue(team)
  deleteReply = failure(403, "role_forbidden")
  deletes = 0
  await pass()
  assert(deletes == 1 && !fm.fileExists(atPath: teamFile.path) && lib.parkedItems.count == 1, "role_forbidden parks")
  var parked = lib.parkedItems[0]
  assert(
    parked.kind == .removal && parked.sessionID == team && parked.retryable
      && parked.reason?.contains("autor nebo správce") == true && lib.lastError == parked.reason, "parked removal")
  do {
    _ = try lib.saveParkedLocally(parked, to: root)
    assertionFailure("removal saved locally")
  } catch {}
  // Stop syncing also drops the folder's parked removal.
  assert(lib.folderRemovals(sessions: [team]) == [parked.url], "stop sync drops the parked removal")
  // A folder whose sync has stopped: Try Again does not drop the removal, it stays parked.
  lib.isStopped = { _, id in id == team }
  do {
    try lib.retryParked(parked)
    assertionFailure("retry of a stopped folder")
  } catch {}
  assert(lib.parkedItems.count == 1 && !fm.fileExists(atPath: teamFile.path), "stopped retry keeps the parked removal")
  lib.isStopped = nil
  // Another account's pending removal of the same session is not overwritten and does not block Try Again: our own goes to our account's file.
  let foreignOwner = UUID()
  try JSONSerialization.data(withJSONObject: [
    "endpoint": c.endpoint, "ownerID": foreignOwner.uuidString, "sessionID": team.uuidString, "indices": [2],
  ]).write(to: teamFile)
  try lib.retryParked(parked)
  let ownFile = removals.appendingPathComponent(
    (try fm.contentsOfDirectory(atPath: removals.path)).first { $0.hasPrefix(team.uuidString.lowercased() + "-") }
      ?? "missing")
  assert(
    indices(teamFile) == [2] && indices(ownFile) == [1] && lib.parkedItems.isEmpty,
    "foreign removal kept, own one queued")
  try fm.removeItem(at: teamFile)
  await pass()
  assert(lib.parkedItems.count == 1 && !fm.fileExists(atPath: ownFile.path), "own removal parks again")
  parked = lib.parkedItems[0]
  // Try Again merges indexes with a pending removal of the same session (also from an older file named only by the session).
  _ = try enqueue(team, [3])
  try lib.retryParked(parked)
  assert(
    indices(ownFile) == [1, 3] && !fm.fileExists(atPath: teamFile.path) && lib.parkedItems.isEmpty,
    "retry merges the removal")
  deleteReply = ok
  await pass()
  assert(!fm.fileExists(atPath: ownFile.path) && lib.parkedItems.isEmpty, "retried removal sent")
  // An invalid request and a device without permission: parked; Discard removes them.
  for (status, code) in [(400, "invalid_parameters"), (403, "device_forbidden")] {
    let file = try enqueue(UUID())
    deleteReply = failure(status, code)
    await pass()
    assert(
      !fm.fileExists(atPath: file.path) && lib.parkedItems.count == 1 && lib.parkedItems[0].kind == .removal
        && lib.parkedItems[0].reason?.contains("Server odmítl odebrat kontext stránky") == true, code)
    try lib.discardParked(lib.parkedItems[0])
    assert(lib.parkedItems.isEmpty, code)
  }
  deleteReply = ok
  print(
    "PASS: attachment removals finish only on the API not_found; bare and HTML 404 and 409 retry after backoff, 400 and 403 park with Retry and Discard, indices queued in flight stay"
  )

  // Text edit: 405 and a bare 404 are transient, only a verified 404 parks.
  let shots = root.appendingPathComponent("shots")
  try fm.createDirectory(at: shots, withIntermediateDirectories: true)
  let png = cloudFixturePNG(0.6)
  try png.write(to: shots.appendingPathComponent("old.png"))
  typealias Fields = CloudLibrary.CloudEdit.Fields
  let edit = UUID()
  let shas = [sessionFingerprint(png)]
  try lib.enqueueEdit(
    Draft(images: ["old.png"], comment: "C0", title: "T1"), root: shots, sessionID: edit, base: shas,
    original: Fields(title: "T0", comment: "C0", captions: [""]), revision: "4")
  for (name, reply) in [("405", (405, Data()) as (Int, Any)), ("bare", bare), ("html", html)] {
    patchReply = reply
    patches = 0
    await pass()
    assert(patches == 1 && lib.pendingCount == 1 && lib.parkedItems.isEmpty, name)
  }
  patchReply = ok
  await pass()
  assert(lib.pendingCount == 0 && server["title"] as? String == "T1", "edit sent after transient 404/405")
  try lib.enqueueEdit(
    Draft(images: ["old.png"], comment: "C0", title: "T2"), root: shots, sessionID: edit, base: shas,
    original: Fields(title: "T1", comment: "C0", captions: [""]), revision: server["revision"] as? String)
  patchReply = notFound
  await pass()
  assert(
    lib.pendingCount == 0 && lib.parkedItems.count == 1 && lib.parkedItems[0].kind == .edit
      && lib.parkedItems[0].reason?.contains("už neexistuje") == true, "confirmed 404 parks the edit")
  try lib.discardParked(lib.parkedItems[0])
  // Tags (PATCH /tags): the same, 405 and a bare 404 are retried, only a verified 404 parks.
  let tagged = UUID()
  try lib.enqueueTags(
    .init(add: ["bug"], remove: []), sessionID: tagged, folder: nil,
    base: Fields(title: "T", comment: "", captions: [""]))
  for (name, reply) in [("405", (405, Data()) as (Int, Any)), ("bare", bare), ("html", html)] {
    tagReply = reply
    tagPatches = 0
    await pass()
    assert(tagPatches == 1 && lib.pendingCount == 1 && lib.parkedItems.isEmpty, "tags " + name)
  }
  tagReply = notFound
  await pass()
  assert(
    lib.pendingCount == 0 && lib.parkedItems.count == 1 && lib.parkedItems[0].reason?.contains("už neexistuje") == true,
    "confirmed 404 parks the tags")
  print("PASS: text and tag edits retry 405 and bare or HTML 404; only the API not_found parks them")
}
