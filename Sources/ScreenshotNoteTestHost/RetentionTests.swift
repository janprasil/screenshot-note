import AppKit

@testable import ScreenshotNoteKit

/// Test server for retention: session states, a 404 response with a reason and a token swap in the middle of a sync.
@MainActor final class RetentionFixture {
  let c = cloudFixtureConnection(), folderID = UUID(), png = cloudFixturePNG(0.3)
  let notes: [UUID], titles: [String], created: [String], combined: Bool
  var states: [UUID: String] = [:], current: CloudConnection?, retentionHits = 0, swapAt: Int?, restoreReason: String?,
    restoreBare = false
  var retained: [String] = []
  private(set) var store: CloudFolders!
  init(root: URL, titles: [String], combined: Bool) {
    self.titles = titles
    self.combined = combined
    notes = titles.map { _ in UUID() }
    created = titles.indices.map { "2026-03-0\($0+1)T10:00:00Z" }
    for id in notes { states[id] = "active" }
    current = c
    store = CloudFolders(
      file: root.appendingPathComponent("folders.json"), connection: { [unowned self] in self.current },
      localTopics: { [] }, request: { [unowned self] _, path, _, _ in try self.answer(path) },
      send: { [unowned self] _, path, _, _, _ in
        let id = self.notes.first { path.contains($0.uuidString.lowercased()) }!
        if path.hasSuffix("/restore"), self.restoreBare { throw CloudFailure("404", status: 404) }
        if path.hasSuffix("/restore"), let reason = self.restoreReason {
          throw CloudFailure("404", status: 404, code: .notFound, reason: reason)
        }
        self.states[id] = "active"
        return try JSONSerialization.data(withJSONObject: ["data": ["id": id.uuidString, "updated_at": "t1"]])
      })
    store.onRetained = { [unowned self] in self.retained.append($0.displayName) }
  }
  func name(_ n: Int) -> String { readableSessionName(titles[n], created: parseServerDate(created[n])!) }
  private func answer(_ path: String) throws -> Data {
    if path == "/api/v1/me" { return try cloudFixtureMe(c.ownerID!) }
    if path.contains("/images/") { return png }
    let data: Any
    if path == "/api/v1/folders" {
      data = [
        "data": [
          [
            "id": folderID.uuidString, "name": "Cloud", "revision": "1", "description": "", "combined": combined,
            "combined_file": "All.md", "markdown_template": NSNull(),
            "combined_template": "# {folderName}\n\n{sessions}\n",
          ]
        ]
      ]
    } else if path.contains("?") {
      let wanted = path.contains("state=trashed") ? "trashed" : "active"
      let trashedAt: Any = wanted == "trashed" ? "2026-03-06T00:00:00Z" as Any : NSNull()
      data = [
        "data": notes.filter { states[$0] == wanted }.map { id -> [String: Any] in
          ["id": id.uuidString, "deleting": false, "updated_at": "t1", "trashed_at": trashedAt]
        }, "pagination": ["has_more": false],
      ]
    } else {
      let id = notes.first { path.contains($0.uuidString.lowercased()) }!
      let n = notes.firstIndex(of: id)!
      if states[id] == "retention" {
        retentionHits += 1
        // Disconnecting during the request: the isCurrent check after it throws an error.
        if retentionHits == swapAt {
          current = CloudConnection(
            endpoint: c.endpoint, token: "sn_device_v1_" + String(repeating: "b", count: 43), id: UUID(),
            comparisonCode: c.comparisonCode, verificationURI: c.verificationURI, expiresAt: c.expiresAt,
            ownerID: c.ownerID, email: nil)
        }
        throw CloudFailure("404", status: 404, code: .notFound, reason: "retention")
      }
      if states[id] == "blocked" { throw CloudFailure("404", status: 404, code: .notFound, reason: "blocked") }
      if states[id] == "purged" { throw CloudFailure("404", status: 404, code: .notFound) }
      // A reason this version does not know, and a 404 without the API envelope (proxy, deployment).
      if states[id] == "unknown" { throw CloudFailure("404", status: 404, code: .notFound, reason: "legal_hold") }
      if states[id] == "bare" { throw CloudFailure("404", status: 404) }
      data = [
        "data": [
          "id": id.uuidString, "title": titles[n], "comment": "Text", "template": defaultMarkdownTemplate,
          "captions": ["Popisek"], "updated_at": "t1", "created_at": created[n],
          "trashed_at": states[id] == "trashed" ? "2026-03-06T00:00:00Z" as Any : NSNull(),
          "images": [["index": 1, "path": "/api/v1/sessions/" + id.uuidString.lowercased() + "/images/1"]],
        ]
      ]
    }
    return try JSONSerialization.data(withJSONObject: data)
  }
}

/// Retention deletion (#55): files go to .trash, nothing is deleted and the trash cleanup skips them.
@MainActor func cloudRetentionTests() async throws {
  let language = AppLanguage.override
  AppLanguage.override = "cs"
  defer { AppLanguage.override = language }
  let root = fm.temporaryDirectory.appendingPathComponent("sn-retention-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let f = RetentionFixture(
    root: root, titles: ["Aktivní", "Vkoši", "Upravená", "Ručně", "Obnova", "Blokovaná"], combined: false)
  let store = f.store!
  let c = f.c
  let notes = f.notes
  await store.refresh(c)
  let target = root.appendingPathComponent("cloud")
  let trash = target.appendingPathComponent(".trash")
  let assets = target.appendingPathComponent("assets")
  try store.setFolder(store.topics[0], path: target.path)
  await store.refresh(c)
  assert(store.lastError == nil)
  let base = try Topics.checkedDestination(target.path)
  let names = notes.indices.map(f.name)
  func exists(_ path: String) -> Bool { fm.fileExists(atPath: target.appendingPathComponent(path).path) }
  func retentionNotices() -> Int { store.notices.filter { $0.contains("předplatného") }.count }
  assert(names.allSatisfy { exists($0 + ".md") && exists("assets/" + $0 + "-1.png") })
  // B, D and E are in the web trash; C is edited locally and moved into a subfolder.
  for n in [1, 3, 4] { f.states[notes[n]] = "trashed" }
  let sub = target.appendingPathComponent("Podsložka")
  try fm.createDirectory(at: sub, withIntermediateDirectories: true)
  let editedText =
    try String(contentsOf: target.appendingPathComponent(names[2] + ".md"), encoding: .utf8) + "\nMístní úprava\n"
  try editedText.write(to: target.appendingPathComponent(names[2] + ".md"), atomically: false, encoding: .utf8)
  try fm.moveItem(at: target.appendingPathComponent(names[2] + ".md"), to: sub.appendingPathComponent(names[2] + ".md"))
  await store.refresh(c)
  assert(
    [1, 3, 4].allSatisfy { exists(".trash/" + names[$0] + ".md") }
      && SessionIndex.shared.cloud(notes[2], base: base)?.file.hasSuffix("/Podsložka/" + names[2] + ".md") == true)
  // A manually deleted session (404 not_found without a reason) is cleaned from .trash as before.
  f.states[notes[3]] = "purged"
  await store.refresh(c)
  assert(
    !exists(".trash/" + names[3] + ".md") && !exists(".trash/assets/" + names[3] + "-1.png")
      && SessionIndex.shared.cloud(notes[3], base: base) == nil && f.retained.isEmpty && retentionNotices() == 0)
  print("PASS: retention: 404 not_found with omitted reason still purges .trash as before, no retention notice")
  // An unknown reason and a 404 without the API envelope delete or move nothing: active sessions and sessions in .trash stay.
  let quietNotices = store.notices.count
  f.states[notes[0]] = "unknown"
  f.states[notes[1]] = "bare"
  await store.refresh(c)
  await store.refresh(c)
  assert(
    exists(names[0] + ".md") && exists("assets/" + names[0] + "-1.png") && !exists(".trash/" + names[0] + ".md")
      && SessionIndex.shared.cloud(notes[0], base: base) != nil)
  assert(
    exists(".trash/" + names[1] + ".md") && exists(".trash/assets/" + names[1] + "-1.png")
      && SessionIndex.shared.cloud(notes[1], base: base) != nil)
  assert(f.retained.isEmpty && store.notices.count == quietNotices)
  f.states[notes[1]] = "unknown"
  f.states[notes[0]] = "bare"
  await store.refresh(c)
  assert(
    exists(names[0] + ".md") && exists(".trash/" + names[1] + ".md")
      && [0, 1].allSatisfy { SessionIndex.shared.cloud(notes[$0], base: base) != nil }
      && store.notices.count == quietNotices)
  f.states[notes[0]] = "active"
  f.states[notes[1]] = "trashed"
  await store.refresh(c)
  assert(store.lastError == nil)
  assert(exists(names[0] + ".md") && exists(".trash/" + names[1] + ".md"))
  print("PASS: retention: 404 with unknown reason or without API envelope keeps local files and index records")
  // A has a video and context; .trash already holds unknown files with the same names.
  let a = names[0]
  for suffix in [".context.json", ".har", ".mp4"] {
    try Data(suffix.utf8).write(to: assets.appendingPathComponent(a + "-1" + suffix))
  }
  try fm.createDirectory(at: assets.appendingPathComponent(a + "-1.frames"), withIntermediateDirectories: true)
  try Data("cizí".utf8).write(to: trash.appendingPathComponent(a + ".md"))
  try Data("cizí".utf8).write(to: trash.appendingPathComponent("assets/" + a + "-1.png"))
  // The move fails: the record stays, nothing is announced and the next sync tries again.
  f.states[notes[0]] = "retention"
  try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: trash.appendingPathComponent("assets").path)
  await store.refresh(c)
  try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: trash.appendingPathComponent("assets").path)
  assert(
    exists(a + ".md") && exists("assets/" + a + "-1.png") && SessionIndex.shared.cloud(notes[0], base: base) != nil
      && f.retained.isEmpty && retentionNotices() == 0)
  print("PASS: retention: failed move keeps the index record and files, no notice")
  // Retention: active, edited and subfolder sessions go to .trash, a session from the trash stays, nothing is deleted.
  f.states[notes[1]] = "retention"
  f.states[notes[2]] = "retention"
  await store.refresh(c)
  assert(store.lastError == nil)
  assert(
    !exists(a + ".md") && exists(".trash/" + a + " 2.md")
      && (try? String(contentsOf: trash.appendingPathComponent(a + ".md"), encoding: .utf8)) == "cizí")
  assert(
    ["png", "context.json", "har", "mp4", "frames"].allSatisfy {
      exists(".trash/assets/" + a + "-1 2." + $0) && !exists("assets/" + a + "-1." + $0)
    } && (try? String(contentsOf: trash.appendingPathComponent("assets/" + a + "-1.png"), encoding: .utf8)) == "cizí")
  assert(
    (try! String(contentsOf: trash.appendingPathComponent(a + " 2.md"), encoding: .utf8)).contains(
      "](<assets/" + a + "-1 2.png>)"))
  assert(exists(".trash/" + names[1] + ".md") && exists(".trash/assets/" + names[1] + "-1.png"))
  assert(
    !fm.fileExists(atPath: sub.appendingPathComponent(names[2] + ".md").path)
      && (try? String(contentsOf: trash.appendingPathComponent(names[2] + ".md"), encoding: .utf8)) == editedText
      && exists(".trash/assets/" + names[2] + "-1.png"))
  assert([0, 1, 2].allSatisfy { SessionIndex.shared.cloud(notes[$0], base: base) == nil })
  assert(f.retained == ["Cloud"] && retentionNotices() == 1)
  AppLanguage.override = "en"
  assert(
    L("cloud.cloudCopyDeletedAfter").hasPrefix(
      "The cloud copy was deleted"))
  AppLanguage.override = "cs"
  print(
    "PASS: retention: 404 reason retention moves active, edited and subfolder sessions with video and context to .trash, renames on name clash and rewrites links, keeps web-trashed files, notifies once"
  )
  // The next sync (even plain 404s) never deletes retention files in .trash.
  for n in [0, 1, 2] { f.states[notes[n]] = "purged" }
  await store.refresh(c)
  await store.refresh(c)
  assert(
    [a + " 2", names[1], names[2]].allSatisfy { exists(".trash/" + $0 + ".md") }
      && exists(".trash/assets/" + a + "-1 2.png") && f.retained.count == 1)
  print("PASS: retention: later syncs and trash cleanup skip retained .trash files")
  // Content block: a session already in .trash stays there; nothing is deleted and one notice arrives.
  let blockedNotices = { store.notices.filter { $0.contains("není v cloudu dostupná") }.count }
  f.states[notes[5]] = "trashed"
  await store.refresh(c)
  assert(exists(".trash/" + names[5] + ".md") && SessionIndex.shared.cloud(notes[5], base: base) != nil)
  f.states[notes[5]] = "blocked"
  await store.refresh(c)
  await store.refresh(c)
  assert(
    exists(".trash/" + names[5] + ".md") && exists(".trash/assets/" + names[5] + "-1.png")
      && SessionIndex.shared.cloud(notes[5], base: base) == nil && blockedNotices() == 1)
  AppLanguage.override = "en"
  assert(
    L("cloud.folders.sessionNotAvailableCloud").hasPrefix(
      "A session in"))
  AppLanguage.override = "cs"
  print("PASS: content block: 404 reason blocked keeps files already in .trash, drops the index record, notifies once")
  // Restore from .trash: a 404 without the API envelope keeps the record and the restore is tried again.
  try fm.moveItem(
    at: trash.appendingPathComponent(names[4] + ".md"), to: target.appendingPathComponent(names[4] + ".md"))
  f.restoreBare = true
  await store.refresh(c)
  f.restoreBare = false
  assert(
    exists(names[4] + ".md") && SessionIndex.shared.cloud(notes[4], base: base) != nil
      && !store.notices.contains { $0.contains("nelze obnovit") })
  print("PASS: retention: restore answered by a 404 without API envelope keeps the index record for a retry")
  // Restore from .trash: a 404 reason this version does not know also keeps the record (like a 404 without the envelope).
  f.restoreReason = "legal_hold"
  await store.refresh(c)
  f.restoreReason = nil
  assert(
    exists(names[4] + ".md") && SessionIndex.shared.cloud(notes[4], base: base) != nil
      && !store.notices.contains { $0.contains("nelze obnovit") })
  print("PASS: retention: restore answered by a 404 with an unknown reason keeps the index record for a retry")
  // Restore from .trash after retention: the files stay, the record disappears and the user is told.
  f.states[notes[4]] = "retention"
  f.restoreReason = "retention"
  await store.refresh(c)
  assert(
    exists(names[4] + ".md") && SessionIndex.shared.cloud(notes[4], base: base) == nil
      && store.notices.contains { $0.contains("nelze obnovit") && $0.contains("předplatného") })
  print("PASS: retention: user restore from .trash after retention keeps files and explains why")
  // The transport passes error.reason from the response.
  let restore = ReviewStub.install()
  defer { restore() }
  ReviewStub.handler = { _, _, _ in
    (404, ["error": ["code": "not_found", "message": "Session not found.", "reason": "retention"]])
  }
  do {
    _ = try await CloudTransport.shared.request(
      CloudEndpoint("https://fixture.invalid")!, "/api/v1/sessions/x", token: c.token, limit: CloudTransport.jsonLimit)
    assertionFailure("404 accepted")
  } catch let failure as CloudFailure {
    assert(failure.status == 404 && failure.code == .notFound && failure.reason == "retention")
  }
  ReviewStub.handler = { _, _, _ in (404, ["error": ["code": "not_found"]]) }
  do {
    _ = try await CloudTransport.shared.request(
      CloudEndpoint("https://fixture.invalid")!, "/api/v1/sessions/x", token: c.token, limit: CloudTransport.jsonLimit)
    assertionFailure("404 accepted")
  } catch let failure as CloudFailure { assert(failure.status == 404 && failure.reason == nil) }
  ReviewStub.handler = { _, _, _ in (404, ["error": ["code": "not_found", "reason": NSNull()]]) }
  do {
    _ = try await CloudTransport.shared.request(
      CloudEndpoint("https://fixture.invalid")!, "/api/v1/sessions/x", token: c.token, limit: CloudTransport.jsonLimit)
    assertionFailure("404 accepted")
  } catch let failure as CloudFailure {
    assert(failure.reason == nil && failure.malformedReason && failure.notFoundReason == .unknown(nil))
  }
  ReviewStub.handler = { _, _, _ in (404, Data("<!DOCTYPE html><title>404: This page could not be found.</title>".utf8))
  }
  do {
    _ = try await CloudTransport.shared.request(
      CloudEndpoint("https://fixture.invalid")!, "/api/v1/sessions/x", token: c.token, limit: CloudTransport.jsonLimit)
    assertionFailure("404 accepted")
  } catch let failure as CloudFailure {
    assert(failure.status == 404 && failure.code == nil && failure.reason == nil && failure.notFoundReason == nil)
  }
  assert(
    CloudFailure("404", status: 404, code: .notFound).notFoundReason == .deleted
      && CloudFailure("404", status: 404, code: .notFound, reason: "x").notFoundReason == .unknown("x"))
  assert(
    CloudFailure("404", status: 404, code: .notFound, reason: "invalid").notFoundReason == .unknown("invalid")
      && CloudFailure("404", status: 404, code: .notFound, reason: "invalid").notFoundReason != .unknown(nil))
  assert(
    CloudFailure("404", status: 404, code: .folderNotFound).notFoundReason == nil
      && CloudFailure("410", status: 410, code: .notFound).notFoundReason == nil)
  print(
    "PASS: retention: transport parses error.reason, absent reason stays nil, null reason is not a deletion, HTML 404 has no not-found reason"
  )
  try await combinedRetentionTests(root.appendingPathComponent("combined"))
}

/// Combined file: blocks go to .trash as notes with images; an error in the middle of the loop does not stop the notices.
@MainActor func combinedRetentionTests(_ root: URL) async throws {
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  let f = RetentionFixture(root: root, titles: ["První", "Druhá"], combined: true)
  let store = f.store!
  let c = f.c
  let notes = f.notes
  await store.refresh(c)
  let target = root.appendingPathComponent("cloud")
  try store.setFolder(store.topics[0], path: target.path)
  await store.refresh(c)
  assert(store.lastError == nil)
  let base = try Topics.checkedDestination(target.path)
  let names = notes.indices.map(f.name)
  func exists(_ path: String) -> Bool { fm.fileExists(atPath: target.appendingPathComponent(path).path) }
  assert(exists("All.md") && names.allSatisfy { exists("assets/" + $0 + "-1.png") })
  // The second check disconnects the account: the first session is moved and the notice arrives anyway.
  for id in notes { f.states[id] = "retention" }
  f.swapAt = 2
  await store.refresh(c)
  assert(store.lastError != nil)
  assert(
    notes.filter { SessionIndex.shared.cloud($0, base: base) == nil }.count == 1 && f.retained == ["Cloud"]
      && store.notices.filter { $0.contains("předplatného") }.count == 1)
  print("PASS: retention: error in the middle of the check loop still notifies about sessions already moved")
  f.current = c
  f.swapAt = nil
  await store.refresh(c)
  assert(store.lastError == nil)
  assert(
    notes.allSatisfy { SessionIndex.shared.cloud($0, base: base) == nil }
      && store.notices.filter { $0.contains("předplatného") }.count == 1)
  for name in names {
    assert(
      exists(".trash/" + name + ".md") && exists(".trash/assets/" + name + "-1.png")
        && !exists("assets/" + name + "-1.png"))
    assert(
      (try! String(contentsOf: target.appendingPathComponent(".trash/" + name + ".md"), encoding: .utf8)).contains(
        "](<assets/" + name + "-1.png>)"))
  }
  print("PASS: retention: combined folder blocks saved to .trash as notes with their images")
  // An unknown reason and a 404 without the envelope: the block in the combined file and the images stay.
  try fm.createDirectory(at: root.appendingPathComponent("keep"), withIntermediateDirectories: true)
  let g = RetentionFixture(root: root.appendingPathComponent("keep"), titles: ["Třetí", "Čtvrtá"], combined: true)
  let kept = g.store!
  let gc = g.c
  await kept.refresh(gc)
  let keepTarget = root.appendingPathComponent("keep-cloud")
  try kept.setFolder(kept.topics[0], path: keepTarget.path)
  await kept.refresh(gc)
  assert(kept.lastError == nil)
  let keepBase = try Topics.checkedDestination(keepTarget.path)
  let keepNames = g.notes.indices.map(g.name)
  let all = keepTarget.appendingPathComponent("All.md")
  let before = try String(contentsOf: all, encoding: .utf8)
  assert(g.titles.allSatisfy { before.contains($0) })
  g.states[g.notes[0]] = "unknown"
  g.states[g.notes[1]] = "bare"
  await kept.refresh(gc)
  await kept.refresh(gc)
  let after = try String(contentsOf: all, encoding: .utf8)
  assert(
    g.titles.allSatisfy { after.contains($0) }
      && keepNames.allSatisfy {
        fm.fileExists(atPath: keepTarget.appendingPathComponent("assets/" + $0 + "-1.png").path)
      })
  assert(
    g.notes.allSatisfy { SessionIndex.shared.cloud($0, base: keepBase) != nil }
      && !fm.fileExists(atPath: keepTarget.appendingPathComponent(".trash").path + "/" + keepNames[0] + ".md")
      && g.retained.isEmpty)
  print(
    "PASS: retention: combined folder keeps blocks and images of sessions with an unknown 404 reason or a 404 without API envelope"
  )
}
