import AppKit

struct Topic: Codable, Equatable {
  var id: String
  var name: String
  var detail: String
  var folder: String
  var combined: Bool
  var combinedFile: String
  var markdownTemplate: String? = nil
  var uploadToCloud: Bool? = nil
  var cloudOnly: Bool? = nil
  var cloudFolderID: UUID? = nil
  var cloudOwnerID: UUID? = nil
  var cloudOrigin: String? = nil
  // Template of the whole combined file; nil means the default.
  var combinedTemplate: String? = nil
  // Comment and image templates; nil means the built-in one.
  var commentTemplate: String? = nil
  var imageTemplate: String? = nil
  // Former cloud folder after sign-out; used to offer reconnecting.
  var formerCloudFolderID: UUID? = nil
  var formerCloudOwnerID: UUID? = nil
  var formerCloudOrigin: String? = nil
  // Detached copy of a team folder: team name for the label.
  var formerCloudOwnerName: String? = nil
  var detachedCopy: Bool? = nil
  // Only for a cloud folder on this Mac: false = deleting from disk goes to the Trash without a prompt.
  var confirmLocalDeletes: Bool? = nil
  // Team folder: the team name and the signed-in user's role from the catalog.
  var cloudOwnerName: String? = nil
  var cloudTeam: Bool? = nil
  var cloudRole: String? = nil
  // Cloud folder: AI session title suggestion (server setting).
  var aiTitle: Bool? = nil
  // Default title of an untitled session; nil = global setting.
  var defaultTitle: String? = nil
  // Browser context for a local folder; nil means the default policy.
  var contextPolicy: ContextPolicy? = nil
  // Cloud folder: subfolder tree from the server.
  var subfolders: [CloudSubfolder]? = nil
  /// Display name; a team folder always has the team prefix.
  var displayName: String {
    cloudTeam == true ? LF("folders.topic.teamFolderName", cloudOwnerName ?? L("common.team"), name) : name
  }
  /// Only the team owner or an admin may rename, configure and delete a team folder.
  var canManageCloudFolder: Bool { cloudTeam != true || LibraryRole.manages(cloudRole) }
  var savesLocally: Bool { cloudFolderID == nil ? cloudOnly != true : !folder.isEmpty }
  var savesToCloud: Bool { cloudFolderID != nil || cloudOnly == true || uploadToCloud == true }
  var destination: URL { URL(fileURLWithPath: folder, isDirectory: true) }
  /// Storage kind for the folder picker: team, personal cloud, or only on this Mac.
  var storageKind: String {
    cloudTeam == true
      ? LF("common.teamNamed", cloudOwnerName ?? L("common.team"))
      : cloudFolderID != nil
        ? L("common.personalCloud")
        : detachedCopy == true
          ? LF("folders.topic.detachedCopyTeam", formerCloudOwnerName ?? L("common.team")) : L("folders.onlyMac")
  }
  var storageSymbol: String {
    cloudTeam == true
      ? "person.2" : cloudFolderID != nil ? "icloud" : detachedCopy == true ? "person.2.slash" : "folder"
  }
  /// Line under the name in the picker: kind, description and local directory, without empty parts.
  var choiceDetail: String { [storageKind, detail, folder].filter { !$0.isEmpty }.joined(separator: " · ") }
}
enum Topics {
  static func checkedDestination(_ path: String) throws -> URL {
    guard path.hasPrefix("/"), !path.contains("\0") else {
      throw CloudFailure(L("folders.topic.chooseAbsolutePathLocal"))
    }
    var current = URL(fileURLWithPath: "/", isDirectory: true)
    for component in path.split(separator: "/") {
      if component == "." { continue }
      if component == ".." {
        current.deleteLastPathComponent()
        continue
      }
      let candidate = current.appendingPathComponent(String(component), isDirectory: true)
      var directory: ObjCBool = false
      if fm.fileExists(atPath: candidate.path, isDirectory: &directory) {
        guard directory.boolValue else { throw CloudFailure(L("folders.topic.chooseAbsolutePathLocal")) }
        current = candidate.resolvingSymlinksInPath()
      } else {
        if (try? fm.attributesOfItem(atPath: candidate.path)[.type]) as? FileAttributeType == .typeSymbolicLink {
          throw CloudFailure(L("folders.topic.chooseAbsolutePathLocal"))
        }
        current = candidate
      }
    }
    return current
  }
  static func sameDestination(_ lhs: URL, _ rhs: URL) -> Bool {
    if let a = try? fm.attributesOfItem(atPath: lhs.path), let b = try? fm.attributesOfItem(atPath: rhs.path),
      let deviceA = a[.systemNumber] as? NSNumber, let deviceB = b[.systemNumber] as? NSNumber,
      let inodeA = a[.systemFileNumber] as? NSNumber, let inodeB = b[.systemFileNumber] as? NSNumber,
      deviceA == deviceB, inodeA == inodeB
    {
      return true
    }
    func key(_ url: URL) -> String {
      var parent = url
      while !fm.fileExists(atPath: parent.path), parent.path != "/" { parent.deleteLastPathComponent() }
      let sensitive =
        (try? parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames
        == true
      let value = url.path.precomposedStringWithCanonicalMapping
      return sensitive ? value : value.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }
    return key(lhs) == key(rhs)
  }
  /// `child` lies inside `parent`; compared through ancestors like `sameDestination`.
  static func inside(_ child: URL, _ parent: URL) -> Bool {
    if parent.standardizedFileURL.path == "/" { return child.standardizedFileURL.path != "/" }
    var current = child.standardizedFileURL
    while current.path != "/" {
      current.deleteLastPathComponent()
      if current.path != "/", sameDestination(current, parent) { return true }
    }
    return false
  }
  /// Same directory, ancestor or descendant; folders must not overlap.
  static func overlaps(_ lhs: URL, _ rhs: URL) -> Bool {
    sameDestination(lhs, rhs) || inside(lhs, rhs) || inside(rhs, lhs)
  }
  static func nestedError(_ other: Topic) -> CloudFailure {
    CloudFailure(LF("folders.topic.directoryInsideFolderContains", other.displayName))
  }
  /// The first other folder the directory overlaps with (also a nesting saved earlier).
  static func overlapping(_ topic: Topic, among list: [Topic]) -> Topic? {
    guard topic.savesLocally, let target = try? checkedDestination(topic.folder) else { return nil }
    return list.first {
      $0.id != topic.id && $0.savesLocally && (try? checkedDestination($0.folder)).map { overlaps(target, $0) } == true
    }
  }
  /// The cloud parent folder must not be one of the folders or lie inside any of them.
  static func validateParent(_ root: URL, among list: [Topic]) throws {
    let target = try checkedDestination(root.path)
    for other in list where other.savesLocally {
      let folder = try checkedDestination(other.folder)
      if sameDestination(target, folder) || inside(target, folder) { throw nestedError(other) }
    }
  }
  /// A directory the user may pick for the app to manage: missing, empty, or holding only what Screenshot Note writes
  /// (tagged or indexed session Markdown, assets/, .trash, generated files). Other files would sit next to data the app moves and deletes.
  static func isLibraryCandidate(_ url: URL) -> Bool {
    guard fm.fileExists(atPath: url.path) else { return true }
    guard let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: []) else {
      return false
    }
    let index = SessionIndex.shared
    let known = Set((index.all.map(\.file) + index.generatedFiles).map { SessionIndex.key($0) })
    var seen = 0
    for case let item as URL in walker {
      seen += 1
      if seen > 100_000 { return false }
      let name = item.lastPathComponent
      if name == ".DS_Store" { continue }
      // Images with context and video, and the folder's own trash, belong to the app.
      if name == "assets" || (name == ".trash" && walker.level == 1) {
        walker.skipDescendants()
        continue
      }
      if isForeignHidden(item) { return false }
      guard (try? item.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
      let copy = ["_cloud.md", "_cloud.png", "_template.md"].contains { name.hasSuffix($0) }
      if !copy, readSessionTag(item) == nil, !known.contains(SessionIndex.key(item)) { return false }
    }
    return true
  }
  /// Saved list: a collision only for the same directory, so older nested folders do not block saving the others.
  static func validateDestinations(_ list: [Topic]) throws {
    var checked: [(Topic, URL)] = []
    for topic in list where topic.savesLocally {
      let target = try checkedDestination(topic.folder)
      if let other = checked.first(where: { sameDestination($0.1, target) }) {
        throw CloudFailure(
          LF("folders.topic.folderAlreadyUsedChoose", other.0.displayName, topic.displayName))
      }
      checked.append((topic, target))
    }
  }
  /// Directory of the folder being configured; `nested` allows a nesting saved earlier (sync, saving a screenshot).
  static func validateDestination(_ topic: Topic, folder: URL, among supplied: [Topic]? = nil, nested: Bool = false)
    throws
  {
    if supplied == nil && !CloudFolders.shared.readable { throw CloudFailure.invalid }
    let list = supplied ?? (Topics.local + CloudFolders.shared.allTopics)
    let target = try checkedDestination(folder.path)
    for other in list where other.id != topic.id && other.savesLocally {
      let existing = try checkedDestination(other.folder)
      if sameDestination(target, existing) {
        throw CloudFailure(
          LF("folders.topic.folderAlreadyUsedChoose", other.displayName, topic.displayName))
      }
      if !nested, inside(target, existing) || inside(existing, target) { throw nestedError(other) }
    }
  }
  /// The directory is on a disk under /Volumes that is not mounted now; it must not be created on the system disk.
  static func volumeMissing(_ path: String) -> Bool {
    let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
    return parts.count >= 3 && parts[1] == "Volumes" && !fm.fileExists(atPath: "/Volumes/" + parts[2])
  }
  static func ensureVolume(_ path: String) throws {
    if volumeMissing(path) {
      throw CloudFailure(L("folders.topic.diskFolderNotConnected"))
    }
  }
  /// Local folder whose directory disappeared, although the app saved sessions into it before.
  static func missingLocal(_ topic: Topic) -> Bool {
    guard topic.cloudFolderID == nil, topic.savesLocally, !topic.folder.isEmpty, !fm.fileExists(atPath: topic.folder)
    else { return false }
    let key = SessionIndex.key(topic.destination) + "/"
    return SessionIndex.shared.all.contains { !$0.isCloud && $0.file.hasPrefix(key) }
  }
  /// New directory of a local folder after the old one disappeared; checks collisions and nesting.
  static func relocateLocal(_ topic: Topic, to url: URL) throws {
    guard CloudFolders.shared.readable else { throw CloudFailure.invalid }
    var list = storedLocal
    guard let i = list.firstIndex(where: { $0.id == topic.id }) else { throw CloudFailure.invalid }
    try validateDestination(topic, folder: url, among: local + CloudFolders.shared.allTopics)
    list[i].folder = url.path
    try storeLocal(list)
  }
  static var storedLocal: [Topic] {
    if let data = UserDefaults.standard.data(forKey: "topics"),
      let list = try? JSONDecoder().decode([Topic].self, from: data), !list.isEmpty
    {
      return list.map(localProjection)
    }
    return [
      Topic(
        id: "default", name: L("folders.topic.default"), detail: L("folders.topic.everydayScreenshots"),
        folder: destination.path, combined: false,
        combinedFile: AppLanguage.current == "cs" ? "Screenshoty.md" : "Screenshots.md")
    ]
  }
  static var local: [Topic] { storedLocal.filter { !CloudFolders.shared.migratedLocalIDs.contains($0.id) } }
  static func localProjection(_ saved: Topic) -> Topic {
    var topic = saved
    topic.uploadToCloud = nil
    topic.cloudOnly = nil
    return topic
  }
  static var all: [Topic] {
    let result = local + CloudFolders.shared.topics
    if !result.isEmpty { return result }
    var index = 1
    while true {
      let path = destination.appendingPathComponent(index == 1 ? "Local Notes" : "Local Notes \(index)").path
      let topic = Topic(
        id: "new-local-default", name: L("folders.topic.default"), detail: "", folder: path, combined: false,
        combinedFile: "Notes.md"
      )
      if (try? validateDestinations([topic] + CloudFolders.shared.allTopics)) != nil { return [topic] }
      index += 1
    }
  }
  // A new session starts in the folder saved to last.
  // A cloud folder without a local directory has nowhere to save, so it is not offered first.
  static func hasNoLocalDirectory(_ topic: Topic) -> Bool { topic.cloudFolderID != nil && topic.folder.isEmpty }
  static var initialTopic: Topic {
    let list = all
    let usable = list.filter { !hasNoLocalDirectory($0) }
    return usable.first { $0.id == UserDefaults.standard.string(forKey: "lastTopic") } ?? usable.first {
      $0.id == UserDefaults.standard.string(forKey: "defaultTopic")
    } ?? usable.first ?? defaultTopic
  }
  static func rememberLast(_ topic: Topic?) {
    if let topic, !isExportingDesign { UserDefaults.standard.set(topic.id, forKey: "lastTopic") }
  }
  static var defaultTopic: Topic {
    let list = all
    return list.first { $0.id == UserDefaults.standard.string(forKey: "defaultTopic") } ?? list[0]
  }
  /// Saves local folders without checks; the caller checks collisions itself.
  static func storeLocal(_ list: [Topic]) throws {
    UserDefaults.standard.set(try JSONEncoder().encode(list.filter { $0.cloudFolderID == nil }), forKey: "topics")
    prepareLocalDirectories()
  }
  /// The local folder's directory is created right away, not with the first session (otherwise settings show a path that is not on disk).
  /// A directory that disappeared after sessions were saved is not created again: the app asks where the folder moved (missingLocal).
  static func prepareLocalDirectories() {
    for topic in local
    where topic.savesLocally && !topic.folder.isEmpty && !fm.fileExists(atPath: topic.folder)
      && !volumeMissing(topic.folder) && !missingLocal(topic)
    {
      do { try fm.createDirectory(at: topic.destination, withIntermediateDirectories: true) } catch {
        NSLog("Local folder directory not created: %@", error.localizedDescription)
      }
    }
  }
  static func save(_ list: [Topic], defaultID: String) throws {
    guard CloudFolders.shared.readable else { throw CloudFailure.invalid }
    let local = list.filter { $0.cloudFolderID == nil }
    try validateDestinations(local + CloudFolders.shared.allTopics)
    let data = try JSONEncoder().encode(local)
    UserDefaults.standard.set(data, forKey: "topics")
    UserDefaults.standard.set(defaultID, forKey: "defaultTopic")
  }
}
