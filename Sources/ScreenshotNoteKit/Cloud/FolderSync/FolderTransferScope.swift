import Foundation

/// Something a folder transfer cannot upload; the user decides about it before the first upload.
struct TransferProblem: Equatable {
  enum Reason: String {
    case depth, name, duplicate, limit, role, unreadable, unrecognized, missingImage
    var text: String {
      switch self {
      case .depth: return L("common.subfoldersMostTwoLevels")
      case .name: return L("cloud.transfers.subfolderNameNotAllowed")
      case .duplicate: return L("common.subfolderNameAlreadyExists")
      case .limit: return L("common.folderMost500Subfolders")
      case .role: return L("common.onlyTeamOwnersAdmins")
      case .unreadable: return L("cloud.transfers.cannotBeRead")
      case .unrecognized: return L("cloud.transfers.partNotRecognized")
      case .missingImage: return L("cloud.transfers.screenshotMissing")
      }
    }
  }
  /// Path relative to the folder, with the note heading for a part of a file.
  let path: String
  let reason: Reason
  /// Identity for the consent saved in the plan.
  var key: String { reason.rawValue + ":" + path }
}

/// What a local folder holds for a transfer: notes with their directories and what cannot be uploaded.
struct TransferScope {
  final class Directory {
    let url: URL
    /// Relative path in NFC, as the server stores names.
    let path: String
    let name: String
    let depth: Int
    var sessions: [PreviousSession] = []
    var children: [Directory] = []
    /// No file anywhere inside (hidden items and assets aside): the subfolder exists only for the structure.
    var empty = false
    /// The directory of one session from an older sync; its note belongs to the parent directory.
    var holdsSession = false
    /// Holds notes that are already in the cloud folder the source returns to.
    var uploaded = false
    /// Needed together with everything above it: the cloud should have this subfolder.
    var wanted = false
    init(url: URL, path: String, name: String, depth: Int) {
      self.url = url
      self.path = path
      self.name = name
      self.depth = depth
    }
    var hasNotes: Bool { !sessions.isEmpty || children.contains(where: \.hasNotes) }
    /// A directory with other people's files only is not a subfolder of the folder.
    var needed: Bool { hasNotes || empty }
  }
  struct Note {
    let session: PreviousSession
    /// nil = the folder root.
    let directory: Directory?
    /// The note has its own directory (older sync).
    var ownDirectory = false
  }
  var notes: [Note] = []
  /// Directories that can be cloud subfolders, parents first.
  var directories: [Directory] = []
  var problems: [TransferProblem] = []

  /// `former`: session IDs already in the cloud folder the source returns to. `nested`: directories of other folders.
  init(_ source: Topic, former: Set<String>, nested: Set<String>) throws {
    let index = SessionIndex.shared
    var problems: [TransferProblem] = []
    var unread: [(UnreadPart, TransferProblem)] = []
    func read(_ url: URL, _ path: String) throws -> [PreviousSession] {
      // The folder's custom template helps recognize sessions without an index.
      try previousSessions(in: url, template: source.markdownTemplate) { part in
        let place = (path.isEmpty ? "" : path + "/") + part.file.lastPathComponent
        unread.append(
          (part, TransferProblem(path: place + (part.heading.map { " › " + $0 } ?? ""), reason: part.reason)))
      }
    }
    func visit(_ url: URL, _ path: String, _ name: String, _ depth: Int) -> Directory {
      let node = Directory(url: url, path: path, name: name, depth: depth)
      do {
        node.sessions = try read(url, path)
        let children = try childDirectories(url).filter { !nested.contains(SessionIndex.key($0)) }
        node.children = children.map { child in
          let name = child.lastPathComponent.precomposedStringWithCanonicalMapping
          return visit(child, path + "/" + name, name, depth + 1)
        }
        let visible = try fm.contentsOfDirectory(atPath: url.path).filter {
          !$0.hasPrefix(".") && $0.lowercased() != "assets"
        }
        node.empty = visible.count == children.count && node.children.allSatisfy(\.empty)
      } catch {
        problems.append(TransferProblem(path: path, reason: .unreadable))
      }
      node.holdsSession =
        node.sessions.count <= 1 && !node.children.contains(where: \.needed) && isSessionDirectory(url)
      return node
    }
    let base = source.destination
    // A disconnected disk or a moved directory is not an empty folder; one that never held a note need not exist yet.
    if !fm.fileExists(atPath: base.path) {
      try Topics.ensureVolume(source.folder)
      let inside = SessionIndex.key(base) + "/"
      guard !index.all.contains(where: { $0.file.hasPrefix(inside) }) else {
        throw CloudFailure(L("common.folderNoLongerExists"))
      }
    }
    let root = Directory(url: base, path: "", name: "", depth: 0)
    root.sessions = try read(base, "")
    if fm.fileExists(atPath: base.path) {
      root.children = try childDirectories(base).filter { !nested.contains(SessionIndex.key($0)) }.map {
        let name = $0.lastPathComponent.precomposedStringWithCanonicalMapping
        return visit($0, name, name, 1)
      }
    }
    // When returning to an earlier cloud folder, only sessions that were never in it are uploaded.
    // A copied file carries the identity of its original; only the file the index knows is the cloud session.
    func all(_ node: Directory) -> [PreviousSession] { node.sessions + node.children.flatMap(all) }
    let paths = Dictionary(
      grouping: all(root).filter { $0.target.session != nil }, by: { $0.target.session!.lowercased() }
    ).mapValues { Set($0.map { SessionIndex.key($0.target.path) }) }
    let known = Dictionary(
      index.all.filter { $0.isCloud && former.contains($0.id) }.map { ($0.id, $0.file) },
      uniquingKeysWith: { a, _ in a }
    )
    func inCloud(_ session: PreviousSession) -> Bool {
      guard let id = session.target.session?.lowercased(), former.contains(id) else { return false }
      let own = SessionIndex.key(session.target.path)
      guard let file = known[id], file != own, paths[id]?.contains(file) == true else { return true }
      return isCloudCopy(URL(fileURLWithPath: session.target.path))
    }
    func strip(_ node: Directory) {
      let count = node.sessions.count
      node.sessions.removeAll(where: inCloud)
      node.children.forEach(strip)
      node.uploaded = node.sessions.count < count || node.children.contains(where: \.uploaded)
    }
    strip(root)
    // Damaged text of a session that is in the cloud loses nothing, but a copy next to its file is a note of its own.
    problems += unread.filter { part, _ in
      guard let id = part.session?.lowercased(), former.contains(id) else { return true }
      guard let file = known[id] else { return false }
      return file != SessionIndex.key(part.file) && fm.fileExists(atPath: file)
    }.map(\.1)
    var notes = root.sessions.map { Note(session: $0, directory: nil) }
    var directories: [Directory] = []
    func collect(_ node: Directory, parent: Directory?) {
      var names = Set<String>()
      // A directory without notes never takes the name from one with them.
      for child in node.children.filter(\.needed) + node.children.filter({ !$0.needed }) {
        if child.holdsSession {
          notes += child.sessions.map { Note(session: $0, directory: parent, ownDirectory: true) }
          continue
        }
        child.wanted = child.needed && (parent.map { $0.wanted || $0.uploaded } ?? true)
        let reason: TransferProblem.Reason? =
          child.depth > 2
          ? .depth
          : !validSubfolderName(child.name) || hasInvisibleCharacters(child.name)
            ? .name : names.contains(subfolderNameKey(child.name)) ? .duplicate : nil
        if let reason {
          if child.wanted { problems.append(TransferProblem(path: child.path, reason: reason)) }
          continue
        }
        names.insert(subfolderNameKey(child.name))
        directories.append(child)
        notes += child.sessions.map { Note(session: $0, directory: child) }
        collect(child, parent: child)
      }
    }
    collect(root, parent: nil)
    self.notes = notes
    self.directories = directories
    self.problems = problems
  }
  /// Leaves out a directory with everything in it.
  mutating func leaveOut(_ directory: Directory, _ reason: TransferProblem.Reason) {
    func inside(_ other: Directory?) -> Bool {
      other.map { $0 === directory || $0.path.hasPrefix(directory.path + "/") } ?? false
    }
    notes.removeAll { inside($0.directory) }
    directories.removeAll { inside($0) }
    problems.append(TransferProblem(path: directory.path, reason: reason))
  }
}

/// Invisible and direction characters the server refuses in names (web/lib/text-input.ts, hasInvisible).
func hasInvisibleCharacters(_ name: String) -> Bool {
  name.range(
    of:
      "[\\u00AD\\u061C\\u180E\\u200B\\u200C\\u200E\\u200F\\u2028-\\u202E\\u2060-\\u206F\\uFEFF\\uFFF9-\\uFFFB]",
    options: .regularExpression) != nil
}
/// Directory an older sync made for one session: by its tag, its name (session ID) or the index.
private func isSessionDirectory(_ url: URL) -> Bool {
  if readSessionTag(url) != nil { return true }
  if url.lastPathComponent.range(
    of: "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(-[0-9a-f]{12})?$", options: .regularExpression)
    != nil
  {
    return true
  }
  let key = SessionIndex.key(url)
  return SessionIndex.shared.all.contains {
    $0.isCloud && $0.trashed != true && $0.stem == nil && $0.flat != true && $0.base != key
      && SessionIndex.key($0.directory) == key
  }
}
