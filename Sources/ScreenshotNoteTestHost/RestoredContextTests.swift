import Foundation

@testable import ScreenshotNoteKit

/// Context files go to the local trash and back with their image; notes left broken by older versions are repaired (#262).
@MainActor func restoredContextTests() async throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-restored-context-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  defer { SessionIndex.shared = previousIndex }
  @MainActor struct Note {
    let f: NotFoundFixture
    let id: UUID
    let stem: String
    var assets: URL { f.base.appendingPathComponent("assets") }
    var trash: URL { f.base.appendingPathComponent(".trash/assets") }
    var markdown: URL { f.base.appendingPathComponent(stem + ".md") }
    var cloudCopy: URL { f.base.appendingPathComponent(stem + "_cloud.md") }
    func context(_ assets: URL, _ suffix: String = "-1") -> [URL] { assetContextFiles(assets, stem + suffix + ".png") }
    func names(_ directory: URL) -> [String] {
      ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }
    func text(_ file: URL) -> String { (try? String(contentsOf: file, encoding: .utf8)) ?? "" }
    /// The note is renamed on the web.
    func rename() {
      f.titles[id] = "Nový název"
      f.stamps[id] = "t2"
    }
    /// The next syncs do not download the note again.
    func settled() async -> Bool {
      let downloads = f.detailHits.count
      await f.scan()
      await f.scan()
      return f.detailHits.count == downloads && f.store.lastError == nil
    }
  }
  func note(_ name: String) async throws -> Note {
    let directory = root.appendingPathComponent(name)
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    SessionIndex.shared = SessionIndex(file: directory.appendingPathComponent("index.json"))
    let f = try NotFoundFixture(directory, count: 1)
    f.kinds = ["context", "har"]
    try await f.start()
    let note = Note(f: f, id: f.ids[0], stem: f.file(f.ids[0]).deletingPathExtension().lastPathComponent)
    assert(note.names(note.assets) == ["-1.context.json", "-1.har", "-1.png"].map { note.stem + $0 })
    return note
  }
  let original = ["-1.context.json", "-1.har", "-1.png"]
  /// The note as older versions left it after a restore: the image renamed, its context under the old name, a _cloud.md.
  func broken(_ name: String) async throws -> Note {
    let n = try await note(name)
    var record = n.f.record(n.id)!
    let old = n.stem + "-1"
    let new = old + " 2"
    try fm.moveItem(
      at: n.assets.appendingPathComponent(old + ".png"), to: n.assets.appendingPathComponent(new + ".png"))
    let text = rewriteImageLinks(n.text(n.markdown), order: record.images, rename: [old + ".png": new + ".png"])
    try text.write(to: n.markdown, atomically: true, encoding: .utf8)
    writeSessionTag(n.markdown, record.id)
    record.images = [new + ".png"]
    record.notes = [new + ".png": ""]
    for ext in ["png", "context.json", "har"] {
      record.files["assets/" + new + "." + ext] = record.files.removeValue(forKey: "assets/" + old + "." + ext)
    }
    record.files[n.stem + ".md"] = sessionFingerprint(Data(text.utf8))
    try "cloud version".write(to: n.cloudCopy, atomically: true, encoding: .utf8)
    record.cloudCopy = sessionFingerprint(Data("cloud version".utf8))
    SessionIndex.shared.put(record)
    n.rename()
    return n
  }

  // Trash and restore on the web, with a new title.
  var n = try await note("restore")
  n.f.states[n.id] = "trashed"
  await n.f.scan()
  assert(n.names(n.assets).isEmpty, "context left behind: \(n.names(n.assets))")
  assert(n.names(n.trash) == original.map { n.stem + $0 })
  n.rename()
  n.f.states[n.id] = "active"
  await n.f.scan()
  assert(n.names(n.assets) == original.map { n.stem + $0 } && n.names(n.trash).isEmpty, "\(n.names(n.assets))")
  assert(n.text(n.markdown).contains("Nový název") && !fm.fileExists(atPath: n.cloudCopy.path))
  var quiet = await n.settled()
  assert(quiet, "a restored note is downloaded again")

  // Permanently deleted: an untouched context goes with the image, one edited by hand stays.
  n.f.states[n.id] = "trashed"
  await n.f.scan()
  try Data("mine".utf8).write(to: n.context(n.trash)[1])
  n.f.states[n.id] = "purged"
  await n.f.scan()
  assert(n.names(n.trash) == [n.stem + "-1.har"], "\(n.names(n.trash))")

  // Trashed by an older version, which left the context in assets/.
  n = try await note("left")
  n.f.states[n.id] = "trashed"
  await n.f.scan()
  for (from, to) in zip(n.context(n.trash), n.context(n.assets)) { try fm.moveItem(at: from, to: to) }
  n.f.states[n.id] = "active"
  await n.f.scan()
  assert(n.names(n.assets) == original.map { n.stem + $0 }, "\(n.names(n.assets))")
  quiet = await n.settled()
  assert(quiet && !fm.fileExists(atPath: n.cloudCopy.path))
  print("PASS: context goes to the local trash, back and away for good with its image, under the original names")

  // Already restored by an older version.
  let renamed = ["-1 2.context.json", "-1 2.har", "-1 2.png"]
  n = try await broken("broken")
  await n.f.scan()
  assert(n.names(n.assets) == renamed.map { n.stem + $0 }, "\(n.names(n.assets))")
  assert(n.text(n.markdown).contains("Nový název") && !fm.fileExists(atPath: n.cloudCopy.path))
  quiet = await n.settled()
  assert(quiet, "a repaired note is downloaded again")

  // Files edited by hand stay as they are; the missing context comes from the web.
  n = try await broken("broken-edited")
  try Data("mine".utf8).write(to: n.context(n.assets)[0])
  try "my copy".write(to: n.cloudCopy, atomically: true, encoding: .utf8)
  await n.f.scan()
  assert(n.names(n.assets) == (renamed + ["-1.context.json"]).map { n.stem + $0 }.sorted(), "\(n.names(n.assets))")
  assert(n.text(n.context(n.assets)[0]) == "mine" && n.text(n.cloudCopy) == "my copy")
  assert(n.text(n.markdown).contains("Nový název"))
  quiet = await n.settled()
  assert(quiet)

  // An edited note whose context stays missing is downloaded once, not on every sync.
  n = try await note("missing")
  let edited = n.text(n.markdown) + "\nmine\n"
  try edited.write(to: n.markdown, atomically: true, encoding: .utf8)
  for file in n.context(n.assets) { try fm.removeItem(at: file) }
  let downloads = n.f.detailHits.count
  await n.f.scan()
  assert(n.f.detailHits.count == downloads + 1 && n.text(n.markdown) == edited)
  quiet = await n.settled()
  assert(quiet, "a missing file downloads the note on every sync")
  print(
    "PASS: a note restored without its context is repaired, hand-edited files stay and a missing file is not chased")
}
