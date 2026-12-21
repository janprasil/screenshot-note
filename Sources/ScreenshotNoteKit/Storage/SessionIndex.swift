import CryptoKit
import Darwin
import Foundation

/// Record of a session the app wrote to Markdown; replaces the former hidden comment.
struct SessionRecord: Codable, Equatable {
  var id: String
  var file: String
  var start: Int
  var length: Int
  var hash: String
  var heading: String
  var title: String
  var comment: String
  var template: String
  var images: [String]
  var notes: [String: String]
  var combined: Bool
  var footer: String
  // File fingerprints: for a standalone session relative to its directory, for a combined file relative to the base.
  var files: [String: String]
  var seen: Double
  var base: String? = nil
  var folder: String? = nil
  var owner: String? = nil
  var origin: String? = nil
  // Default title used for an untitled session; changing it forces a new render.
  var fallback: String? = nil
  var updated: String? = nil
  var created: String? = nil
  var digest: String? = nil
  var shas: [String]? = nil
  var note: RemoteNote? = nil
  var stem: String? = nil
  var trashed: Bool? = nil
  var away: String? = nil
  var trashNote: String? = nil
  var trashHash: String? = nil
  var noticed: Bool? = nil
  // Directory identity and local deletion state.
  var inode: String? = nil
  var missingSince: Double? = nil
  var held: Bool? = nil
  var confirmed: Bool? = nil
  // Fingerprint of the last written cloud version next to an edited copy.
  var cloudCopy: String? = nil
  // Image template at write time (reading captions) and the render version of a cloud session.
  var imageTemplate: String? = nil
  var imageComments: [String: String]? = nil
  var render: Int? = nil
  // Session from the root in .trash: images that moved with it (shared ones stayed in assets).
  var rootMoved: [String]? = nil
  // Shared images copied into .trash, so the note in the trash shows them.
  var trashCopies: [String]? = nil
  // Flat session: Markdown anywhere in the folder, images in the shared <root>/assets.
  var flat: Bool? = nil
  // Session revision on the server for text edits (PATCH).
  var revision: String? = nil
  // Deleting from disk waits for the user's answer (Move to Trash / Restore on disk).
  var askDelete: Bool? = nil
  // Author display name for {author}.
  var author: String? = nil
  var authorID: String? = nil
  // Deleting another member's session in a team folder stayed only on this Mac; it is not sent again.
  var keptLocal: Bool? = nil
  // The user moved the session to .trash (path in .trash), but the web trash has failed so far; a download does not bring it back to the folder and the trash is retried.
  var trashPending: String? = nil
  // Location by the server: subfolder (nil = folder root) and its revision.
  var subfolder: String? = nil
  var location: String? = nil
  // Session tags: for a cloud session the last synced ones, for a local one read from the .md.
  var tags: [String]? = nil
  var isCloud: Bool { base != nil }
  // Cloud sessions and deletions in progress are never evicted from the index.
  var pinned: Bool {
    isCloud || trashed == true || missingSince != nil || held == true || askDelete == true || confirmed == true
  }
  var directory: URL { URL(fileURLWithPath: file).deletingLastPathComponent() }
}
final class SessionIndex {
  static var shared = SessionIndex()
  private struct Store: Codable {
    var version = 1
    var records: [SessionRecord] = []
    var generated: [String: String] = [:]
    var migrated: [String] = []
    var roots: [String: String]? = nil
    var subfolders: [String: SubfolderLink]? = nil
    // Sessions the cloud deleted after the plan ended (reason retention) whose local copy was kept: they are local now.
    var retained: [String]? = nil
  }
  let file: URL
  private var loaded: Store?
  private var depth = 0, dirty = false
  init(file: URL = draftRoot.deletingLastPathComponent().appendingPathComponent("Session Index.json")) {
    self.file = file
  }
  // Path key: an existing ancestor resolves the same way as a finished file (otherwise /private/var and /var would not match).
  static func key(_ url: URL) -> String {
    let standard = url.standardizedFileURL
    if fm.fileExists(atPath: standard.path) || standard.path == "/" { return standard.resolvingSymlinksInPath().path }
    let parent = key(standard.deletingLastPathComponent())
    return (parent == "/" ? "" : parent) + "/" + standard.lastPathComponent
  }
  static func key(_ path: String) -> String { key(URL(fileURLWithPath: path)) }
  private var store: Store {
    get {
      if let loaded { return loaded }
      var value = Store()
      if let data = try? Data(contentsOf: file) {
        // A damaged index is set aside; xattr then fills in the identity.
        if data.count <= 40_000_000, let full = internalized(data),
          let decoded = try? JSONDecoder().decode(Store.self, from: full)
        {
          value = decoded
        } else {
          try? fm.moveItem(
            at: file, to: file.appendingPathExtension("bad-" + String(Int(Date().timeIntervalSince1970))))
        }
      }
      loaded = value
      return value
    }
    set {
      loaded = newValue
      dirty = true
      if depth == 0 { flush() }
    }
  }
  // Long texts (notes, captions) sit in files next to the index by fingerprint; the index stays small even for sessions with MBs of text.
  private var textsDirectory: URL {
    file.deletingLastPathComponent().appendingPathComponent(
      file.deletingPathExtension().lastPathComponent + " Texts", isDirectory: true)
  }
  private static let textMarker = "\u{0}sn-text:", textMinimum = 16384, textReadLimit = 268_435_456
  // Unused text is deleted only after a while: a concurrent instance or a set-aside index may still refer to it.
  private static let textGrace: TimeInterval = 600
  private func externalized(_ value: Store) -> (Data, Set<String>) {
    guard let encoded = try? JSONEncoder.sorted.encode(value),
      let root = try? JSONSerialization.jsonObject(with: encoded)
    else { return (Data(), []) }
    var names = Set<String>()
    var failed = false
    try? fm.createDirectory(
      at: textsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    func walk(_ item: Any) -> Any {
      if let text = item as? String, text.utf8.count >= Self.textMinimum || text.hasPrefix(Self.textMarker) {
        let name = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        let target = textsDirectory.appendingPathComponent(name)
        if !fm.fileExists(atPath: target.path) {
          do { try Data(text.utf8).write(to: target, options: .atomic) } catch { failed = true }
        }
        names.insert(name)
        return Self.textMarker + name
      }
      if let list = item as? [Any] { return list.map(walk) }
      if let object = item as? [String: Any] { return object.mapValues(walk) }
      return item
    }
    let small = walk(root)
    // Without the texts written the index would point to missing files; the write is then not reported as done.
    guard !failed, let data = try? JSONSerialization.data(withJSONObject: small, options: [.sortedKeys]) else {
      return (Data(), names)
    }
    return (data, names)
  }
  private func internalized(_ data: Data) -> Data? {
    guard var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    var missing = false
    func walk(_ item: Any) -> Any {
      if let text = item as? String, text.hasPrefix(Self.textMarker) {
        let name = String(text.dropFirst(Self.textMarker.count))
        guard name.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
          let stored = try? boundedData(textsDirectory.appendingPathComponent(name), max: Self.textReadLimit),
          let value = String(data: stored, encoding: .utf8)
        else {
          missing = true
          return ""
        }
        return value
      }
      if let list = item as? [Any] { return list.map(walk) }
      if let object = item as? [String: Any] { return object.mapValues(walk) }
      return item
    }
    // A missing text drops only its own record (xattr fills in the identity), not the whole index.
    if let records = root["records"] as? [Any] {
      root["records"] = records.compactMap { record -> Any? in
        missing = false
        let value = walk(record)
        return missing ? nil : value
      }
      missing = false
    }
    let full = walk(root)
    return missing ? nil : try? JSONSerialization.data(withJSONObject: full)
  }
  func batch<T>(_ body: () throws -> T) rethrows -> T {
    depth += 1
    defer {
      depth -= 1
      if depth == 0 && dirty { flush() }
    }
    return try body()
  }
  private func flush() {
    guard var value = loaded else { return }
    dirty = false
    // The index has a fixed cap; local records without files go first, then the oldest local ones.
    func evict(_ count: Int) {
      let pinned = value.records.filter(\.pinned)
      let local = value.records.filter { !$0.pinned }.sorted { $0.seen > $1.seen }
      value.records = pinned + local.prefix(max(0, local.count - count))
    }
    if value.records.count > 20000 {
      value.records.removeAll { !$0.pinned && !fm.fileExists(atPath: $0.file) }
      if value.records.count > 20000 { evict(value.records.count - 20000) }
    }
    var (data, texts) = externalized(value)
    while data.count > 30_000_000, value.records.contains(where: { !$0.pinned }) {
      evict(max(1, value.records.filter { !$0.pinned }.count / 10))
      (data, texts) = externalized(value)
    }
    loaded = value
    // A write error is reported; the data in memory stays and is written on the next change.
    do {
      try fm.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      guard !data.isEmpty else { throw CocoaError(.fileWriteUnknown) }
      try data.write(to: file, options: .atomic)
      try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
      // Texts the index no longer refers to are deleted.
      for name in (try? fm.contentsOfDirectory(atPath: textsDirectory.path)) ?? [] where !texts.contains(name) {
        let url = textsDirectory.appendingPathComponent(name)
        let modified = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? Date()
        if Date().timeIntervalSince(modified) > Self.textGrace { try? fm.removeItem(at: url) }
      }
      writeError = nil
    } catch {
      dirty = true
      let message = LF(
        "storage.sessionIndexCannotSaved", error.localizedDescription)
      if writeError != message {
        writeError = message
        Self.onWriteFailure?(message)
      }
    }
  }
  /// Last index write error; nil after a successful write.
  private(set) var writeError: String?
  static var onWriteFailure: ((String) -> Void)?
  var all: [SessionRecord] { store.records }
  func records(file url: URL) -> [SessionRecord] {
    let path = Self.key(url)
    return store.records.filter { $0.file == path }
  }
  func cloud(_ id: UUID, base: URL) -> SessionRecord? {
    let lower = id.uuidString.lowercased()
    let path = Self.key(base)
    return store.records.first { $0.id == lower && $0.base == path }
  }
  func cloudRecords(base: URL, folder: UUID) -> [SessionRecord] {
    let path = Self.key(base)
    let lower = folder.uuidString.lowercased()
    return store.records.filter { $0.base == path && $0.folder == lower }
  }
  func put(_ record: SessionRecord) {
    var value = store
    var next = record
    next.seen = Date().timeIntervalSince1970
    if let i = value.records.firstIndex(where: {
      $0.id == next.id && ($0.isCloud ? $0.base == next.base : $0.file == next.file && !next.isCloud)
    }) {
      // The index is not rewritten without a change.
      var same = value.records[i]
      same.seen = next.seen
      if same == next { return }
      value.records[i] = next
    } else {
      value.records.append(next)
    }
    store = value
  }
  func remove(_ record: SessionRecord) {
    var value = store
    value.records.removeAll { $0.id == record.id && $0.base == record.base && $0.file == record.file }
    store = value
  }
  /// After a block is replaced, shifts the records after it in the same file.
  func shift(file url: URL, after start: Int, by delta: Int) {
    guard delta != 0 else { return }
    let path = Self.key(url)
    var value = store
    for i in value.records.indices where value.records[i].file == path && value.records[i].start > start {
      value.records[i].start += delta
    }
    store = value
  }
  func generated(_ url: URL) -> String? { store.generated[Self.key(url)] }
  var generatedFiles: [String] { Array(store.generated.keys) }
  func setGenerated(_ url: URL, _ fingerprint: String?) {
    var value = store
    value.generated[Self.key(url)] = fingerprint
    store = value
  }
  /// A session kept on disk after a retention deletion is saved and deleted locally, never through the cloud.
  func isRetained(_ id: String) -> Bool { store.retained?.contains(id.lowercased()) == true }
  func isRetained(_ previous: PreviousSessionTarget?) -> Bool { previous?.session.map(isRetained) == true }
  func markRetained(_ id: String) {
    var value = store
    var list = value.retained ?? []
    guard !list.contains(id.lowercased()) else { return }
    list.append(id.lowercased())
    value.retained = list
    store = value
  }
  func root(_ url: URL) -> String? { store.roots?[Self.key(url)] }
  func clearRoot(_ url: URL) {
    var value = store
    guard value.roots?[Self.key(url)] != nil else { return }
    value.roots?[Self.key(url)] = nil
    store = value
  }
  func setRoot(_ url: URL, _ identity: String) {
    var value = store
    var roots = value.roots ?? [:]
    guard roots[Self.key(url)] != identity else { return }
    roots[Self.key(url)] = identity
    value.roots = roots
    store = value
  }
  /// Subfolder directory by ID (key root|id); the identity detects renames and moves.
  func subfolderLinks(base: URL) -> [UUID: SubfolderLink] {
    let prefix = Self.key(base) + "|"
    return Dictionary(
      (store.subfolders ?? [:]).compactMap { key, value in
        key.hasPrefix(prefix) ? UUID(uuidString: String(key.dropFirst(prefix.count))).map { ($0, value) } : nil
      }, uniquingKeysWith: { a, _ in a })
  }
  func setSubfolderLink(base: URL, _ id: UUID, _ link: SubfolderLink?) {
    var value = store
    var all = value.subfolders ?? [:]
    let key = Self.key(base) + "|" + id.uuidString.lowercased()
    guard all[key] != link else { return }
    all[key] = link
    value.subfolders = all.isEmpty ? nil : all
    store = value
  }
  /// Renamed directory: the paths of records, generated files and nested subfolders under it are rewritten.
  func movePaths(from old: String, to new: String) {
    guard old != new else { return }
    var value = store
    let prefix = old + "/"
    func moved(_ path: String) -> String {
      path == old ? new : path.hasPrefix(prefix) ? new + path.dropFirst(old.count) : path
    }
    for i in value.records.indices {
      value.records[i].file = moved(value.records[i].file)
      value.records[i].away = value.records[i].away.map(moved)
      value.records[i].trashNote = value.records[i].trashNote.map(moved)
    }
    value.generated = Dictionary(value.generated.map { (moved($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
    // Subfolder links are keyed by the folder root (`root|id`); a moved root carries them over.
    if let links = value.subfolders {
      value.subfolders = Dictionary(
        links.map { key, link in
          (
            key.hasPrefix(old + "|") ? new + key.dropFirst(old.count) : key,
            SubfolderLink(path: moved(link.path), inode: link.inode)
          )
        }, uniquingKeysWith: { a, _ in a })
    }
    store = value
  }
  func isMigrated(_ url: URL) -> Bool { store.migrated.contains(Self.key(url)) }
  func markMigrated(_ url: URL) {
    var value = store
    let key = Self.key(url)
    if !value.migrated.contains(key) {
      value.migrated.append(key)
      if value.migrated.count > 2000 { value.migrated.removeFirst() }
    }
    store = value
  }
}

/// Local directory of a subfolder: last path and identity.
struct SubfolderLink: Codable, Equatable {
  var path: String
  var inode: String?
}

// Secondary identity in an extended attribute; editors may drop it.
let sessionTagName = "cz.janprasil.screenshotnote.session"
func readSessionTag(_ url: URL) -> String? {
  let size = getxattr(url.path, sessionTagName, nil, 0, 0, XATTR_NOFOLLOW)
  guard size > 0, size <= 65536 else { return nil }
  var buffer = [UInt8](repeating: 0, count: size)
  guard getxattr(url.path, sessionTagName, &buffer, size, 0, XATTR_NOFOLLOW) == size else { return nil }
  return String(bytes: buffer, encoding: .utf8)
}
func writeSessionTag(_ url: URL, _ value: String) {
  let bytes = Array(value.utf8)
  guard bytes.count <= 65536 else { return }
  _ = setxattr(url.path, sessionTagName, bytes, bytes.count, 0, XATTR_NOFOLLOW)
}
func sessionTagIDs(_ url: URL) -> [String] {
  guard let value = readSessionTag(url) else { return [] }
  if value.hasPrefix("[") { return (try? JSONDecoder().decode([String].self, from: Data(value.utf8))) ?? [] }
  return value.isEmpty ? [] : [value]
}
/// The combined file carries the list of its sessions' IDs.
func tagCombinedFile(_ url: URL) {
  let ids = SessionIndex.shared.records(file: url).sorted { $0.start < $1.start }.map(\.id)
  if let data = try? JSONEncoder().encode(ids), let text = String(data: data, encoding: .utf8) {
    writeSessionTag(url, text)
  }
}

/// Readable name "YYYY-MM-DD Title" by the local creation date.
func readableSessionName(_ title: String, created: Date, fallback: String? = nil) -> String {
  let format = DateFormatter()
  format.locale = Locale(identifier: "en_US_POSIX")
  format.timeZone = .current
  format.dateFormat = "yyyy-MM-dd"
  let forbidden = CharacterSet(charactersIn: "/\\:?*\"<>|[]#^").union(.controlCharacters).union(.newlines)
  // The default title goes through the same cleanup as a typed one, so it creates no path or overlong name.
  func clean(_ text: String) -> String {
    var safe = text.precomposedStringWithCanonicalMapping.unicodeScalars.map {
      forbidden.contains($0) ? "_" : String($0)
    }.joined()
    safe = safe.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ").trimmingCharacters(
      in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
    while safe.utf8.count > 120 { safe.removeLast() }
    return safe
  }
  let name =
    [title, fallback ?? DefaultTitle.global ?? builtInSessionTitle, builtInSessionTitle].lazy.map(clean).first {
      !$0.isEmpty
    } ?? builtInSessionTitle
  return format.string(from: created) + " " + name
}
func uniqueName(_ name: String, taken: (String) -> Bool) -> String {
  var n = 1
  while true {
    let candidate = n == 1 ? name : name + " \(n)"
    if !taken(candidate) { return candidate }
    n += 1
  }
}
/// Name when merging subfolders: a taken one gets " (n)" with the lowest free n ≥ 1.
func mergedName(_ name: String, taken: (String) -> Bool) -> String {
  if !taken(name) { return name }
  var n = 1
  while taken(name + " (\(n))") { n += 1 }
  return name + " (\(n))"
}
func parseServerDate(_ raw: String?) -> Date? {
  guard var value = raw?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
  value = value.replacingOccurrences(of: " ", with: "T").replacingOccurrences(
    of: "\\.[0-9]+", with: "", options: .regularExpression)
  if value.range(of: "[+-][0-9]{2}$", options: .regularExpression) != nil { value += ":00" }
  let parser = ISO8601DateFormatter()
  parser.formatOptions = [.withInternetDateTime]
  return parser.date(from: value)
}
// Server time including fractions of a second, to order sessions created in the same second.
func serverSortTime(_ raw: String?) -> Double? {
  guard let date = parseServerDate(raw) else { return nil }
  let digits = raw?.range(of: "\\.[0-9]+", options: .regularExpression).map { String(raw![$0].dropFirst()) }
  return date.timeIntervalSince1970 + (digits.flatMap { Double("0." + $0) } ?? 0)
}
func firstLine(_ text: String) -> String { String(text.prefix { $0 != "\n" }) }
/// A longer file than the web may have is always a local one: nil.
func fileHash(_ url: URL) -> String? { try? fileDigest(url, max: CloudVideoLimits.standard.maxBytes).sha256 }
/// Read by pieces: `boundedData` maps a file only when it can (not on every volume), otherwise it loads all of it.
func fileDigest(_ url: URL, max: Int) throws -> (bytes: Int, sha256: String) {
  let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
  guard values.isRegularFile == true, let size = values.fileSize, size <= max else {
    throw CloudFailure(L("notes.previous.fileTooLargeOrNotRegular"))
  }
  let handle = try FileHandle(forReadingFrom: url)
  defer { try? handle.close() }
  var hash = SHA256()
  var bytes = 0
  while try autoreleasepool(invoking: {
    guard let piece = try handle.read(upToCount: 1 << 20), !piece.isEmpty else { return false }
    hash.update(data: piece)
    bytes += piece.count
    return true
  }) {}
  return (bytes, hash.finalize().map { String(format: "%02x", $0) }.joined())
}
/// The directory matches the written files and holds nothing else; a hidden item other than .DS_Store (.git, .obsidian) counts as foreign.
func directoryUnmodified(_ directory: URL, _ files: [String: String]) -> Bool {
  guard !files.isEmpty,
    let walker = fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [])
  else { return false }
  var found = Set<String>()
  for case let url as URL in walker {
    if isForeignHidden(url) { return false }
    guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
    found.insert(url.pathComponents.suffix(walker.level).joined(separator: "/"))
    if found.count > 200 { return false }
  }
  return found == Set(files.keys) && files.allSatisfy { fileHash(directory.appendingPathComponent($0.key)) == $0.value }
}

/// A hidden item the app did not put there; Finder's .DS_Store does not count.
func isForeignHidden(_ url: URL) -> Bool {
  url.lastPathComponent.hasPrefix(".") && url.lastPathComponent != ".DS_Store"
}
/// The tree holds hidden items someone else put there; with `trash` the folder's own .trash (and what is in it) does not count.
func hasForeignHiddenItems(_ directory: URL, trash: Bool = false) -> Bool {
  guard let walker = fm.enumerator(at: directory, includingPropertiesForKeys: nil, options: []) else { return false }
  for case let url as URL in walker where isForeignHidden(url) {
    if trash, walker.level == 1, url.lastPathComponent == ".trash" {
      walker.skipDescendants()
      continue
    }
    return true
  }
  return false
}

/// Failed marker migration passes per folder (in memory only).
private var markerMigrationFailures: [String: Int] = [:]
/// After this many failed passes the folder's migration gives up; the old markers stay and are still read.
let markerMigrationAttempts = 10
/// Removes old markers from blocks nobody edited and writes them to the index.
func migrateLegacyMarkers(in folder: URL, skip: Set<String> = []) {
  let index = SessionIndex.shared
  guard !index.isMigrated(folder), fm.fileExists(atPath: folder.path) else { return }
  // An unreadable directory is not empty: the migration is tried next time.
  guard
    let listed = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
  else { return }
  let files = listed.filter { $0.pathExtension.lowercased() == "md" && !skip.contains($0.lastPathComponent) }
  let pattern = try! NSRegularExpression(pattern: "<!-- screenshot-note:v1 ([A-Za-z0-9+/=]+) -->\\n?")
  // The folder is done only when all files were written; a failed write is retried at the next sync.
  var failed = false
  var unreadable = false
  // After the attempts run out, unwritable files are no longer rewritten (the older reader reads the markers); the migration waits only for unreadable ones.
  let key = SessionIndex.key(folder)
  let exhausted = markerMigrationFailures[key, default: 0] >= markerMigrationAttempts
  index.batch {
    for file in files {
      // A file that is too large and an item that is not a regular file (directory, symlink) are skipped as before.
      let attributes = try? fm.attributesOfItem(atPath: file.path)
      if let attributes,
        attributes[.type] as? FileAttributeType != .typeRegular || (attributes[.size] as? Int ?? 0) > markdownReadLimit
      {
        continue
      }
      // An unreadable file (iCloud placeholder, permissions) is not a file without markers: the folder is finished only after it is read.
      // It does not count toward the attempts: the file can be downloaded any time later and reading is cheap.
      guard let data = try? boundedData(file, max: markdownReadLimit) else {
        unreadable = true
        continue
      }
      guard let text = String(data: data, encoding: .utf8), text.contains("<!-- screenshot-note:") else { continue }
      let ns = text as NSString
      var strips: [(NSRange, NSRange, SessionMetadata)] = []
      for match in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
        guard let encoded = Data(base64Encoded: ns.substring(with: match.range(at: 1))),
          let metadata = try? JSONDecoder().decode(SessionMetadata.self, from: encoded)
        else { continue }
        let prefix = ns.range(
          of: "<!-- screenshot-note:begin " + metadata.sessionID + " -->\n", options: .backwards,
          range: NSRange(location: 0, length: match.range.location))
        guard prefix.location != NSNotFound, !strips.contains(where: { NSMaxRange($0.1) > prefix.location }) else {
          continue
        }
        let body = ns.substring(
          with: NSRange(location: NSMaxRange(prefix), length: match.range.location - NSMaxRange(prefix)))
        if sessionFingerprint(Data(body.utf8)) == metadata.bodyHash { strips.append((prefix, match.range, metadata)) }
      }
      guard !strips.isEmpty else { continue }
      var output = ""
      var cursor = 0
      var placed: [(Int, Int, SessionMetadata, String)] = []
      for (prefix, suffix, metadata) in strips {
        output += ns.substring(with: NSRange(location: cursor, length: prefix.location - cursor))
        let body = ns.substring(
          with: NSRange(location: NSMaxRange(prefix), length: suffix.location - NSMaxRange(prefix)))
        placed.append(((output as NSString).length, (body as NSString).length, metadata, body))
        output += body
        cursor = NSMaxRange(suffix)
      }
      output += ns.substring(from: cursor)
      if exhausted { continue }
      guard bestEffort("session marker migration write", { try Data(output.utf8).write(to: file, options: .atomic) })
      else {
        failed = true
        continue
      }
      let total = (output as NSString).length
      let assets = folder.appendingPathComponent("assets")
      for (start, length, metadata, body) in placed {
        var hashes: [String: String] = [:]
        for image in metadata.images { hashes["assets/" + image] = fileHash(assets.appendingPathComponent(image)) }
        index.put(
          SessionRecord(
            id: metadata.sessionID, file: SessionIndex.key(file), start: start, length: length, hash: metadata.bodyHash,
            heading: firstLine(body), title: metadata.title, comment: metadata.comment, template: metadata.template,
            images: metadata.images, notes: metadata.imageNotes, combined: !(start == 0 && length == total), footer: "",
            files: hashes, seen: 0))
      }
      if placed.count == 1 && placed[0].0 == 0 && placed[0].1 == total {
        writeSessionTag(file, placed[0].2.sessionID)
      } else {
        tagCombinedFile(file)
      }
    }
    // A permanently unwritable file must not trigger a migration write on every sync.
    if failed {
      markerMigrationFailures[key, default: 0] += 1
      if markerMigrationFailures[key, default: 0] == markerMigrationAttempts {
        stateLog.error(
          "legacy marker migration gave up writing after \(markerMigrationAttempts, privacy: .public) passes")
      }
    }
    if unreadable || (failed && markerMigrationFailures[key, default: 0] < markerMigrationAttempts) { return }
    markerMigrationFailures[key] = nil
    index.markMigrated(folder)
  }
}
/// Volume and inode of the item; to detect renames and a swapped root.
func itemIdentity(_ url: URL) -> String? {
  guard let attributes = try? fm.attributesOfItem(atPath: url.path),
    let inode = attributes[.systemFileNumber] as? NSNumber
  else { return nil }
  let volume =
    (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
    ?? (attributes[.systemNumber] as? NSNumber)?.stringValue ?? ""
  return volume + ":" + inode.stringValue
}
