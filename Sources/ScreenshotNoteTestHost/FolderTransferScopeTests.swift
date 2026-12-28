import AppKit

@testable import ScreenshotNoteKit

/// A local folder, its cloud target and a server that keeps subfolders and uploaded sessions.
@MainActor private final class TransferFixture {
  let base: URL
  let c = cloudFixtureConnection()
  let folderID = UUID()
  var local: [Topic]
  var tree: [(id: UUID, parent: UUID?, name: String)] = []
  var creates: [String] = []
  /// Subfolder requests answered before the connection drops; the last one still reaches the server.
  var createLimit: Int?
  /// Folder settings the app saved.
  var settings: [String: Any] = [:]
  /// Runs before the server takes the settings: a change on the web at that moment.
  var beforeSaving: (() -> Void)?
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
      data = ["data": [folder()]]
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
          // A template saved for the folder applies to its sessions, as on the web.
          "template": settings["markdown_template"] as? String ?? manifest["template"]!,
          "captions": manifest["captions"]!, "updated_at": "t1",
          "created_at": "2026-03-01T10:00:00Z", "subfolder_id": manifest["subfolder_id"] ?? NSNull(),
          "location_revision": "1",
          "images": [["index": 1, "path": "/api/v1/sessions/" + id.uuidString.lowercased() + "/images/1"]],
        ]
      ]
    }
    return try JSONSerialization.data(withJSONObject: data)
  }
  private func folder() -> [String: Any] {
    let base: [String: Any] = [
      "id": folderID.uuidString, "name": "Notes", "revision": "1", "combined": combined,
      "combined_file": "All.md", "subfolders_revision": String(tree.count + 1),
      "subfolders": tree.map {
        [
          "id": $0.id.uuidString, "folder_id": folderID.uuidString,
          "parent_id": $0.parent.map { $0.uuidString as Any } ?? NSNull(), "name": $0.name, "revision": "1",
        ]
      },
    ]
    var folder = base.merging(settings) { $1 }
    // The API returns the built-in template in its older form.
    if let template = folder["markdown_template"] as? String {
      folder["markdown_template"] = compatibleSessionTemplate(template)
    }
    return folder
  }
  private func create(_ path: String, _ sent: [String: Any]) throws -> Data {
    if path == "/api/v1/folders/" + folderID.uuidString.lowercased() {
      beforeSaving?()
      let revision = settings["revision"] as? String ?? "1"
      guard sent["revision"] as? String == revision else {
        throw CloudFailure("changed", status: 409, code: .folderConflict)
      }
      settings = sent.merging(["default_title": settings["default_title"] ?? NSNull()]) { $1 }
      settings["revision"] = String(Int(revision)! + 1)
      return try JSONSerialization.data(withJSONObject: ["data": folder()])
    }
    if path.hasSuffix("/default-title") {
      settings["default_title"] = sent["default_title"]
      return try JSONSerialization.data(withJSONObject: ["data": sent])
    }
    if path.hasSuffix("/move") {
      let i = AcceptingUploadStub.manifests.firstIndex { path.contains($0.0.uuidString.lowercased()) }!
      AcceptingUploadStub.manifests[i].1["subfolder_id"] = sent["subfolder_id"]
      return try JSONSerialization.data(withJSONObject: [
        "data": ["subfolder_id": sent["subfolder_id"] ?? NSNull(), "location_revision": "1"]
      ])
    }
    guard path.hasSuffix("/subfolders") else { throw CloudFailure("unexpected " + path, status: 400) }
    if let createLimit, creates.count > createLimit { throw URLError(.notConnectedToInternet) }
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
    if creates.count - 1 == createLimit { throw URLError(.notConnectedToInternet) }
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
  func transfer(_ answer: Bool? = nil, created: Bool = false) async throws -> Bool {
    try await FolderTransfers(directory: plans).move(
      local[0], to: target, created: created, library: library, folders: folders,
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
  let memberFiles = member.snapshot()
  _ = try await member.transfer(true)
  assert(member.uploaded() == ["Bugs/Known"] && member.creates.isEmpty)
  await member.syncKeeps(memberFiles)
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
  await kinds.folders.refresh(kinds.c)
  assert(fm.fileExists(atPath: kinds.notes.path + "/Other") && kinds.uploaded() == ["Own", "Real/Linked"])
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
  let cleanFiles = clean.snapshot()
  let quiet = try await clean.transfer()
  assert(quiet && clean.uploaded() == ["A"], "\(clean.uploaded())")
  await clean.syncKeeps(cleanFiles)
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

  // Changes made between a failed attempt and the next one. Collected so one run shows every broken case.
  var broken: [String] = []
  func expect(_ ok: Bool, _ what: String) { if !ok { broken.append(what) } }
  func expectDone(_ f: TransferFixture, _ what: String) async {
    do { expect(try await f.transfer(), what + ": not finished") } catch { broken.append(what + ": \(error)") }
  }
  func edit(_ f: TransferFixture, _ title: String) throws {
    let file = URL(fileURLWithPath: f.record(title).file)
    try (try String(contentsOf: file, encoding: .utf8)).replacingOccurrences(of: title + " text", with: "Edited text")
      .write(to: file, atomically: false, encoding: .utf8)
  }
  /// Moves the note's file and its images to another directory of the folder.
  func relocate(_ f: TransferFixture, _ title: String, to path: String) throws {
    let record = f.record(title)
    let file = URL(fileURLWithPath: record.file)
    let target = try f.directory(path)
    let assets = try f.directory(path + "/assets")
    try fm.moveItem(at: file, to: target.appendingPathComponent(file.lastPathComponent))
    for image in record.images {
      try fm.moveItem(
        at: file.deletingLastPathComponent().appendingPathComponent("assets/" + image),
        to: assets.appendingPathComponent(image))
    }
  }
  func changes(_ f: TransferFixture, _ before: [String: String]) async -> [String] {
    await f.folders.refresh(f.c)
    await f.folders.refresh(f.c)
    let after = f.snapshot()
    return Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
  }
  func signOut(_ f: TransferFixture) throws {
    f.signedIn = false
    f.folders.activate(nil)
    try f.folders.convertToLocal(owner: f.c.ownerID!, origin: f.c.endpoint)
  }
  func comeBack(_ f: TransferFixture, _ answer: Bool? = nil) async throws -> Bool {
    f.signedIn = true
    await f.folders.refresh(f.c)
    return try await f.folders.repair(
      f.folders.repairCandidates[0], library: f.library,
      transfers: FolderTransfers(directory: f.base.appendingPathComponent("transfers-back")),
      ask: answer.map { value in
        { problems in
          f.asked += problems
          return value
        }
      })
  }

  let deleted = try await fixture("deleted-between")
  for title in ["One", "Two"] { try deleted.save(title, in: "Bugs") }
  deleted.createLimit = -1
  _ = try? await deleted.transfer()
  deleted.createLimit = nil
  let two2 = deleted.record("Two")
  try fm.removeItem(atPath: two2.file)
  SessionIndex.shared.remove(two2)
  await expectDone(deleted, "note deleted between attempts")
  expect(deleted.uploaded() == ["Bugs/One"], "deleted: \(deleted.uploaded())")

  let retried = try await fixture("edited-between")
  try retried.save("One", in: "Bugs")
  retried.createLimit = -1
  _ = try? await retried.transfer()
  retried.createLimit = nil
  try edit(retried, "One")
  let retriedFiles = retried.snapshot()
  await expectDone(retried, "note edited between attempts")
  let retriedChanges = await changes(retried, retriedFiles)
  expect(retriedChanges.isEmpty, "edited between attempts: \(retriedChanges)")

  // The upload is queued; the note is edited or moved elsewhere before the next attempt.
  let queued = try await fixture("changed-queued")
  for title in ["One", "Edit"] { try queued.save(title, in: "First") }
  try queued.save("Keep", in: "Second")
  AcceptingUploadStub.limit = 0
  _ = try await queued.transfer()
  AcceptingUploadStub.limit = nil
  await queued.start()
  try relocate(queued, "One", to: "Second")
  try edit(queued, "Edit")
  let queuedFiles = queued.snapshot()
  await expectDone(queued, "note changed while queued")
  let queuedChanges = await changes(queued, queuedFiles).filter { !$0.contains("_cloud.") }
  expect(queuedChanges.isEmpty, "changed while queued: \(queuedChanges)")
  expect(
    queued.uploaded() == ["First/Edit", "Second/Keep", "Second/One"], "changed while queued: \(queued.uploaded())")

  // A renamed directory keeps its cloud subfolder although a new one took its former name.
  let renamed = try await fixture("renamed")
  try renamed.save("Old", in: "A")
  _ = try await renamed.transfer()
  try signOut(renamed)
  try fm.moveItem(at: renamed.notes.appendingPathComponent("A"), to: renamed.notes.appendingPathComponent("B"))
  try renamed.save("New", in: "A")
  _ = try? await comeBack(renamed, true)
  expect(renamed.asked.map(\.key) == ["duplicate:A"], "renamed: \(renamed.asked.map(\.key))")
  expect(renamed.uploaded() == ["A/Old"], "renamed: \(renamed.uploaded())")
  // Sync gives directories the server's names, so B is renamed, but nothing ends up among the notes of the new A.
  let fresh = renamed.snapshot().filter { $0.key == "A" || $0.key.hasPrefix("A/") }
  let old = renamed.snapshot()["B/" + URL(fileURLWithPath: renamed.record("Old").file).lastPathComponent]
  _ = await changes(renamed, [:])
  let settled = renamed.snapshot()
  expect(
    settled.filter { $0.key == "A" || $0.key.hasPrefix("A/") } == fresh
      && settled.filter { $0.value == old && $0.key.hasSuffix(".md") }.count == 1, "renamed: \(settled.keys.sorted())")

  // An unrecognized note pasted into the file of a session that is already in the cloud.
  let pasted = try await fixture("pasted")
  try pasted.save("One")
  _ = try await pasted.transfer()
  try signOut(pasted)
  let host = URL(fileURLWithPath: pasted.record("One").file)
  let tag = readSessionTag(host)!
  try
    (try String(contentsOf: host, encoding: .utf8)
    + "\n\n---\n\n# Pasted\n\n![Screenshot 1](<assets/2026-01-01 Pasted-1.png>)\n").write(
      to: host, atomically: false, encoding: .utf8)
  expect(readSessionTag(host) == tag, "pasted: tag lost")
  _ = try? await comeBack(pasted, false)
  expect(pasted.asked.map(\.path) == [host.lastPathComponent + " › Pasted"], "pasted: \(pasted.asked.map(\.key))")

  // A block copied inside one file.
  let doubled = try await fixture("doubled", combined: true)
  try doubled.save("A")
  let block = try doubled.text("All.md")
  try doubled.write(block + "\n\n---\n\n" + block.replacingOccurrences(of: "A text", with: "Other text"), "All.md")
  _ = try? await doubled.transfer(false)
  expect(
    doubled.asked.map(\.key) == ["unrecognized:All.md › A"] || doubled.uploaded().count == 2,
    "doubled: \(doubled.asked.map(\.key)) \(doubled.uploaded())")

  // Consent is for one transfer.
  let consent = try await fixture("consent")
  try consent.save("One")
  try consent.directory("a:b")
  _ = try await consent.transfer(true)
  let plan = try Data(contentsOf: try fm.contentsOfDirectory(at: consent.plans, includingPropertiesForKeys: nil)[0])
  expect(!String(decoding: plan, as: UTF8.self).contains("accepted"), "consent kept after the transfer")

  // The directory of one session inside a combined folder keeps its file and images.
  let own = try await fixture("own-combined", combined: true)
  let ownName = UUID().uuidString.lowercased()
  try own.save("Root")
  try own.save("Own", in: ownName)
  let ownFiles = own.snapshot().filter { $0.key.hasPrefix(ownName) }
  await expectDone(own, "own directory in a combined folder")
  let ownChanges = await changes(own, own.snapshot())
  let ownAfter = own.snapshot()
  expect(
    ownChanges.allSatisfy { ["All.md", "All_cloud.md"].contains($0) || $0.hasPrefix("assets/") },
    "own directory: \(ownChanges)")
  expect(ownFiles.allSatisfy { ownAfter[$0.key] == $0.value }, "own directory: \(ownChanges)")
  expect(own.uploaded() == ["Own", "Root"], "own directory: \(own.uploaded())")

  // The folder's disk is not connected: an empty listing is not an empty folder.
  let away = try await fixture("away")
  try away.save("One")
  AcceptingUploadStub.limit = 0
  _ = try await away.transfer()
  let parked = away.base.appendingPathComponent("elsewhere")
  try fm.moveItem(at: away.notes, to: parked)
  await FolderTransfers(directory: away.plans).resume(library: away.library, folders: away.folders, local: away.local)
  expect(away.folders.migratedLocalIDs.isEmpty, "missing folder finished in the background")
  let first = FolderTransfers(directory: away.base.appendingPathComponent("transfers-first"))
  let firstDone = (try? await first.move(away.local[0], to: away.target, library: away.library, folders: away.folders))
  expect(firstDone != true, "missing folder finished at once")
  try fm.moveItem(at: parked, to: away.notes)
  AcceptingUploadStub.limit = nil
  await away.start()
  // The same as after a start of the app: continues alone, or leaves a message when it needs the user.
  try away.directory("a:b")
  let resumed = FolderTransfers(directory: away.plans)
  await resumed.resume(library: away.library, folders: away.folders, local: away.local)
  expect(
    away.folders.migratedLocalIDs.isEmpty
      && away.folders.messages == [LF("cloud.transfers.waitingForDecision", "Notes")],
    "resume without the user: \(away.folders.messages)")
  try fm.removeItem(at: away.notes.appendingPathComponent("a:b"))
  await resumed.resume(library: away.library, folders: away.folders, local: away.local)
  await resumed.resume(library: away.library, folders: away.folders, local: away.local)
  expect(!away.folders.migratedLocalIDs.isEmpty && away.uploaded() == ["One"], "resume: \(away.uploaded())")

  // Back in the former folder: an unreadable copy of a cloud note and an empty subfolder next to cloud notes.
  let extra = try await fixture("extra")
  try extra.save("One", in: "Bugs")
  _ = try await extra.transfer()
  try signOut(extra)
  let source = URL(fileURLWithPath: extra.record("One").file)
  try fm.copyItem(at: source, to: try extra.directory("Copies").appendingPathComponent("One.md"))
  try extra.directory("Bugs/New")
  _ = try? await comeBack(extra, true)
  expect(extra.asked.map(\.key) == ["missingImage:Copies/One.md › One"], "extra: \(extra.asked.map(\.key))")
  expect(extra.tree.map(\.name).sorted().contains("New"), "extra: \(extra.tree.map(\.name))")

  // The same block pasted right below, without a separator.
  let below = try await fixture("below", combined: true)
  try below.save("A")
  let single = try below.text("All.md")
  try below.write(single + "\n\n" + single.replacingOccurrences(of: "A text", with: "Other text"), "All.md")
  _ = try? await below.transfer(false)
  expect(!below.asked.isEmpty || below.uploaded().count == 2, "below: \(below.uploaded())")

  // The user learns that the edit made during the move is not in the cloud.
  let told = try await fixture("told")
  try told.save("One")
  AcceptingUploadStub.limit = 0
  _ = try await told.transfer()
  AcceptingUploadStub.limit = nil
  await told.start()
  try edit(told, "One")
  await expectDone(told, "edited while queued")
  expect(told.folders.messages.contains { $0.contains("One") }, "edit not reported: \(told.folders.messages)")

  assert(broken.isEmpty, "\n" + broken.joined(separator: "\n"))
  print(
    "PASS: folder transfer finishes after notes were deleted, edited, moved or copied and directories renamed between attempts, without a silent omission"
  )

  // Issue #261: the cloud folder of an unfinished move is never offered or given another directory.
  let moving = try await fixture("moving")
  try moving.save("One")
  let parent = moving.base.appendingPathComponent("parent")
  try fm.createDirectory(at: parent, withIntermediateDirectories: true)
  let savedRoot = FolderDialogs.cloudRoot
  FolderDialogs.cloudRoot = parent
  defer { FolderDialogs.cloudRoot = savedRoot }
  var plans = FolderTransfers(directory: moving.plans)
  func offered() -> [UUID] {
    FolderDialogs.unmappedFolders(moving.folders, transfers: plans).compactMap(\.cloudFolderID)
  }
  assert(offered() == [moving.folderID] && plans.target(of: moving.local[0], folders: moving.folders) == nil)
  // The cloud folder exists, its plan is not written yet.
  assert(FolderDialogs.begin([moving.local[0].id]))
  assert(offered().isEmpty, "offered before the move started")
  FolderDialogs.end([moving.local[0].id])
  AcceptingUploadStub.limit = 0
  let waits = try await moving.transfer()
  assert(!waits)
  for run in ["after an outage", "after a restart"] {
    assert(offered().isEmpty, "offered " + run)
    assert(
      plans.target(of: moving.local[0], folders: moving.folders)?.cloudFolderID == moving.folderID, "not shown " + run)
    await FolderDialogs.mapUnmapped(folders: moving.folders, transfers: plans)
    assert(moving.target.folder.isEmpty, "assigned silently " + run)
    for assign in [
      { try moving.folders.setFolder(moving.target, path: parent.path + "/Own", transfers: plans) },
      { try FolderDialogs.assign([moving.target], root: parent, folders: moving.folders, transfers: plans) },
    ] {
      do {
        try assign()
        assertionFailure("assigned " + run)
      } catch { assert(error.localizedDescription == L("cloud.transfers.folderMoveRunning"), "\(error)") }
    }
    await moving.start()
    plans = FolderTransfers(directory: moving.plans)
  }
  // Without its local folder nothing continues the move, so the cloud folder is offered like any other.
  let kept = moving.local
  moving.local = []
  assert(offered() == [moving.folderID])
  moving.local = kept
  AcceptingUploadStub.limit = nil
  await plans.resume(library: moving.library, folders: moving.folders, local: moving.local)
  assert(moving.uploaded() == ["One"], "\(moving.uploaded()) \(moving.folders.lastError ?? "")")
  assert(moving.target.folder == moving.notes.path, "directory: " + moving.target.folder)
  assert(plans.target(of: moving.local[0], folders: moving.folders) == nil, "a finished move still shown")
  print("PASS: the target of an unfinished folder move is not offered or given another directory, also after a restart")

  // An outage in the middle of a move opens no message (a modal one would crash here) and the next pass finishes it.
  let outage = try await fixture("outage")
  try outage.save("One")
  _ = try await outage.transfer()
  let stopped = try outage.folders.stopSync(outage.target)!
  let back = FolderTransfers(directory: outage.base.appendingPathComponent("transfers-back"))
  try outage.save("Two", in: "Bugs")
  outage.createLimit = -1
  let accepted = await FolderDialogs.resumeSync(
    stopped, folders: outage.folders, library: outage.library, transfers: back, confirm: { true })
  assert(accepted && !outage.folders.isStopped(stopped) && FolderDialogs.working.isEmpty)
  assert(outage.folders.lastError != nil && back.target(of: stopped, folders: outage.folders) != nil)
  outage.createLimit = nil
  AcceptingUploadStub.limit = 0
  let again = try await FolderDialogs.untilRetry(stopped, folders: outage.folders, transfers: back) {
    try await outage.folders.repair(stopped, library: outage.library, transfers: back)
  }
  assert(!again && back.target(of: stopped, folders: outage.folders) != nil)
  AcceptingUploadStub.limit = nil
  await outage.start()
  await back.resume(library: outage.library, folders: outage.folders, local: outage.local)
  assert(outage.uploaded() == ["Bugs/Two", "One"], "\(outage.uploaded()) \(outage.folders.lastError ?? "")")
  assert(outage.target.folder == outage.notes.path, "directory: " + outage.target.folder)
  assert(back.target(of: stopped, folders: outage.folders) == nil, "a finished reconnection still shown")
  // An error that a retry cannot fix is still reported.
  do {
    _ = try await FolderDialogs.untilRetry(stopped, folders: outage.folders, transfers: back) {
      throw CloudFailure("refused", status: 403)
    }
    assertionFailure("refusal not reported")
  } catch { assert(error.localizedDescription == "refused") }
  print("PASS: a folder move interrupted by an outage continues without confirming a message")
  try await editedWhileMovingTests(fixture)
  try await finishedMoveTests(fixture)
  try await mergedSettingsTests(fixture)
}

/// Issue #265: settings of the local folder edited while its move waits are taken over and the move goes on.
@MainActor private func editedWhileMovingTests(_ fixture: (String, Bool) async throws -> TransferFixture) async throws {
  /// The next run of the app with a working server; the move goes on by itself.
  func resume(_ f: TransferFixture) async {
    AcceptingUploadStub.limit = nil
    await f.start()
    let plans = FolderTransfers(directory: f.plans)
    assert(plans.target(of: f.local[0], folders: f.folders)?.cloudFolderID == f.folderID, "the edit ended the move")
    assert(FolderDialogs.unmappedFolders(f.folders, transfers: plans).isEmpty, "offered after the edit")
    await plans.resume(library: f.library, folders: f.folders, local: f.local)
    assert(
      f.folders.migratedLocalIDs == [f.local[0].id] && f.target.folder == f.local[0].folder,
      "not finished: \(f.folders.lastError ?? "")")
  }
  func edit(_ f: TransferFixture, _ change: (inout Topic) -> Void) {
    let previous = f.local[0]
    change(&f.local[0])
    rerenderFolder(f.local[0], previous: previous)
  }
  let policies = CloudContextPolicies.defaults
  let suite = "sn-edited-while-moving-" + UUID().uuidString
  CloudContextPolicies.defaults = UserDefaults(suiteName: suite)!
  defer {
    CloudContextPolicies.defaults.removePersistentDomain(forName: suite)
    CloudContextPolicies.defaults = policies
  }

  /// The app's conflict copies after a move and two syncs.
  func copies(_ f: TransferFixture) async -> [String] {
    await f.folders.refresh(f.c)
    await f.folders.refresh(f.c)
    return f.snapshot().keys.filter { $0.contains("_cloud") }.sorted()
  }
  // A cloud folder the move created, for separate notes and for one file; then one that existed before,
  // without settings and with settings of its own.
  for (combined, earlier, created) in [
    (false, false, true), (true, false, true), (false, false, false), (true, true, false),
  ] {
    func prepared(_ name: String) async throws -> TransferFixture {
      let f = try await fixture("\(name)-\(combined)-\(earlier)-\(created)", earlier)
      f.local[0].combined = combined
      return f
    }
    func change(_ topic: inout Topic) {
      topic.name = "Renamed"
      topic.detail = "New description"
      topic.markdownTemplate = "## {title}\n\nNew template\n\n{screenshots}\n\n{text}"
      topic.contextPolicy = ContextPolicy()
      topic.contextPolicy!.includeNetwork = false
      topic.contextPolicy!.includeBodies = true
    }
    // What a move of a folder edited beforehand leaves behind.
    let control = try await prepared("control")
    change(&control.local[0])
    for title in ["One", "Two", "Three"] { try control.save(title) }
    let plain = try await control.transfer(created: created)
    assert(plain)
    await FolderDialogs.adoptSettings(
      control.local[0], target: control.target, folders: control.folders,
      transfers: FolderTransfers(directory: control.plans))
    let expected = await copies(control)

    let f = try await prepared("settings")
    for title in ["One", "Two", "Three"] { try f.save(title) }
    CloudContextPolicies.set(ContextPolicy(), for: f.folderID)
    // One note is in the cloud, two wait in the queue.
    AcceptingUploadStub.limit = 1
    let waits = try await f.transfer(created: created)
    assert(!waits && f.uploaded().count == 1)
    edit(f, change)
    assert(previousText(f).contains("New template"), "the template was not applied")
    await resume(f)
    assert(f.uploaded() == ["One", "Three", "Two"], "\(f.uploaded())")
    // Only a folder the move created takes over the settings; an earlier one keeps its own, also empty ones.
    assert(f.target.name == (created ? "Renamed" : "Notes"), f.target.name)
    assert(f.target.detail == (created ? "New description" : "") && f.target.combined == combined, f.target.detail)
    assert(f.target.markdownTemplate == (created ? f.local[0].markdownTemplate : nil))
    let policy = CloudContextPolicies.policy(f.folderID)
    assert(policy.enabled && !policy.includeNetwork && !policy.includeBodies, "\(policy)")
    // The refused part of the context and settings that stay are reported, no note counts as edited.
    let kept = created ? [] : [keptSettings("Notes", "Name", "Description", "Templates")]
    assert(f.folders.messages == [LF("cloud.transfers.contextChanged", "Renamed")] + kept, "\(f.folders.messages)")
    let left = await copies(f)
    // The earlier folder does not take the new template, so its version of the one file goes next to the local one.
    assert(expected.isEmpty && left == (earlier ? ["All_cloud.md"] : []), "\(combined) \(earlier): \(left) \(expected)")
    let titles = try previousSessions(for: f.target).map(\.title).sorted()
    assert(titles == ["One", "Three", "Two"], "\(titles)")
  }

  // A created folder has the user's default templates and is still renamed, unless it got another name on the web.
  // The plan of an older version does not know who created the folder, so the name stays.
  for (name, result) in [("defaults", "Renamed"), ("web-name", "Web"), ("older-plan", "Notes")] {
    let f = try await fixture(name, false)
    if name == "defaults" { f.settings = ["markdown_template": "## {title}\n\n{screenshots}\n\n{text}"] }
    await f.folders.refresh(f.c)
    try f.save("One")
    AcceptingUploadStub.limit = 0
    let waits = try await f.transfer(created: true)
    assert(!waits)
    if name == "web-name" { f.settings = ["name": "Web", "revision": "2"] }
    if name == "older-plan" { try dropPlanKey(f, "created") }
    edit(f) { $0.name = "Renamed" }
    await resume(f)
    assert(f.uploaded() == ["One"] && f.target.name == result, "\(name): \(f.uploaded()) \(f.target.name)")
    let kept = result == "Renamed" ? [] : [keptSettings(result, "Name")]
    assert(f.folders.messages == kept, "\(name): \(f.folders.messages)")
  }

  // The directory was moved, one note has no session ID: nothing goes twice.
  let moved = try await fixture("moved-directory", false)
  for title in ["One", "Plain"] { try moved.save(title) }
  let plain = moved.record("Plain")
  try fm.removeItem(atPath: plain.file)
  SessionIndex.shared.remove(plain)
  // The oldest format, recognized without the index.
  let image = "![Screenshot 1](<assets/" + plain.images[0] + ">)"
  try moved.write("# Plain\n\n## Screenshot\n\n" + image + "\n\n## Comment\n\nPlain text\n", "Plain.md")
  AcceptingUploadStub.limit = 1
  _ = try await moved.transfer()
  let elsewhere = moved.base.appendingPathComponent("elsewhere")
  try fm.moveItem(at: moved.notes, to: elsewhere)
  edit(moved) { $0.folder = elsewhere.path }
  await resume(moved)
  assert(moved.uploaded() == ["One", "Plain"] && moved.folders.messages.isEmpty, "\(moved.uploaded())")

  // Another directory chosen, the old one stays: its notes are not lost and the user is told.
  let other = try await fixture("other-directory", false)
  try other.save("One")
  AcceptingUploadStub.limit = 0
  _ = try await other.transfer()
  let files = other.snapshot()
  edit(other) { $0.folder = other.base.appendingPathComponent("other").path }
  await resume(other)
  assert(other.uploaded() == ["One"] && other.snapshot() == files, "\(other.uploaded())")
  assert(other.folders.messages == [LF("cloud.transfers.directoryChanged", "Notes", other.notes.path)])

  // A copy shares the session ID with its original; rendering the original again does not make a third note.
  let copied = try await fixture("copied-template", false)
  try copied.save("One")
  let original = URL(fileURLWithPath: copied.record("One").file)
  try fm.copyItem(at: original, to: copied.notes.appendingPathComponent("Copy.md"))
  AcceptingUploadStub.limit = 0
  _ = try await copied.transfer()
  edit(copied) { $0.markdownTemplate = "## {title}\n\nNew template\n\n{screenshots}\n\n{text}" }
  await resume(copied)
  assert(copied.uploaded() == ["One", "One"], "\(copied.uploaded())")

  // Edited while the upload runs: that attempt does not finish with the old settings.
  let during = try await fixture("during-upload", false)
  try during.save("One")
  during.library.didChange = { during.local[0].detail = "Edited" }
  let finished = try await during.transfer(created: true)
  assert(!finished && during.folders.migratedLocalIDs.isEmpty, "finished with the old settings")
  during.library.didChange = nil
  await resume(during)
  assert(during.uploaded() == ["One"] && during.target.detail == "Edited", "\(during.target)")

  // Edited while the running move asks about something new: the same, and the answer is not asked for again.
  let asking = try await fixture("during-question", false)
  try asking.save("One")
  asking.library.didChange = { _ = try? asking.directory("a:b") }
  let answered = try await FolderTransfers(directory: asking.plans).move(
    asking.local[0], to: asking.target, created: true, library: asking.library, folders: asking.folders
  ) { problems in
    assert(problems.map(\.key) == ["name:a:b"], "\(problems.map(\.key))")
    asking.local[0].detail = "Edited"
    return true
  }
  assert(!answered && asking.folders.migratedLocalIDs.isEmpty, "finished with the settings from before the question")
  asking.library.didChange = nil
  await resume(asking)
  assert(asking.uploaded() == ["One"] && asking.target.detail == "Edited", "\(asking.target)")
  assert(asking.folders.messages.isEmpty, "\(asking.folders.messages)")
  try await globalContextWhileMovingTests(fixture, resume)
  print("PASS: a folder edited while its move waits is taken over: nothing goes twice, is lost or left out silently")
}
/// The global context setting changes also the folder whose move waits. A part switched off is off in the cloud folder too,
/// one switched on goes there only after "Apply everywhere".
@MainActor private func globalContextWhileMovingTests(
  _ fixture: (String, Bool) async throws -> TransferFixture, _ resume: (TransferFixture) async -> Void
) async throws {
  defer { setGlobalContext(everyPart) }
  var without = everyPart
  without.includeNetwork = false
  without = without.normalized
  for (name, before, after, everywhere) in [
    ("off", everyPart, without, false), ("on", without, everyPart, false), ("everywhere", without, everyPart, true),
  ] {
    setGlobalContext(before)
    let f = try await fixture("global-context-" + name, false)
    for title in ["One", "Two"] { try f.save(title) }
    f.local[0].contextPolicy = before
    CloudContextPolicies.set(before, for: f.folderID)
    AcceptingUploadStub.limit = 1
    let waits = try await f.transfer()
    assert(!waits)
    try GlobalContext.save(
      after, everywhere: everywhere, local: f.local, cloud: f.folders.topics, storeLocal: { f.local = $0 })
    assert(f.local[0].contextPolicy?.includeNetwork == after.includeNetwork)
    await resume(f)
    assert(f.uploaded() == ["One", "Two"], "\(name): \(f.uploaded())")
    assert(CloudContextPolicies.effective(f.folderID).includeNetwork == everywhere, name)
    let told = name == "on" ? [LF("cloud.transfers.contextChanged", "Notes")] : []
    assert(f.folders.messages == told, "\(name): \(f.folders.messages)")
  }
}
/// A plan as an older version wrote it.
@MainActor private func dropPlanKey(_ f: TransferFixture, _ key: String) throws {
  for file in try fm.contentsOfDirectory(at: f.plans, includingPropertiesForKeys: nil)
  where file.pathExtension == "json" {
    var plan = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    assert(plan.removeValue(forKey: key) != nil, "not in the plan")
    try JSONSerialization.data(withJSONObject: plan).write(to: file)
  }
}
/// Signed out, kept as a local folder and signed in again: a reconnection finished earlier must not go on without asking.
@MainActor private func finishedMoveTests(_ fixture: (String, Bool) async throws -> TransferFixture) async throws {
  // The mark alone, then a plan of an older version without it; the folder unchanged and with other settings.
  for (marked, edited) in [(true, false), (true, true), (false, false), (false, true)] {
    let f = try await fixture("finished-\(marked)-\(edited)", false)
    let transfers = FolderTransfers(directory: f.plans)
    let elsewhere = FolderTransfers(directory: f.base.appendingPathComponent("no-plans"))
    func signOutAndIn(_ note: String, _ plans: FolderTransfers) async throws {
      f.signedIn = false
      f.folders.activate(nil)
      try f.folders.convertToLocal(owner: f.c.ownerID!, origin: f.c.endpoint, transfers: plans)
      if edited { f.local[0].name = note + " folder" }
      try f.save(note)
      f.signedIn = true
      await f.folders.refresh(f.c)
    }
    try f.save("One")
    let moved = try await f.transfer()
    assert(moved)
    try await signOutAndIn("Two", transfers)
    let back = try await f.folders.repair(f.folders.repairCandidates[0], library: f.library, transfers: transfers)
    assert(back && f.uploaded() == ["One", "Two"], "\(f.uploaded())")
    if !marked { try dropPlanKey(f, "finished") }
    try await signOutAndIn("Three", marked ? elsewhere : transfers)
    await transfers.resume(library: f.library, folders: f.folders, local: f.local)
    assert(f.uploaded() == ["One", "Two"], "uploaded without asking (\(marked), \(edited)): \(f.uploaded())")
    let offered = f.folders.repairCandidates
    assert(offered.count == 1 && transfers.target(of: offered[0], folders: f.folders) == nil, "not offered")
    let again = try await f.folders.repair(offered[0], library: f.library, transfers: transfers)
    assert(again && f.uploaded() == ["One", "Three", "Two"], "\(f.uploaded())")
  }
  print("PASS: a finished folder move does not go on after signing out and in again; reconnecting is offered first")
}
private func keptSettings(_ folder: String, _ names: String...) -> String {
  let keys = names.map { "cloud.transfers.setting" + $0 }
  return LF("cloud.transfers.settingsKept", folder, keys.map { L($0) }.joined(separator: ", "))
}
/// Issue #272: whose settings apply after a move.
@MainActor private func mergedSettingsTests(_ fixture: (String, Bool) async throws -> TransferFixture) async throws {
  let template = { (title: String) in "## " + title + " {title}\n\n{screenshots}\n\n{text}" }
  var shown: [String] = []
  let showMessage = FolderDialogs.showMessage
  FolderDialogs.showMessage = { shown.append($0) }
  defer { FolderDialogs.showMessage = showMessage }
  func move(_ name: String, created: Bool, _ prepare: (TransferFixture) -> Void) async throws -> TransferFixture {
    let f = try await fixture(name, false)
    prepare(f)
    await f.folders.refresh(f.c)
    try f.save("One")
    let done = try await f.transfer(created: created)
    assert(done, name)
    return f
  }
  func adopt(_ f: TransferFixture) async {
    await FolderDialogs.adoptSettings(
      f.local[0], target: f.target, folders: f.folders, transfers: FolderTransfers(directory: f.plans))
  }
  func change(_ topic: inout Topic) {
    topic.detail = "Local"
    topic.combinedFile = "Local.md"
    topic.markdownTemplate = template("Local")
    topic.defaultTitle = "Local title"
  }
  // The account's default templates came with the creation, they are not the folder's own settings.
  let new = try await move("settings-created", created: true) {
    $0.settings = ["markdown_template": template("Default"), "combined_template": "# {folderName}\n\n{sessions}\n"]
    change(&$0.local[0])
  }
  await adopt(new)
  assert(
    new.target.detail == "Local" && new.target.markdownTemplate == template("Local")
      && new.target.combinedTemplate == nil && new.target.defaultTitle == "Local title", "\(new.target)")
  assert(new.folders.messages.isEmpty, "\(new.folders.messages)")

  // Built-in templates in the local folder, unset or as the text a new folder gets: they replace the account's default ones
  // and are not a difference.
  for text in [nil, defaultMarkdownTemplate] {
    let builtIn = try await move("settings-built-in-\(text == nil)", created: true) {
      $0.settings = [
        "markdown_template": template("Default"), "combined_template": "# {folderName}\n\n{sessions}\n",
        "comment_template": "{text}", "image_template": "{image}",
      ]
      $0.local[0].markdownTemplate = text
      $0.local[0].combined = true
    }
    await adopt(builtIn)
    let cloud = builtIn.target
    assert(
      effectiveSessionTemplate(cloud.markdownTemplate ?? defaultMarkdownTemplate) == defaultMarkdownTemplate
        && cloud.combinedTemplate == nil && cloud.commentTemplate == nil && cloud.imageTemplate == nil, "\(cloud)")
    assert(builtIn.folders.messages.isEmpty, "\(text == nil): \(builtIn.folders.messages)")
  }
  assert(shown.isEmpty, "\(shown)")

  // A move finished in the background: the message is shown by itself, once, and stays in the list.
  let waiting = try await fixture("settings-background", false)
  change(&waiting.local[0])
  try waiting.save("One")
  AcceptingUploadStub.limit = 0
  let early = try await waiting.transfer()
  AcceptingUploadStub.limit = nil
  assert(!early && shown.isEmpty, "\(shown)")
  await waiting.start()
  for _ in 0..<3 {
    await FolderTransfers(directory: waiting.plans).resume(
      library: waiting.library, folders: waiting.folders, local: waiting.local)
  }
  let once = [keptSettings("Notes", "Description", "Templates", "DefaultTitle")]
  assert(shown == once && waiting.folders.messages == once, "\(shown) \(waiting.folders.messages)")

  // Changed on the web before the settings are taken over, and right when they are saved: the newer value stays.
  for late in [false, true] {
    let web = try await move("settings-web-\(late)", created: true) { change(&$0.local[0]) }
    let edit = {
      web.settings["description"] = "Web"
      web.settings["default_title"] = "Web title"
      web.settings["revision"] = "7"
      web.beforeSaving = nil
    }
    if late { web.beforeSaving = edit } else { edit() }
    await adopt(web)
    assert(
      web.target.detail == "Web" && web.target.defaultTitle == "Web title"
        && web.target.markdownTemplate == template("Local"), "\(late): \(web.target)")
    assert(
      web.folders.messages == [keptSettings("Notes", "Description", "DefaultTitle")], "\(late): \(web.folders.messages)"
    )
  }

  // The default title is saved without a revision, so the server would not refuse the older value.
  let title = try await move("settings-title", created: true) { $0.local[0].defaultTitle = "Local title" }
  title.settings["default_title"] = "Web title"
  title.settings["revision"] = "7"
  await adopt(title)
  assert(title.target.defaultTitle == "Web title", title.target.defaultTitle ?? "none")
  assert(title.settings["default_title"] as? String == "Web title", "a newer title replaced")
  assert(title.folders.messages == [keptSettings("Notes", "DefaultTitle")], "\(title.folders.messages)")

  // An existing folder keeps its settings, also empty ones; nothing is sent.
  for own in [false, true] {
    let old = try await move("settings-existing-\(own)", created: false) {
      if own { $0.settings = ["description": "Cloud", "combined": true, "default_title": "Cloud title"] }
      change(&$0.local[0])
    }
    let before = old.target
    old.beforeSaving = { assertionFailure("settings of an existing folder sent") }
    await adopt(old)
    assert(
      old.target.detail == before.detail && old.target.markdownTemplate == nil && old.target.combined == own
        && old.target.defaultTitle == (own ? "Cloud title" : nil), "\(old.target)")
    let kept =
      own
      ? keptSettings("Notes", "Description", "File", "Templates", "DefaultTitle")
      : keptSettings("Notes", "Description", "Templates", "DefaultTitle")
    assert(old.folders.messages == [kept], "\(old.folders.messages)")
  }
  // The same settings, only written differently: nothing to say.
  let same = try await move("settings-same", created: false) {
    $0.settings = ["markdown_template": defaultMarkdownTemplate]
  }
  await adopt(same)
  assert(same.folders.messages.isEmpty, "\(same.folders.messages)")

  // Reconnecting after a sign-out during which the local copy was edited.
  let back = try await move("settings-reconnected", created: false) { _ in }
  back.signedIn = false
  back.folders.activate(nil)
  try back.folders.convertToLocal(
    owner: back.c.ownerID!, origin: back.c.endpoint, transfers: FolderTransfers(directory: back.plans))
  back.local[0].name = "Offline"
  back.local[0].detail = "Offline"
  back.signedIn = true
  await back.folders.refresh(back.c)
  let done = try await back.folders.repair(
    back.folders.repairCandidates[0], library: back.library, transfers: FolderTransfers(directory: back.plans))
  assert(done && back.target.name == "Notes" && back.target.detail.isEmpty)
  assert(back.folders.messages == [keptSettings("Notes", "Name", "Description")], "\(back.folders.messages)")
  print(
    "PASS: a cloud folder the move created takes over the local settings, an existing one keeps its own and says so")
}
@MainActor private func previousText(_ f: TransferFixture) -> String {
  let files = ((try? fm.contentsOfDirectory(at: f.notes, includingPropertiesForKeys: nil)) ?? [])
  return files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined()
}

/// Clicks a button of the dialog opened by `ask`, after `work` ran under it.
@MainActor private func answer(
  _ title: String, after work: @escaping @MainActor () async throws -> Void, _ ask: @MainActor () async -> Void
) async throws {
  func buttons(_ view: NSView) -> [NSButton] {
    ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons)
  }
  var stuck = false
  // Ends a dialog that holds up the click below, and one that should not have opened at all.
  let timeout = Timer(timeInterval: 10, repeats: true) { _ in
    stuck = true
    NSApp.abortModal()
  }
  RunLoop.main.add(timeout, forMode: .modalPanel)
  defer { timeout.invalidate() }
  let click = Task { @MainActor in
    while NSApp.modalWindow == nil { try await Task.sleep(nanoseconds: 10_000_000) }
    let window = NSApp.modalWindow!
    try await work()
    assert(NSApp.modalWindow === window, "another dialog opened over the first one")
    buttons(window.contentView!).first { $0.title == title }!.performClick(nil)
  }
  await ask()
  assert(!stuck, "work stands still under the dialog, or a dialog opened that should not")
  try await click.value
}

@MainActor private final class DialogLog {
  var allowed = false
  var open = 0
  var most = 0
  var shown = 0
  /// Stands for a modal dialog: a nested loop in the modal mode.
  func show() {
    open += 1
    shown += 1
    most = max(most, open)
    let until = Date().addingTimeInterval(0.3)
    while Date() < until { RunLoop.main.run(mode: .modalPanel, before: until) }
    open -= 1
  }
}

/// Issue #264: uploads go on under a folder dialog and every answer is checked against the folders as they are then.
@MainActor private func folderDialogUploads() async throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-folder-dialogs-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [AcceptingUploadStub.self]
  let saved = (CloudTransport.shared.session, CloudTransport.shared.transferSession)
  CloudTransport.shared.session = URLSession(configuration: config)
  CloudTransport.shared.transferSession = CloudTransport.shared.session
  let parent = FolderDialogs.cloudRoot
  FolderDialogs.cloudRoot = nil
  defer {
    FolderDialogs.cloudRoot = parent
    (CloudTransport.shared.session, CloudTransport.shared.transferSession) = saved
    SessionIndex.shared = previousIndex
    try? fm.removeItem(at: root)
  }

  // Under the question where to keep a cloud folder, a move uploads a note and gives the folder its directory.
  let f = try await TransferFixture(root.appendingPathComponent("dialog"))
  try f.save("One")
  let plans = FolderTransfers(directory: f.plans)
  try await answer(L("common.eachSeparatelyEllipsis")) {
    let done = try await f.transfer()
    assert(done && f.uploaded() == ["One"], "\(f.uploaded())")
  } _: {
    await FolderDialogs.mapUnmapped(folders: f.folders, transfers: plans)
  }
  assert(f.target.folder == f.notes.path, "directory: " + f.target.folder)

  // A deletion that joins the batch while the question is open is never confirmed with it.
  let index = SessionIndex.shared
  let one = f.record("One")
  for held in [true, false] {
    func ask() async {
      if held {
        await FolderDialogs.resolveHeld(folders: f.folders)
      } else {
        await FolderDialogs.confirmDeletes(folders: f.folders)
      }
    }
    func waiting(_ record: SessionRecord) -> SessionRecord {
      var record = record
      record.held = held ? true : nil
      record.askDelete = held ? nil : true
      return record
    }
    func states() -> [Bool] { index.all.filter(\.isCloud).map { $0.confirmed == true } }
    // The refresh after an answer uses the shared (signed-out) library.
    f.folders.activate(f.c)
    index.put(waiting(one))
    var two = waiting(one)
    two.id = UUID().uuidString.lowercased()
    try await answer(L("cloud.folderDialogs.moveTrash")) {
      index.put(two)
    } _: {
      await ask()
    }
    assert(states() == [false, false], "confirmed without asking: \(states())")
    try await answer(L("cloud.folderDialogs.moveTrash")) {
    } _: {
      await ask()
    }
    assert(states() == [true, true], "not confirmed: \(states())")
    index.remove(two)
    index.put(one)
  }

  // One dialog at a time, and none while the caller does not allow it (a capture is running).
  let log = DialogLog()
  async let first: Void = showModal { log.show() }
  while log.open == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
  async let second: Void = showModal { log.show() }
  _ = await (first, second)
  assert(log.shown == 2 && log.most == 1, "\(log.most) dialogs at once")
  let later = Task { @MainActor in
    await FolderDialogs.$allowed.withValue({ log.allowed }) { await showModal { log.show() } }
  }
  try await Task.sleep(nanoseconds: 700_000_000)
  assert(log.shown == 2, "a dialog opened when not allowed")
  log.allowed = true
  await later.value
  assert(log.shown == 3)

  // A message or a dialog the refresh did not open does not hold it up either.
  let app = AppDelegate()
  try await answer("OK") {
    app.refreshCloudFolders()
    assert(app.nextFolderRefresh > Date(), "no refresh under a message")
    try await Task.sleep(nanoseconds: 300_000_000)
  } _: {
    notifyLater("Message")
    let until = Date().addingTimeInterval(15)
    while NSApp.modalWindow == nil, Date() < until { try? await Task.sleep(nanoseconds: 10_000_000) }
    while NSApp.modalWindow != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
  }

  // The local folder edited between the dialogs of its move.
  for created in [true, false] {
    let f = try await TransferFixture(root.appendingPathComponent("edited-\(created)"))
    let source = f.local[0]
    var agreed = ContextPolicy()
    agreed.includeNetwork = false
    CloudContextPolicies.set(agreed, for: f.folderID)
    var latest = source
    latest.name = "Renamed"
    latest.contextPolicy = ContextPolicy()
    latest.contextPolicy!.includeConsole = false
    await FolderDialogs.applyEdits(source, latest, to: f.target, created: created, folders: f.folders)
    assert(f.target.name == (created ? "Renamed" : "Notes"), f.target.name)
    var expected = agreed
    expected.includeConsole = false
    assert(CloudContextPolicies.policy(f.folderID) == expected, "\(CloudContextPolicies.policy(f.folderID))")
  }
}

/// On the real main thread with a running loop: the dialogs are real windows.
@MainActor func folderDialogUploadTests() {
  var done = false
  Task { @MainActor in
    do { try await folderDialogUploads() } catch { fatalError("\(error)") }
    done = true
  }
  let until = Date().addingTimeInterval(90)
  while !done && Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
  assert(done, "folder dialogs did not finish")
  print(
    "PASS: uploads go on under a folder dialog, one opens at a time and an answer applies only to what it was about")
}
