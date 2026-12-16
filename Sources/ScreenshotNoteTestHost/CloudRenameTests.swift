import AppKit

@testable import ScreenshotNoteKit

/// Na webu přejmenovaná cloudová složka přejmenuje na Macu i adresář, který appka pojmenovala podle ní.
@MainActor func cloudRenameTests() async throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-rename-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let c = cloudFixtureConnection()
  let owner = c.ownerID!
  // Přejmenování na webu: adresář pojmenovaný podle složky se přejmenuje i s cizími soubory, index jde s ním;
  // adresář s vlastním názvem zůstává; obsazený cíl dostane příponu.
  let renameRoot = root.appendingPathComponent("rename")
  try fm.createDirectory(at: renameRoot, withIntermediateDirectories: true)
  let moving = CloudFolders(
    file: root.appendingPathComponent("rename.json"), connection: { c }, localTopics: { [] },
    request: { _, _, _, _ in throw CloudFailure.invalid })
  moving.activate(c)
  let auto = UUID()
  let custom = UUID()
  let taken = UUID()
  try moving.accept([
    CloudFolderRecord(id: auto, name: "Klient", owner: owner, origin: c.endpoint),
    CloudFolderRecord(id: custom, name: "Interní", owner: owner, origin: c.endpoint),
    CloudFolderRecord(id: taken, name: "Staré", owner: owner, origin: c.endpoint),
  ])
  try FolderDialogs.assign(moving.topics.filter { $0.cloudFolderID != custom }, root: renameRoot, folders: moving)
  let customDir = renameRoot.appendingPathComponent("Interní")
  try fm.createDirectory(at: customDir, withIntermediateDirectories: true)
  try moving.setFolder(moving.topics.first { $0.cloudFolderID == custom }!, path: customDir.path)
  let autoDir = renameRoot.appendingPathComponent("Klient")
  for name in ["Klient", "Staré"] {
    try fm.createDirectory(at: renameRoot.appendingPathComponent(name), withIntermediateDirectories: true)
  }
  try "video".write(to: autoDir.appendingPathComponent("Záznam.mov"), atomically: true, encoding: .utf8)
  let sessionFile = autoDir.appendingPathComponent("Relace/Relace.md")
  try fm.createDirectory(at: sessionFile.deletingLastPathComponent(), withIntermediateDirectories: true)
  try "# Relace".write(to: sessionFile, atomically: true, encoding: .utf8)
  var indexed = SessionRecord(
    id: UUID().uuidString, file: SessionIndex.key(sessionFile), start: 0, length: 8, hash: "", heading: "# Relace",
    title: "Relace", comment: "", template: defaultMarkdownTemplate, images: [], notes: [:], combined: false,
    footer: "", files: [:], seen: 1)
  indexed.base = SessionIndex.key(autoDir)
  indexed.folder = auto.uuidString.lowercased()
  SessionIndex.shared.put(indexed)
  try fm.createDirectory(at: renameRoot.appendingPathComponent("Nové"), withIntermediateDirectories: true)
  try moving.accept([
    CloudFolderRecord(id: auto, name: "Klient 2026", owner: owner, origin: c.endpoint),
    CloudFolderRecord(id: custom, name: "Interní tým", owner: owner, origin: c.endpoint),
    CloudFolderRecord(id: taken, name: "Nové", owner: owner, origin: c.endpoint),
  ])
  let renamedDir = renameRoot.appendingPathComponent("Klient 2026")
  assert(
    moving.topics.first { $0.cloudFolderID == auto }?.folder == renamedDir.path, "Renamed folder follows the directory")
  assert(
    fm.fileExists(atPath: renamedDir.appendingPathComponent("Záznam.mov").path) && !fm.fileExists(atPath: autoDir.path),
    "Foreign files move with the directory")
  assert(
    SessionIndex.shared.all.contains {
      $0.file == SessionIndex.key(renamedDir.appendingPathComponent("Relace/Relace.md"))
        && $0.base == SessionIndex.key(renamedDir)
    }, "Index follows the renamed directory")
  assert(
    moving.topics.first { $0.cloudFolderID == custom }?.folder == customDir.path, "A directory with its own name stays")
  assert(
    moving.topics.first { $0.cloudFolderID == taken }.map { URL(fileURLWithPath: $0.folder).lastPathComponent }
      == "Nové 2", "An occupied name gets a suffix")
  // Otevřená relace přejmenování odloží; další synchronizace ho dokončí.
  let open = sessionIsOpen
  sessionIsOpen = { true }
  try moving.accept([
    CloudFolderRecord(id: auto, name: "Klient 2027", owner: owner, origin: c.endpoint),
    CloudFolderRecord(id: custom, name: "Interní tým", owner: owner, origin: c.endpoint),
    CloudFolderRecord(id: taken, name: "Nové", owner: owner, origin: c.endpoint),
  ])
  assert(fm.fileExists(atPath: renamedDir.path), "An open session postpones the rename")
  sessionIsOpen = open
  try moving.accept([
    CloudFolderRecord(id: auto, name: "Klient 2027", owner: owner, origin: c.endpoint),
    CloudFolderRecord(id: custom, name: "Interní tým", owner: owner, origin: c.endpoint),
    CloudFolderRecord(id: taken, name: "Nové", owner: owner, origin: c.endpoint),
  ])
  let laterDir = renameRoot.appendingPathComponent("Klient 2027")
  assert(
    fm.fileExists(atPath: laterDir.appendingPathComponent("Záznam.mov").path),
    "The postponed rename runs on the next sync")
  // Jen jiná velikost písmen: bez přípony, index jde s ním.
  try moving.accept([
    CloudFolderRecord(id: auto, name: "KLIENT 2027", owner: owner, origin: c.endpoint),
    CloudFolderRecord(id: custom, name: "Interní tým", owner: owner, origin: c.endpoint),
    CloudFolderRecord(id: taken, name: "Nové", owner: owner, origin: c.endpoint),
  ])
  let upper = renameRoot.appendingPathComponent("KLIENT 2027")
  let listing = try fm.contentsOfDirectory(atPath: renameRoot.path)
  assert(
    moving.topics.first { $0.cloudFolderID == auto }?.folder == upper.path && listing.contains("KLIENT 2027"),
    "A case-only rename keeps the name without a suffix")
  assert(
    SessionIndex.shared.all.contains {
      $0.base == SessionIndex.key(upper)
        && $0.file == SessionIndex.key(upper.appendingPathComponent("Relace/Relace.md"))
    }, "Index follows a case-only rename")
  // Mapování z doby před namedAfter (adresář ve výchozí nadřazené složce): odložené přejmenování se dokončí později.
  let legacyRoot = root.appendingPathComponent("legacy")
  let legacyDir = legacyRoot.appendingPathComponent("Archiv")
  try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
  let savedRoot = FolderDialogs.cloudRoot
  FolderDialogs.cloudRoot = legacyRoot
  defer { FolderDialogs.cloudRoot = savedRoot }
  let legacy = CloudFolders(
    file: root.appendingPathComponent("legacy.json"), connection: { c }, localTopics: { [] },
    request: { _, _, _, _ in throw CloudFailure.invalid })
  legacy.activate(c)
  let archive = UUID()
  try legacy.accept([CloudFolderRecord(id: archive, name: "Archiv", owner: owner, origin: c.endpoint)])
  try legacy.setFolder(legacy.topics[0], path: legacyDir.path)
  sessionIsOpen = { true }
  try legacy.accept([CloudFolderRecord(id: archive, name: "Archiv 2026", owner: owner, origin: c.endpoint)])
  sessionIsOpen = open
  try legacy.accept([CloudFolderRecord(id: archive, name: "Archiv 2026", owner: owner, origin: c.endpoint)])
  assert(
    legacy.topics[0].folder == legacyRoot.appendingPathComponent("Archiv 2026").path,
    "A postponed rename of a legacy mapping runs later")
  print("PASS: renamed cloud folders rename their app-named directory with content")
}
