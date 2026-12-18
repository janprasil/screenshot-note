import AppKit

@testable import ScreenshotNoteKit

/// A deleted local directory of a cloud folder must not send anything to the Trash (#75).
@MainActor func missingRootTests() async throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-missing-root-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let language = AppLanguage.override
  AppLanguage.override = "cs"
  defer { AppLanguage.override = language }
  func flagged(_ f: DeletionFixture) -> Int {
    SessionIndex.shared.all.filter {
      $0.folder == f.folderID.uuidString.lowercased()
        && ($0.held == true || $0.askDelete == true || $0.missingSince != nil)
    }.count
  }
  // Deletion right after the first download (root not known yet), then a new screenshot creates the directory: before, 4× held and nothing was downloaded.
  let a = try DeletionFixture(root.appendingPathComponent("unknown-root"), count: 4, combined: false)
  try await a.start()
  try fm.removeItem(at: a.target)
  await a.scan(after: 20)
  assert(
    a.posts.isEmpty && !fm.fileExists(atPath: a.target.path) && a.store.missingRoots.count == 1
      && a.store.notices == ["Místní adresář složky Mazání chybí."])
  try fm.createDirectory(at: a.target, withIntermediateDirectories: true)
  try "# Nový\n".write(to: a.target.appendingPathComponent("Nový.md"), atomically: true, encoding: .utf8)
  assert(a.store.missingRoots.isEmpty)
  for _ in 0..<3 { await a.scan(after: 20) }
  assert(
    a.posts.isEmpty && flagged(a) == 0 && a.store.heldFolders.isEmpty && a.store.deletePrompts.isEmpty
      && a.markdowns() == 5 && !a.store.isMissing(a.store.topics[0]))
  // Known root: the deletion is reported, a recreated directory is filled, nothing is sent.
  let b = try DeletionFixture(root.appendingPathComponent("known-root"), count: 3, combined: false)
  try await b.start()
  await b.scan(after: 20)
  try fm.removeItem(at: b.target)
  await b.scan(after: 20)
  await b.scan(after: 20)
  assert(b.posts.isEmpty && !fm.fileExists(atPath: b.target.path) && b.store.notices.count == 1)
  try fm.createDirectory(at: b.target, withIntermediateDirectories: true)
  // The same identity as before (a reused inode) after disappearing is not taken as a mass deletion.
  SessionIndex.shared.setRoot(try Topics.checkedDestination(b.target.path), itemIdentity(b.target)!)
  for _ in 0..<3 { await b.scan(after: 20) }
  assert(b.posts.isEmpty && flagged(b) == 0 && b.markdowns() == 3 && b.store.notices.isEmpty)
  print(
    "PASS: deleted cloud folder directory: notice, no server calls, no held or askDelete; recreated or same-identity root downloads again"
  )
  // Download again: creates the directory and downloads everything; the server does not change.
  let c = try DeletionFixture(root.appendingPathComponent("redownload"), count: 3, combined: false)
  try await c.start()
  await c.scan(after: 20)
  try fm.removeItem(at: c.target)
  await c.scan(after: 20)
  let missing = c.store.missingRoots[0]
  try c.store.redownload(missing)
  assert(fm.fileExists(atPath: c.target.path) && c.store.missingRoots.isEmpty && !c.store.isMissing(missing))
  await c.scan(after: 20)
  await c.scan(after: 20)
  assert(c.posts.isEmpty && c.markdowns() == 3 && flagged(c) == 0)
  // Choose another directory: downloads into the new one, the old index state goes away.
  let d = try DeletionFixture(root.appendingPathComponent("relocate"), count: 2, combined: false)
  try await d.start()
  await d.scan(after: 20)
  let oldBase = try Topics.checkedDestination(d.target.path)
  try fm.removeItem(at: d.target)
  await d.scan(after: 20)
  let other = d.root.appendingPathComponent("elsewhere")
  try d.store.relocate(d.store.missingRoots[0], path: other.path)
  await d.scan(after: 20)
  await d.scan(after: 20)
  let moved = ((try? fm.contentsOfDirectory(atPath: other.path)) ?? []).filter { $0.hasSuffix(".md") }
  assert(
    d.posts.isEmpty && moved.count == 2 && SessionIndex.shared.cloudRecords(base: oldBase, folder: d.folderID).isEmpty
      && d.store.missingRoots.isEmpty && !fm.fileExists(atPath: d.target.path))
  // The other directory must not lie inside another folder.
  let e = try DeletionFixture(root.appendingPathComponent("detach"), count: 2, combined: false)
  try await e.start()
  await e.scan(after: 20)
  try fm.removeItem(at: e.target)
  await e.scan(after: 20)
  let local = Topic(
    id: "local-near", name: "Lokální", detail: "", folder: e.root.appendingPathComponent("local").path, combined: false,
    combinedFile: "Notes.md")
  do {
    try Topics.validateDestination(
      e.store.missingRoots[0], folder: URL(fileURLWithPath: local.folder + "/inner"), among: [local] + e.store.allTopics
    )
    assertionFailure("Nested relocate must fail")
  } catch {}
  // Disconnect on this Mac: no directory, no downloads, not offered for mapping.
  try e.store.detach(e.store.missingRoots[0])
  assert(e.store.topics[0].folder.isEmpty && e.store.isDetached(e.store.topics[0]) && e.store.notices.isEmpty)
  await e.scan(after: 20)
  await e.scan(after: 20)
  assert(
    e.posts.isEmpty && !fm.fileExists(atPath: e.target.path) && e.store.records[0].detached == true
      && SessionIndex.shared.all.filter { $0.folder == e.folderID.uuidString.lowercased() }.count == 2)
  // A new mapping cancels the disconnect.
  try fm.createDirectory(at: e.target, withIntermediateDirectories: true)
  try e.store.setFolder(e.store.topics[0], path: e.target.path)
  assert(!e.store.isDetached(e.store.topics[0]))
  await e.scan(after: 20)
  assert(e.markdowns() == 2 && e.posts.isEmpty)
  // A moved directory chosen as "another" keeps its index: no duplicates.
  let m = try DeletionFixture(root.appendingPathComponent("moved"), count: 3, combined: false)
  try await m.start()
  await m.scan(after: 20)
  let movedTo = m.root.appendingPathComponent("Přesunuto")
  try fm.moveItem(at: m.target, to: movedTo)
  await m.scan(after: 20)
  try m.store.relocate(m.store.missingRoots[0], path: movedTo.path)
  await m.scan(after: 20)
  await m.scan(after: 20)
  let movedFiles = ((try? fm.contentsOfDirectory(atPath: movedTo.path)) ?? []).filter { $0.hasSuffix(".md") }
  let movedBase = try Topics.checkedDestination(movedTo.path)
  assert(
    m.posts.isEmpty && movedFiles.count == 3
      && SessionIndex.shared.cloudRecords(base: movedBase, folder: m.folderID).count == 3)
  // Disconnecting does not discard the index: a new mapping to the returned directory does not download duplicates.
  let n = try DeletionFixture(root.appendingPathComponent("detach-keep"), count: 2, combined: false)
  try await n.start()
  await n.scan(after: 20)
  let parked = n.root.appendingPathComponent("parked")
  try fm.moveItem(at: n.target, to: parked)
  await n.scan(after: 20)
  try n.store.detach(n.store.missingRoots[0])
  try fm.moveItem(at: parked, to: n.target)
  try n.store.setFolder(n.store.topics[0], path: n.target.path)
  await n.scan(after: 20)
  await n.scan(after: 20)
  assert(n.posts.isEmpty && n.markdowns() == 2 && n.store.heldFolders.isEmpty)
  print(
    "PASS: missing directory actions: download again refills, another directory downloads there (a moved directory keeps its index), disconnect stops syncing and keeps the index for remapping"
  )
  // Local folder: only one the app saved into before is reported missing.
  let used = root.appendingPathComponent("local-used")
  let fresh = root.appendingPathComponent("local-fresh")
  let usedTopic = Topic(
    id: "used", name: "Použitá", detail: "", folder: used.path, combined: false, combinedFile: "Notes.md")
  let freshTopic = Topic(
    id: "fresh", name: "Nová", detail: "", folder: fresh.path, combined: false, combinedFile: "Notes.md")
  try fm.createDirectory(at: used, withIntermediateDirectories: true)
  let note = used.appendingPathComponent("Relace.md")
  try "# Relace\n".write(to: note, atomically: true, encoding: .utf8)
  SessionIndex.shared.put(
    SessionRecord(
      id: UUID().uuidString, file: SessionIndex.key(note), start: 0, length: 9, hash: "", heading: "# Relace",
      title: "Relace", comment: "", template: defaultMarkdownTemplate, images: [], notes: [:], combined: false,
      footer: "", files: [:], seen: 1))
  assert(!Topics.missingLocal(usedTopic) && !Topics.missingLocal(freshTopic))
  try fm.removeItem(at: used)
  assert(
    Topics.missingLocal(usedTopic) && !Topics.missingLocal(freshTopic) && FolderDialogs.isMissing(usedTopic)
      && !FolderDialogs.isMissing(freshTopic))
  // A disk in /Volumes that is not mounted is not created.
  assert(
    Topics.volumeMissing("/Volumes/SN-nepripojeny-" + UUID().uuidString + "/Složka") && !Topics.volumeMissing(used.path)
      && !Topics.volumeMissing("/Volumes"))
  do {
    try Topics.ensureVolume("/Volumes/SN-nepripojeny-" + UUID().uuidString + "/Složka")
    assertionFailure("Unmounted volume must fail")
  } catch {}
  print("PASS: local folder counts as missing only when the app saved sessions there before")
}

/// Folder directories must not overlap (#74).
@MainActor func nestedFolderTests() async throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-nested-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let language = AppLanguage.override
  AppLanguage.override = "cs"
  defer { AppLanguage.override = language }
  let parent = root.appendingPathComponent("Rodič")
  let child = parent.appendingPathComponent("Dítě")
  let sibling = root.appendingPathComponent("Rodič 2")
  try fm.createDirectory(at: child, withIntermediateDirectories: true)
  try fm.createDirectory(at: sibling, withIntermediateDirectories: true)
  let link = root.appendingPathComponent("odkaz")
  try fm.createSymbolicLink(at: link, withDestinationURL: parent)
  func checked(_ url: URL) -> URL { try! Topics.checkedDestination(url.path) }
  assert(
    Topics.overlaps(checked(parent), checked(parent)) && Topics.overlaps(checked(parent), checked(child))
      && Topics.overlaps(checked(child), checked(parent)))
  assert(!Topics.overlaps(checked(parent), checked(sibling)) && !Topics.overlaps(checked(sibling), checked(child)))
  // A symlink to the parent and different letter case (the default volume is case-insensitive) are the same tree.
  assert(
    Topics.overlaps(checked(link.appendingPathComponent("Dítě")), checked(parent))
      && Topics.overlaps(checked(link), checked(child)))
  let sensitive =
    (try? root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames
    == true
  if !sensitive { assert(Topics.overlaps(checked(root.appendingPathComponent("RODIČ/nové")), checked(parent))) }
  // Unicode: a decomposed c + combining caron (U+030C) is the same name.
  assert(Topics.overlaps(checked(root.appendingPathComponent("Rodic\u{30C}/jiné")), checked(parent)))
  assert(
    Topics.inside(checked(child), URL(fileURLWithPath: "/"))
      && !Topics.inside(URL(fileURLWithPath: "/"), checked(child)))
  // The folder being set up: the same directory, inside or above another folder is rejected with a clear message; next to it is not.
  let a = Topic(id: "a", name: "Projekt", detail: "", folder: parent.path, combined: false, combinedFile: "Notes.md")
  var b = Topic(id: "b", name: "Druhá", detail: "", folder: child.path, combined: false, combinedFile: "Notes.md")
  for target in [
    child, child.appendingPathComponent("hluboko"), root, parent.appendingPathComponent(".trash"),
    parent.appendingPathComponent("assets"),
  ] {
    do {
      try Topics.validateDestination(b, folder: target, among: [a])
      assertionFailure("Nested folder must fail: \(target.path)")
    } catch {
      assert(
        error.localizedDescription == "Adresář leží uvnitř složky „Projekt“ (nebo ji obsahuje). Vyber adresář mimo ni.")
    }
  }
  do {
    try Topics.validateDestination(b, folder: parent, among: [a])
    assertionFailure("Same folder must fail")
  } catch { assert(error.localizedDescription.contains("Složku už používá")) }
  try Topics.validateDestination(b, folder: sibling, among: [a])
  // Older nested configuration: saving the other folders, sync and screenshots work, the folder carries a warning.
  try Topics.validateDestinations([a, b])
  try Topics.validateDestination(b, folder: child, among: [a], nested: true)
  assert(Topics.overlapping(b, among: [a, b])?.id == "a" && Topics.overlapping(a, among: [a, b])?.id == "b")
  b.folder = sibling.path
  assert(Topics.overlapping(b, among: [a, b]) == nil)
  // The cloud parent folder must not be a folder or lie inside one; it may contain folders.
  do {
    try Topics.validateParent(child, among: [a])
    assertionFailure("Cloud root inside folder must fail")
  } catch {}
  do {
    try Topics.validateParent(parent, among: [a])
    assertionFailure("Cloud root equal to folder must fail")
  } catch {}
  try Topics.validateParent(root, among: [a])
  print(
    "PASS: folder directories may not overlap: same, ancestor, descendant, symlink, case and Unicode folding, .trash/assets, cloud parent root"
  )
  // Cloud mapping: setFolder and the parent folder reject nesting; existing nesting does not block the catalog.
  let c = cloudFixtureConnection()
  let owner = c.ownerID!
  let local = Topic(
    id: "local", name: "Lokální", detail: "", folder: parent.path, combined: false, combinedFile: "Notes.md")
  let store = CloudFolders(
    file: root.appendingPathComponent("folders.json"), connection: { c }, localTopics: { [local] })
  store.activate(c)
  let first = UUID()
  let second = UUID()
  try store.accept([
    CloudFolderRecord(id: first, name: "Cloud", owner: owner, origin: c.endpoint),
    CloudFolderRecord(id: second, name: "Druhý", owner: owner, origin: c.endpoint),
  ])
  let cloud = store.topics.first { $0.cloudFolderID == first }!
  do {
    try store.setFolder(cloud, path: child.path)
    assertionFailure("Cloud folder inside local folder must fail")
  } catch { assert(error.localizedDescription.contains("Lokální")) }
  do {
    try FolderDialogs.assign([cloud], root: parent, folders: store)
    assertionFailure("Cloud parent inside local folder must fail")
  } catch {}
  assert(store.topics.allSatisfy { $0.folder.isEmpty })
  try FolderDialogs.assign(store.topics, root: sibling, folders: store)
  assert(
    store.topics.allSatisfy {
      URL(fileURLWithPath: $0.folder).deletingLastPathComponent().lastPathComponent == "Rodič 2"
    })
  // An older nested mapping saved before: the catalog and other folders still save.
  let legacy = root.appendingPathComponent("legacy.json")
  var nestedRecord = CloudFolderRecord(id: first, name: "Cloud", owner: owner, origin: c.endpoint)
  nestedRecord.folder = child.path
  nestedRecord.accountID = owner
  try JSONEncoder().encode([
    nestedRecord, CloudFolderRecord(id: second, name: "Druhý", owner: owner, origin: c.endpoint),
  ]).write(to: legacy)
  let old = CloudFolders(file: legacy, connection: { c }, localTopics: { [local] })
  old.activate(c)
  try old.accept([
    CloudFolderRecord(id: first, name: "Cloud", owner: owner, origin: c.endpoint),
    CloudFolderRecord(id: second, name: "Druhý", owner: owner, origin: c.endpoint),
  ])
  try old.setFolder(old.topics.first { $0.cloudFolderID == second }!, path: root.appendingPathComponent("Jinde").path)
  assert(
    old.topics.first { $0.cloudFolderID == first }?.folder == child.path
      && Topics.overlapping(old.topics.first { $0.cloudFolderID == first }!, among: [local] + old.allTopics)?.id
        == "local"
  )
  print(
    "PASS: cloud mapping rejects nesting in setFolder and parent assignment; legacy nested mapping keeps the catalog and other folders saving"
  )
  // A cloud folder containing a local folder: the nested folder's files are not its own and deletion does not touch them.
  let host = root.appendingPathComponent("Host")
  let inner = host.appendingPathComponent("Vnitřní")
  try fm.createDirectory(at: inner, withIntermediateDirectories: true)
  let innerNote = inner.appendingPathComponent("Moje.md")
  try "# Moje\n".write(to: innerNote, atomically: true, encoding: .utf8)
  let hostNote = host.appendingPathComponent("Cloud.md")
  try "# Cloud\n".write(to: hostNote, atomically: true, encoding: .utf8)
  let innerTopic = Topic(
    id: "inner", name: "Vnitřní", detail: "", folder: inner.path, combined: false, combinedFile: "Notes.md")
  var hostRecord = CloudFolderRecord(id: UUID(), name: "Host", owner: owner, origin: c.endpoint)
  hostRecord.folder = host.path
  hostRecord.accountID = owner
  try JSONEncoder().encode([hostRecord]).write(to: root.appendingPathComponent("hosting.json"))
  let hosting = CloudFolders(
    file: root.appendingPathComponent("hosting.json"), connection: { c }, localTopics: { [innerTopic] })
  hosting.activate(c)
  func record(_ file: URL, cloud: Bool) -> SessionRecord {
    var r = SessionRecord(
      id: UUID().uuidString, file: SessionIndex.key(file), start: 0, length: 8, hash: "", heading: "", title: "",
      comment: "", template: defaultMarkdownTemplate, images: [], notes: [:], combined: false, footer: "", files: [:],
      seen: 1)
    if cloud {
      r.base = SessionIndex.key(checked(host))
      r.folder = hostRecord.id.uuidString.lowercased()
      r.flat = true
    }
    return r
  }
  SessionIndex.shared.put(record(hostNote, cloud: true))
  SessionIndex.shared.put(record(innerNote, cloud: false))
  assert(hosting.nestedRoots(checked(host)) == [SessionIndex.key(checked(inner))])
  let known = hosting.knownFiles(checked(host))
  assert(
    known.contains(SessionIndex.key(hostNote)) && !known.contains(SessionIndex.key(innerNote))
      && hosting.hasUnknownFiles(host.path))
  assert(!hosting.knownItems(checked(host)).contains { SessionIndex.key($0).hasPrefix(SessionIndex.key(inner)) })
  print("PASS: cloud folder containing an older nested folder never claims or deletes the nested folder's files")
}

/// Delete from the session window: the server decides (author or team owner/admin); a refusal changes nothing,
/// an accepted delete moves the local copy to .trash in both layouts.
@MainActor func windowDeleteTests() async throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-window-delete-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  for combined in [false, true] {
    let f = try DeletionFixture(root.appendingPathComponent("layout-\(combined)"), count: 2, combined: combined)
    try await f.start()
    let base = try Topics.checkedDestination(f.target.path)
    f.forbidden = [f.ids[1]]
    do {
      try await f.store.trashSession(f.ids[1], folder: f.folderID)
      assertionFailure("Someone else's session was trashed")
    } catch let failure as CloudFailure {
      assert(failure.isRoleForbidden && failure.message == L("session.deleteOnlyAuthorAdmin"))
    }
    assert(f.posts.isEmpty && SessionIndex.shared.cloud(f.ids[1], base: base)?.trashed != true)
    try await f.store.trashSession(f.ids[0], folder: f.folderID)
    assert(
      f.posts == [f.ids[0]] && SessionIndex.shared.cloud(f.ids[0], base: base)?.trashed == true
        && SessionIndex.shared.cloud(f.ids[1], base: base)?.trashed != true)
  }
  print("PASS: delete from the session window: refused delete changes nothing, own session goes to web and local Trash")
}

/// The app manages only a folder it may treat as its own: the picker accepts an empty folder or one with Screenshot Note
/// files only, and hidden items of other tools (.git, .obsidian) make a directory foreign, so it is never removed whole.
@MainActor func libraryFolderTests() throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-library-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let folder = root.appendingPathComponent("Library")
  assert(Topics.isLibraryCandidate(folder), "a missing folder is created empty")
  try fm.createDirectory(at: folder.appendingPathComponent("assets"), withIntermediateDirectories: true)
  try Data().write(to: folder.appendingPathComponent(".DS_Store"))
  assert(Topics.isLibraryCandidate(folder), "an empty folder (Finder's .DS_Store only) is accepted")
  let session = folder.appendingPathComponent("Session.md")
  try Data("# Session".utf8).write(to: session)
  writeSessionTag(session, UUID().uuidString)
  try Data("png".utf8).write(to: folder.appendingPathComponent("assets/Session-1.png"))
  try fm.createDirectory(at: folder.appendingPathComponent(".trash/assets"), withIntermediateDirectories: true)
  try Data("old".utf8).write(to: folder.appendingPathComponent(".trash/Old.md"))
  assert(Topics.isLibraryCandidate(folder), "a folder with Screenshot Note sessions only is accepted")
  assert(!hasForeignHiddenItems(folder, trash: true), "the folder's own .trash is not foreign")
  let foreign = folder.appendingPathComponent("taxes.pdf")
  try Data("pdf".utf8).write(to: foreign)
  assert(!Topics.isLibraryCandidate(folder), "a folder with other files is refused")
  try fm.removeItem(at: foreign)
  try fm.createDirectory(at: folder.appendingPathComponent(".git"), withIntermediateDirectories: true)
  assert(!Topics.isLibraryCandidate(folder), "a folder with hidden items of other tools is refused")
  assert(hasForeignHiddenItems(folder, trash: true), ".git is foreign")
  // A session subfolder with .git is not unmodified, so sync neither flattens nor deletes it.
  let directory = root.appendingPathComponent("Older")
  try fm.createDirectory(at: directory, withIntermediateDirectories: true)
  let text = Data("# Older".utf8)
  try text.write(to: directory.appendingPathComponent("Older.md"))
  let files = ["Older.md": sessionFingerprint(text)]
  assert(directoryUnmodified(directory, files), "an untouched session directory is unmodified")
  try fm.createDirectory(at: directory.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
  assert(!directoryUnmodified(directory, files), "a hidden item of another tool makes it modified")
  print(
    "PASS: library folder: picker accepts only empty or Screenshot Note folders, hidden items of other tools are foreign"
  )
}
