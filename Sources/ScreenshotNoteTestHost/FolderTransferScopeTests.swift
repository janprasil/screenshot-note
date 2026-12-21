import AppKit

@testable import ScreenshotNoteKit

/// A local folder, its cloud target and a server that keeps subfolders and uploaded sessions.
@MainActor private final class TransferFixture {
  struct Offline: Error {}
  let base: URL
  let c = cloudFixtureConnection()
  let folderID = UUID()
  var local: [Topic]
  var tree: [(id: UUID, parent: UUID?, name: String)] = []
  var creates: [String] = []
  /// Subfolder requests answered before the connection drops; the last one still reaches the server.
  var createLimit: Int?
  var signedIn = true
  /// Every run of the app is later than the back-off after a failed upload.
  var clock = Date()
  let combined: Bool
  var library: CloudLibrary!
  var folders: CloudFolders!
  var asked: [TransferProblem] = []
  var notes: URL { base.appendingPathComponent("notes") }
  var target: Topic { folders.topics[0] }
  var plans: URL { base.appendingPathComponent("transfers") }

  init(_ base: URL, combined: Bool = false) async throws {
    self.base = base
    self.combined = combined
    local = [
      Topic(
        id: "local-" + base.lastPathComponent, name: "Notes", detail: "",
        folder: base.appendingPathComponent("notes").path, combined: combined, combinedFile: "All.md")
    ]
    AcceptingUploadStub.owner = c.ownerID!
    AcceptingUploadStub.manifests = []
    AcceptingUploadStub.limit = nil
    try fm.createDirectory(at: base.appendingPathComponent("capture"), withIntermediateDirectories: true)
    await start()
  }
  /// A new run of the app over the same files.
  func start() async {
    let vault = CloudMemoryVault()
    vault.value = c
    clock = clock.addingTimeInterval(7200)
    library = CloudLibrary(
      queue: base.appendingPathComponent("outbox"), vault: vault, endpoint: CloudEndpoint(c.endpoint)!,
      now: { [unowned self] in self.clock })
    folders = CloudFolders(
      file: base.appendingPathComponent("folders.json"), connection: { [unowned self] in self.signedIn ? self.c : nil },
      localTopics: { [unowned self] in
        self.local.filter { !(self.folders?.migratedLocalIDs.contains($0.id) ?? false) }
      },
      request: { [unowned self] _, path, _, _ in try self.answer(path) },
      send: { [unowned self] _, path, _, _, body in try self.create(path, json(body)) },
      storedLocal: { [unowned self] in self.local }, saveLocal: { [unowned self] in self.local = $0 })
    await folders.refresh(c)
    assert(folders.lastError == nil, folders.lastError ?? "")
  }
  private func answer(_ path: String) throws -> Data {
    if path == "/api/v1/me" { return try cloudFixtureMe(c.ownerID!) }
    let data: Any
    if path == "/api/v1/folders" {
      data = [
        "data": [
          [
            "id": folderID.uuidString, "name": "Notes", "revision": "1", "combined": combined,
            "combined_file": "All.md", "subfolders_revision": String(tree.count + 1),
            "subfolders": tree.map {
              [
                "id": $0.id.uuidString, "folder_id": folderID.uuidString,
                "parent_id": $0.parent.map { $0.uuidString as Any } ?? NSNull(), "name": $0.name, "revision": "1",
              ]
            },
          ]
        ]
      ]
    } else if path.contains("?") {
      let items = path.contains("state=trashed") ? [] : AcceptingUploadStub.manifests
      data = [
        "data": items.map {
          [
            "id": $0.0.uuidString, "updated_at": "t1", "trashed_at": NSNull(),
            "subfolder_id": $0.1["subfolder_id"] ?? NSNull(), "location_revision": "1",
          ]
        }, "pagination": ["has_more": false],
      ]
    } else {
      let (id, manifest) = AcceptingUploadStub.manifests.first { path.contains($0.0.uuidString.lowercased()) }!
      if path.contains("/images/") {
        let record = SessionIndex.shared.cloud(id, base: try Topics.checkedDestination(notes.path))!
        return try cloudImage(record.directory.appendingPathComponent("assets/" + record.images[0]))
      }
      data = [
        "data": [
          "id": id.uuidString, "title": manifest["title"]!, "comment": manifest["comment"]!,
          "template": manifest["template"]!, "captions": manifest["captions"]!, "updated_at": "t1",
          "created_at": "2026-03-01T10:00:00Z", "subfolder_id": manifest["subfolder_id"] ?? NSNull(),
          "location_revision": "1",
          "images": [["index": 1, "path": "/api/v1/sessions/" + id.uuidString.lowercased() + "/images/1"]],
        ]
      ]
    }
    return try JSONSerialization.data(withJSONObject: data)
  }
  private func create(_ path: String, _ sent: [String: Any]) throws -> Data {
    guard path.hasSuffix("/subfolders") else { throw CloudFailure("unexpected " + path, status: 400) }
    if let createLimit, creates.count > createLimit { throw Offline() }
    let id = UUID(uuidString: sent["id"] as! String)!
    let parent = (sent["parent_id"] as? String).flatMap(UUID.init(uuidString:))
    let name = sent["name"] as! String
    creates.append(name)
    if let same = tree.first(where: { $0.id == id }) {
      guard same.name == name, same.parent == parent else {
        throw CloudFailure("conflict", status: 409, code: .subfolderConflict)
      }
    } else {
      guard !tree.contains(where: { $0.parent == parent && $0.name.lowercased() == name.lowercased() }) else {
        throw CloudFailure("taken", status: 409, code: .subfolderNameTaken)
      }
      assert(name.unicodeScalars.elementsEqual(name.precomposedStringWithCanonicalMapping.unicodeScalars))
      tree.append((id, parent, name))
    }
    // The subfolder exists, only the answer got lost.
    if creates.count - 1 == createLimit { throw Offline() }
    return try JSONSerialization.data(withJSONObject: [
      "data": [
        "id": id.uuidString, "folder_id": folderID.uuidString,
        "parent_id": parent.map { $0.uuidString as Any } ?? NSNull(), "name": name, "revision": "1",
        "subfolders_revision": String(tree.count + 1),
      ]
    ])
  }
  func save(_ title: String, in subfolder: String? = nil) throws {
    let capture = base.appendingPathComponent("capture")
    try cloudFixturePNG(CGFloat(title.count % 9) / 10).write(to: capture.appendingPathComponent("s.png"))
    let topic = local[0]
    var draft = Draft(images: ["s.png"], comment: title + " text", title: title, topic: topic)
    draft.subfolder = subfolder
    try finishSession(draft, root: capture, folders: [topic])
  }
  @discardableResult func directory(_ path: String) throws -> URL {
    let url = notes.appendingPathComponent(path, isDirectory: true)
    try fm.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }
  func write(_ text: String, _ path: String) throws {
    try Data(text.utf8).write(to: notes.appendingPathComponent(path))
  }
  func text(_ path: String) throws -> String {
    try String(contentsOf: notes.appendingPathComponent(path), encoding: .utf8)
  }
  func record(_ title: String) -> SessionRecord {
    SessionIndex.shared.all.first { $0.title == title && $0.file.contains("/" + base.lastPathComponent + "/") }!
  }
  func transfer(_ answer: Bool? = nil) async throws -> Bool {
    try await FolderTransfers(directory: plans).move(
      local[0], to: target, library: library, folders: folders,
      ask: answer.map { value in
        { problems in
          self.asked += problems
          return value
        }
      })
  }
  /// The transfer must stop for the user and send nothing.
  func stops(_ expected: [String], _ line: UInt = #line) async throws {
    let before = (creates.count, AcceptingUploadStub.manifests.count)
    do {
      let done = try await transfer()
      assertionFailure("finished \(done) without the user", line: line)
    } catch is TransferNeedsDecision {}
    asked = []
    do {
      _ = try await transfer(false)
      assertionFailure("cancelled transfer went on", line: line)
    } catch is CancellationError {}
    assert(asked.map(\.key).sorted() == expected.sorted(), "\(asked.map(\.key))", line: line)
    assert(creates.count == before.0 && AcceptingUploadStub.manifests.count == before.1, line: line)
    assert(!fm.fileExists(atPath: plans.path) || folders.migratedLocalIDs.isEmpty, line: line)
  }
  /// Cloud path of every uploaded session.
  func uploaded() -> [String] {
    func path(_ id: UUID?) -> String {
      guard let id, let item = tree.first(where: { $0.id == id }) else { return "" }
      return path(item.parent) + item.name + "/"
    }
    return AcceptingUploadStub.manifests.map {
      path(($0.1["subfolder_id"] as? String).flatMap(UUID.init(uuidString:))) + ($0.1["title"] as! String)
    }.sorted()
  }
  /// Every file and directory with its content.
  func snapshot() -> [String: String] {
    var result: [String: String] = [:]
    for path in (fm.enumerator(atPath: notes.path)?.allObjects as? [String]) ?? [] {
      result[path] = fileHash(notes.appendingPathComponent(path)) ?? "directory"
    }
    return result
  }
  /// Sync twice after the transfer: no new directory, no extra file, the same bytes.
  func syncKeeps(_ before: [String: String], _ line: UInt = #line) async {
    await folders.refresh(c)
    await folders.refresh(c)
    assert(folders.lastError == nil, folders.lastError ?? "", line: line)
    let after = snapshot()
    let changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
    assert(changed.isEmpty, "changed: \(changed)", line: line)
  }
}

/// Issue #132: subfolders move with the folder and nothing is left out without the user knowing.
@MainActor func folderTransferScopeTests() async throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-transfer-scope-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [AcceptingUploadStub.self]
  let saved = (CloudTransport.shared.session, CloudTransport.shared.transferSession)
  CloudTransport.shared.session = URLSession(configuration: config)
  CloudTransport.shared.transferSession = CloudTransport.shared.session
  defer {
    (CloudTransport.shared.session, CloudTransport.shared.transferSession) = saved
    AcceptingUploadStub.limit = nil
  }
  func fixture(_ name: String, combined: Bool = false) async throws -> TransferFixture {
    try await TransferFixture(root.appendingPathComponent(name), combined: combined)
  }

  for combined in [false, true] {
    let f = try await fixture(combined ? "tree-combined" : "tree", combined: combined)
    let existing = UUID()
    f.tree = [(existing, nil, "Bugs")]
    await f.folders.refresh(f.c)
    try f.save("Same")
    try f.save("Same", in: "Bugs")
    try f.save("Second", in: "Bugs")
    try f.save("Deep", in: "Bugs/Úkoly")
    // The name in decomposed form, as other tools store it.
    assert(mkdir(f.notes.path + "/Rodic\u{30C}e", 0o700) == 0)
    // Other people's files are not a subfolder; an empty directory inside them changes nothing.
    try f.directory("node_modules/x/empty")
    try f.write("# Read me\n", "node_modules/x/README.md")
    try f.write("# My own text\n\n![Screenshot](photo.png)\n", "Own.md")
    assert(localSubfolders(f.notes).map(\.key).contains("Bugs/Úkoly"))
    let before = f.snapshot()
    let done = try await f.transfer()
    assert(done && f.uploaded() == ["Bugs/Same", "Bugs/Second", "Bugs/Úkoly/Deep", "Same"], "\(f.uploaded())")
    assert(f.tree.map(\.name).sorted() == ["Bugs", "Rodiče", "Úkoly"] && f.tree[0].id == existing, "\(f.tree)")
    await f.syncKeeps(before)
    assert((try! previousSessions(for: f.target)).count == 4)
    assert(readSessionTag(f.notes.appendingPathComponent("Bugs")) == nil)

    // Sign-out, new notes, back to the same cloud folder: only the new ones are uploaded.
    f.signedIn = false
    f.folders.activate(nil)
    try f.folders.convertToLocal(owner: f.c.ownerID!, origin: f.c.endpoint)
    try f.save("Later", in: "Bugs")
    try f.save("New", in: "Fresh")
    let offline = f.snapshot()
    f.signedIn = true
    await f.folders.refresh(f.c)
    let back = try await f.folders.repair(
      f.folders.repairCandidates[0], library: f.library,
      transfers: FolderTransfers(directory: f.base.appendingPathComponent("transfers-back")))
    assert(
      back
        && f.uploaded() == ["Bugs/Later", "Bugs/Same", "Bugs/Second", "Bugs/Úkoly/Deep", "Fresh/New", "Same"],
      "\(f.uploaded())")
    assert(f.tree.count == 4)
    await f.syncKeeps(offline)
  }
  print(
    "PASS: folder transfer keeps two levels of subfolders (existing, empty, decomposed names) and equal titles, sync afterwards changes no file, a return uploads only new notes"
  )

  // Interruptions: a lost answer for a subfolder, then a server failure in the middle of uploads; each time a new app run.
  for old in [false, true] {
    let f = try await fixture(old ? "resume-old" : "resume")
    try f.save("Root")
    try f.save("One", in: "Bugs")
    try f.save("Two", in: "Bugs/Detail")
    let before = f.snapshot()
    f.createLimit = 0
    do {
      _ = try await f.transfer()
      assertionFailure("lost answer accepted")
    } catch {}
    assert(f.tree.count == 1 && AcceptingUploadStub.manifests.isEmpty && f.folders.migratedLocalIDs.isEmpty)
    f.createLimit = nil
    AcceptingUploadStub.limit = 1
    await f.start()
    let half = try await f.transfer()
    assert(!half && AcceptingUploadStub.manifests.count == 1 && f.tree.count == 2 && f.folders.migratedLocalIDs.isEmpty)
    if old {
      // A plan of the previous version does not know the new fields.
      let file = try fm.contentsOfDirectory(at: f.plans, includingPropertiesForKeys: nil)[0]
      var plan = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
      plan["folders"] = nil
      plan["accepted"] = nil
      plan["entries"] = (plan["entries"] as! [[String: Any]]).map { $0.filter { $0.key != "subfolder" } }
      try JSONSerialization.data(withJSONObject: plan).write(to: file)
    }
    AcceptingUploadStub.limit = nil
    await f.start()
    let done = try await f.transfer()
    assert(done && f.uploaded() == ["Bugs/Detail/Two", "Bugs/One", "Root"] && f.tree.count == 2, "\(f.uploaded())")
    await f.syncKeeps(before)
  }
  // A subfolder deleted on the web during the pause gets a new ID.
  let gone = try await fixture("gone")
  try gone.save("One", in: "Bugs")
  gone.createLimit = 0
  _ = try? await gone.transfer()
  gone.createLimit = nil
  // The server still knows the trashed ID and refuses it.
  let trashed = gone.tree[0].id
  gone.tree = [(trashed, nil, "In the trash")]
  let replaced = try await gone.transfer()
  assert(replaced && gone.uploaded() == ["Bugs/One"] && gone.tree.contains { $0.name == "Bugs" && $0.id != trashed })
  print(
    "PASS: folder transfer interrupted after a subfolder and between uploads continues in a new run without duplicates, also from a plan of the previous version"
  )

  // A note edited and a note added while the upload waits.
  for (name, subfolder) in [("edited-root", nil), ("edited", "Bugs")] as [(String, String?)] {
    let f = try await fixture(name)
    try f.save("One", in: subfolder)
    AcceptingUploadStub.limit = 0
    let waiting = try await f.transfer()
    assert(!waiting)
    AcceptingUploadStub.limit = nil
    await f.start()
    await f.library.sync()
    let markdown = URL(fileURLWithPath: f.record("One").file)
    try (try String(contentsOf: markdown, encoding: .utf8)).replacingOccurrences(of: "One text", with: "Edited text")
      .write(to: markdown, atomically: false, encoding: .utf8)
    try f.save("Added", in: "Late")
    let finished = try await f.transfer()
    assert(finished && f.uploaded() == [(subfolder.map { $0 + "/" } ?? "") + "One", "Late/Added"].sorted())
    await f.folders.refresh(f.c)
    // The local edit stays; the uploaded version goes next to it.
    let kept = try String(contentsOf: markdown, encoding: .utf8)
    let copy = URL(fileURLWithPath: markdown.deletingPathExtension().path + "_cloud.md")
    let cloud = try String(contentsOf: copy, encoding: .utf8)
    assert(kept.contains("Edited text") && cloud.contains("One text"), kept)
  }
  print("PASS: folder transfer keeps a note edited meanwhile and uploads a note added in a new subfolder")

  // What cannot be a cloud subfolder: asked before the first request, the rest moves only with consent.
  let deep = try await fixture("deep")
  try deep.save("Root")
  try deep.save("Two", in: "L1/L2")
  try deep.directory("L1/L2/L3")
  let two = URL(fileURLWithPath: deep.record("Two").file)
  let third = deep.notes.appendingPathComponent("L1/L2/L3")
  try fm.copyItem(at: two, to: third.appendingPathComponent("Three.md"))
  try fm.copyItem(
    at: two.deletingLastPathComponent().appendingPathComponent("assets"), to: third.appendingPathComponent("assets"))
  try deep.directory("a:b")
  try deep.directory("zero\u{200B}width")
  let problems = ["depth:L1/L2/L3", "name:a:b", "name:zero\u{200B}width"]
  try await deep.stops(problems)
  let untouched = deep.snapshot()
  let rest = try await deep.transfer(true)
  assert(rest && deep.uploaded() == ["L1/L2/Two", "Root"], "\(deep.uploaded())")
  await deep.syncKeeps(untouched)
  // A team member cannot create subfolders; notes for an existing one move.
  let member = try await fixture("member")
  try member.save("Known", in: "Bugs")
  try member.save("New", in: "Fresh/Inside")
  member.tree = [(UUID(), nil, "Bugs")]
  await member.folders.refresh(member.c)
  var record = member.folders.records[0]
  record.ownerKind = "team"
  record.role = "member"
  try member.folders.persist([record])
  assert(!member.target.canManageCloudFolder)
  try await member.stops(["role:Fresh"])
  _ = try await member.transfer(true)
  assert(member.uploaded() == ["Bugs/Known"] && member.creates.isEmpty)
  // The limit counts what the cloud folder already has.
  let full = try await fixture("full")
  try full.save("One", in: "Bugs")
  full.tree = (0..<maxSubfolders).map { (UUID(), nil, "S\($0)") }
  await full.folders.refresh(full.c)
  try await full.stops(["limit:Bugs"])
  // An unreadable subfolder is not an empty one.
  let locked = try await fixture("locked")
  try locked.save("One", in: "Bugs")
  try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.notes.path + "/Bugs")
  try await locked.stops(["unreadable:Bugs"])
  try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.notes.path + "/Bugs")
  // The directory of one session (older sync) goes to the parent, another folder's directory is skipped.
  let kinds = try await fixture("kinds")
  try kinds.save("Own", in: "2026-01-01 Own")
  writeSessionTag(kinds.notes.appendingPathComponent("2026-01-01 Own"), kinds.record("Own").id)
  try kinds.save("Foreign", in: "Other")
  try kinds.save("Linked", in: "Real")
  try fm.createSymbolicLink(
    at: kinds.notes.appendingPathComponent("Link"), withDestinationURL: kinds.notes.appendingPathComponent("Real"))
  kinds.local.append(
    Topic(
      id: "other", name: "Other", detail: "", folder: kinds.notes.path + "/Other", combined: false,
      combinedFile: "All.md"))
  let sorted = try await kinds.transfer()
  assert(sorted && kinds.uploaded() == ["Own", "Real/Linked"] && kinds.tree.map(\.name) == ["Real"])
  assert(readSessionTag(kinds.notes.appendingPathComponent("Real")) == nil)
  print(
    "PASS: folder transfer asks before the first request about a third level, refused names, missing role, the limit and an unreadable subfolder; the rest moves only with consent"
  )

  // Notes the app does not recognize.
  let partial = try await fixture("partial", combined: true)
  // A combined cloud folder always has a file in the root, so the root holds a note too.
  try partial.save("Root")
  for title in ["A", "B", "C"] { try partial.save(title, in: "Bugs") }
  SessionIndex.shared.remove(partial.record("B"))
  try await partial.stops(["unrecognized:Bugs/All.md › B"])
  let beforePartial = partial.snapshot()
  let partly = try await partial.transfer(true)
  assert(partly && partial.uploaded() == ["Bugs/A", "Bugs/C", "Root"])
  await partial.syncKeeps(beforePartial)
  let bare = try await fixture("bare")
  for title in ["A", "B", "Lost", "Locked"] { try bare.save(title) }
  let b = bare.record("B")
  SessionIndex.shared.remove(b)
  removexattr(b.file, sessionTagName, 0)
  let lost = bare.record("Lost")
  try fm.removeItem(at: lost.directory.appendingPathComponent("assets/" + lost.images[0]))
  let unreadable = bare.record("Locked").file
  try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable)
  func name(_ path: String) -> String { URL(fileURLWithPath: path).lastPathComponent }
  try await bare.stops([
    "unrecognized:\(name(b.file)) › B", "missingImage:\(name(lost.file)) › Lost", "unreadable:\(name(unreadable))",
  ])
  // Consent covers only what was shown: something new asks again.
  AcceptingUploadStub.limit = 0
  let agreed = try await bare.transfer(true)
  assert(!agreed)
  AcceptingUploadStub.limit = nil
  await bare.start()
  try fm.removeItem(at: bare.notes.appendingPathComponent("assets/" + bare.record("A").images[0]))
  do {
    _ = try await bare.transfer()
    assertionFailure("new problem passed")
  } catch is TransferNeedsDecision {}
  try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable)
  print(
    "PASS: folder transfer reports unrecognized parts, missing screenshots and unreadable files instead of skipping them"
  )

  // No false alarms: own text and images, a link to a recognized screenshot, a deleted block, the app's _cloud copy.
  let clean = try await fixture("clean", combined: true)
  for title in ["A", "B"] { try clean.save(title) }
  let used = clean.record("A").images[0]
  let all = try clean.text("All.md")
  let cut = all.range(of: "\n\n---\n\n# B")!
  try clean.write(String(all[..<cut.lowerBound]) + "\n\nMy closing words.\n", "All.md")
  try cloudFixturePNG().write(to: clean.notes.appendingPathComponent("assets/holiday.png"))
  try clean.write(
    "# Diary\n\n![Beach](<assets/holiday.png>)\n![[assets/holiday.png]]\n![Screenshot 1](<assets/\(used)>)\n",
    "Diary.md")
  let copyText = "# A\n\n# Screenshots\n\n![Screenshot 1](<assets/2026-01-01 A-9.png>)\n"
  try clean.write(copyText, "All_cloud.md")
  SessionIndex.shared.setGenerated(
    clean.notes.appendingPathComponent("All_cloud.md"), sessionFingerprint(Data(copyText.utf8)))
  let quiet = try await clean.transfer()
  assert(quiet && clean.uploaded() == ["A"], "\(clean.uploaded())")
  // A file copied in Finder carries the same identity; both notes are uploaded.
  let twin = try await fixture("twin")
  try twin.save("A")
  // Without the identity the copy cannot be uploaded, but it is reported although its screenshot belongs to A.
  let unmarked = twin.notes.appendingPathComponent("Unmarked.md")
  try twin.write(try String(contentsOf: URL(fileURLWithPath: twin.record("A").file), encoding: .utf8), "Unmarked.md")
  try await twin.stops(["unrecognized:Unmarked.md › A"])
  try fm.removeItem(at: unmarked)
  let original = URL(fileURLWithPath: twin.record("A").file)
  let copy = twin.notes.appendingPathComponent("Copy.md")
  try fm.copyItem(at: original, to: copy)
  try (try String(contentsOf: copy, encoding: .utf8)).replacingOccurrences(of: "# A\n", with: "# A2\n").write(
    to: copy, atomically: false, encoding: .utf8)
  assert(readSessionTag(copy) == readSessionTag(original))
  let twins = twin.snapshot()
  let both = try await twin.transfer()
  assert(both && twin.uploaded() == ["A", "A2"], "\(twin.uploaded())")
  await twin.syncKeeps(twins)
  print(
    "PASS: folder transfer raises no alarm for own text and images, a deleted block or a _cloud copy; copied files upload both notes"
  )
}
