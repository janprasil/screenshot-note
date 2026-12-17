import AppKit
import CryptoKit

@testable import ScreenshotNoteKit

/// State writes via bestEffort, error messages with preserved metadata and a single addition of a screenshot to a draft.
@MainActor func stateWriteTests() throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-state-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  // bestEffort: both success and failure return a result, the error does not fall through.
  assert(bestEffort("ok") { try Data("x".utf8).write(to: root.appendingPathComponent("ok.txt")) })
  assert(
    !bestEffort("missing directory") {
      try Data("x".utf8).write(to: root.appendingPathComponent("missing/x.txt"), options: .atomic)
    })
  // moveAll: all or nothing. A taken target for the second file moves the first one back (M11, moving images between directories).
  let src = root.appendingPathComponent("move-src")
  let dst = root.appendingPathComponent("move-dst")
  try fm.createDirectory(at: src, withIntermediateDirectories: true)
  try fm.createDirectory(at: dst.appendingPathComponent("b.png"), withIntermediateDirectories: true)
  for name in ["a.png", "b.png"] { try Data(name.utf8).write(to: src.appendingPathComponent(name)) }
  let movePairs = ["a.png", "b.png"].map { (src.appendingPathComponent($0), dst.appendingPathComponent($0)) }
  assert(
    !moveAll(movePairs, "test move") && fm.fileExists(atPath: src.appendingPathComponent("a.png").path)
      && !fm.fileExists(atPath: dst.appendingPathComponent("a.png").path), "moveAll rolls back")
  try fm.removeItem(at: dst.appendingPathComponent("b.png"))
  assert(
    moveAll(
      movePairs + [(src.appendingPathComponent("missing.png"), dst.appendingPathComponent("missing.png"))], "test move")
      && fm.fileExists(atPath: dst.appendingPathComponent("b.png").path), "moveAll moves all, skips missing")
  print("PASS: bestEffort state writes report failure to the caller and log it instead of dropping it silently")

  // Migrating old markers: a file that failed to write leaves the folder unfinished and the next pass finishes it.
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let legacy = root.appendingPathComponent("legacy")
  try fm.createDirectory(at: legacy.appendingPathComponent("assets"), withIntermediateDirectories: true)
  try Data([5]).write(to: legacy.appendingPathComponent("assets/l1.png"))
  let (marked, _) = legacyMarkdown("LOCKED-ID", "Zamčená", "Text", ["l1.png"])
  let markedFile = legacy.appendingPathComponent("Locked.md")
  try marked.write(to: markedFile, atomically: true, encoding: .utf8)
  try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: legacy.path)
  migrateLegacyMarkers(in: legacy)
  try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: legacy.path)
  let unmigrated = try String(contentsOf: markedFile, encoding: .utf8)
  assert(
    !SessionIndex.shared.isMigrated(legacy) && unmigrated.contains("<!-- screenshot-note:v1"),
    "failed write leaves the folder unmigrated")
  migrateLegacyMarkers(in: legacy)
  let migrated = try String(contentsOf: markedFile, encoding: .utf8)
  assert(
    SessionIndex.shared.isMigrated(legacy) && !migrated.contains("<!-- screenshot-note:")
      && SessionIndex.shared.records(file: markedFile).count == 1, "retry migrates")
  print("PASS: a legacy marker migration whose write failed is retried on the next pass instead of being marked done")
  // An unreadable file (iCloud placeholder) is not a file without markers: the folder stays unfinished and is finished once read.
  let cloudy = root.appendingPathComponent("cloudy")
  try fm.createDirectory(at: cloudy.appendingPathComponent("assets"), withIntermediateDirectories: true)
  try Data([6]).write(to: cloudy.appendingPathComponent("assets/c1.png"))
  let (placeholder, _) = legacyMarkdown("CLOUDY-ID", "Placeholder", "Text", ["c1.png"])
  let placeholderFile = cloudy.appendingPathComponent("Cloudy.md")
  try placeholder.write(to: placeholderFile, atomically: true, encoding: .utf8)
  try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: placeholderFile.path)
  // Unreadability does not count toward attempts: a file downloaded later from iCloud is migrated even after many passes.
  for _ in 0...markerMigrationAttempts { migrateLegacyMarkers(in: cloudy) }
  try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: placeholderFile.path)
  assert(!SessionIndex.shared.isMigrated(cloudy), "unreadable file leaves the folder unmigrated")
  migrateLegacyMarkers(in: cloudy)
  assert(
    SessionIndex.shared.isMigrated(cloudy) && SessionIndex.shared.records(file: placeholderFile).count == 1,
    "readable file migrates")
  // A directory with the .md extension is not an unreadable file: the migration skips it and the folder is finished.
  let odd = root.appendingPathComponent("odd")
  try fm.createDirectory(at: odd.appendingPathComponent("Notes.md"), withIntermediateDirectories: true)
  try fm.createDirectory(at: odd.appendingPathComponent("assets"), withIntermediateDirectories: true)
  try Data([8]).write(to: odd.appendingPathComponent("assets/o1.png"))
  let (oddText, _) = legacyMarkdown("ODD-ID", "Vedle adresáře", "Text", ["o1.png"])
  try oddText.write(to: odd.appendingPathComponent("Odd.md"), atomically: true, encoding: .utf8)
  migrateLegacyMarkers(in: odd)
  assert(
    SessionIndex.shared.isMigrated(odd)
      && SessionIndex.shared.records(file: odd.appendingPathComponent("Odd.md")).count == 1,
    "directory named .md does not block the migration")
  // A permanently unwritable file: the migration gives up after markerMigrationAttempts passes and does not run on every sync.
  let stuck = root.appendingPathComponent("stuck")
  try fm.createDirectory(at: stuck.appendingPathComponent("assets"), withIntermediateDirectories: true)
  try Data([7]).write(to: stuck.appendingPathComponent("assets/s1.png"))
  let (stuckText, _) = legacyMarkdown("STUCK-ID", "Zaseklá", "Text", ["s1.png"])
  try stuckText.write(to: stuck.appendingPathComponent("Stuck.md"), atomically: true, encoding: .utf8)
  try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: stuck.path)
  defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stuck.path) }
  for pass in 1..<markerMigrationAttempts {
    migrateLegacyMarkers(in: stuck)
    assert(!SessionIndex.shared.isMigrated(stuck), "still retrying after \(pass)")
  }
  migrateLegacyMarkers(in: stuck)
  assert(SessionIndex.shared.isMigrated(stuck), "gives up after the last attempt")
  print(
    "PASS: an unreadable legacy Markdown file (iCloud placeholder) keeps its folder unmigrated however many passes run, a directory named .md is skipped, and a permanently unwritable one stops retrying after a fixed number of passes"
  )

  // The translated message carries the original error's Retry-After, reason, details and team flag.
  var original = CloudFailure(
    "raw", status: 429, retryAfter: 42, code: .folderLimit, reason: "why", malformedReason: true,
    details: Data("{\"a\":1}".utf8))
  original.team = true
  for (failure, message) in [
    (CloudFolders.friendly(original), L("cloud.folders.reachedCloudFolderLimit")),
    (original.withMessage("jiný text"), "jiný text"),
  ] {
    assert(
      failure.message == message && failure.status == 429 && failure.retryAfter == 42 && failure.code == .folderLimit
        && failure.reason == "why" && failure.malformedReason && failure.details == original.details && failure.team,
      message)
  }
  var forbidden = CloudFailure("raw", status: 403, retryAfter: 5, code: .roleForbidden, details: Data("{}".utf8))
  forbidden.team = true
  for failure in [CloudFolders.friendly(forbidden), CloudFolders.friendlySubfolder(forbidden)] {
    assert(
      failure.status == 403 && failure.code == .roleForbidden && failure.retryAfter == 5 && failure.details != nil
        && failure.team && failure.message != "raw")
  }
  let subfolder = CloudFolders.friendlySubfolder(
    CloudFailure("raw", status: 409, retryAfter: 7, code: .subfolderConflict, details: Data("{}".utf8)))
  assert(
    subfolder.retryAfter == 7 && subfolder.details != nil && subfolder.code == .subfolderConflict
      && subfolder.message != "raw")
  let delayed = original.withMessage("později", retryAfter: 30)
  assert(delayed.retryAfter == 30 && delayed.code == .folderLimit && delayed.team && delayed.malformedReason)
  print("PASS: friendly cloud folder and subfolder messages keep Retry-After, reason, details and the team flag")
  // Codes from the web catalog: each maps back to itself, has a status and a clear text; an unknown code stays .unknown.
  for code in CloudErrorCode.known {
    assert(CloudErrorCode(code.rawValue) == code && code.status != nil, "catalog \(code.rawValue)")
    let text = CloudTransport.message(code, status: code.status!)
    assert(!text.isEmpty && !text.contains("_"), "message \(code.rawValue)")
  }
  assert(
    Set(CloudErrorCode.known.map(\.rawValue)).count == CloudErrorCode.known.count
      && CloudErrorCode.catalogDigest.count == 16)
  // The fingerprint is computed as in web/scripts/gen-error-codes.mjs: a manual enum edit without the generator fails here.
  // The web test (SN_MAC_ERROR_ENUM) and gen-endpoints.py check that it matches the web catalog.
  let pairs = CloudErrorCode.known.map { ($0.rawValue, $0.status!) }.sorted { $0.0 < $1.0 }.map {
    "[\"\($0.0)\",\($0.1)]"
  }.joined(separator: ",")
  let digest = SHA256.hash(data: Data(("[" + pairs + "]").utf8)).map { String(format: "%02x", $0) }.joined().prefix(16)
  assert(String(digest) == CloudErrorCode.catalogDigest, "CloudErrorCode is not the generator output: \(digest)")
  let future = CloudErrorCode("new_code_2027")
  assert(future == .unknown("new_code_2027") && future.rawValue == "new_code_2027" && future.status == nil)
  assert(
    CloudFailure("x", status: 409, code: .tagLimit).has(.groupConflict, .tagLimit)
      && !CloudFailure("x", status: 409).has(.tagLimit))
  print("PASS: every catalog error code round-trips, has a status and a user message; an unknown code stays .unknown")

  // Adding a screenshot: a duplicate, a slash and a missing file are rejected; context and texts from the Shortcuts action only for an accepted one.
  try Data([1]).write(to: root.appendingPathComponent("a.png"))
  try Data([1]).write(to: root.appendingPathComponent("b.png"))
  var draft = Draft(images: [], comment: "")
  try draft.appendShot("a.png", root: root, context: true, request: CaptureRequest(title: "Nový", note: "Chyba"))
  assert(
    draft.images == ["a.png"] && draft.contexts == ["a.png": "a.png.context.json"] && draft.title == "Nový"
      && draft.imageNotes == ["a.png": "Chyba"])
  try fm.createDirectory(at: root.appendingPathComponent("dir.png"), withIntermediateDirectories: true)
  try fm.createSymbolicLink(
    at: root.appendingPathComponent("link.png"), withDestinationURL: root.appendingPathComponent("b.png"))
  for name in ["a.png", "x/b.png", "missing.png", "", "dir.png", "link.png", ".."] {
    let before = draft
    do {
      try draft.appendShot(name, root: root, context: true, request: CaptureRequest(title: "Jiný", note: "n"))
      assertionFailure("accepted \(name)")
    } catch { assert(error is ShotRejected) }
    assert(
      draft.images == before.images && draft.contexts == before.contexts && draft.title == before.title
        && draft.imageNotes == before.imageNotes, name)
  }
  try draft.appendShot("b.png", root: root, context: false, request: CaptureRequest(title: "Jiný"))
  assert(
    draft.images == ["a.png", "b.png"] && draft.contexts == ["a.png": "a.png.context.json"] && draft.title == "Nový")
  print(
    "PASS: Draft.appendShot is the one place a capture enters a draft: rejects duplicates, slashes, directories, symlinks and missing files, adds context and Shortcuts texts"
  )
}
