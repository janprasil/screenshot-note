import AppKit

/// Subfolder of a cloud folder from the server; parent nil = first level, at most two levels.
struct CloudSubfolder: Codable, Equatable {
  let id: UUID
  var parent: UUID?
  var name: String
  var revision: String
}

/// Subfolder in the API response (revision as a string or a number).
struct RemoteSubfolder: Decodable {
  let id: UUID
  let parent_id: UUID?
  let name: String
  let revision: FlexibleString
  var value: CloudSubfolder { CloudSubfolder(id: id, parent: parent_id, name: name, revision: revision.value) }
}

let maxSubfolders = 500

/// User input is converted to NFC and trimmed before the check.
func cleanSubfolderName(_ value: String) -> String {
  value.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
}
/// Name rules are the same as on the server (web/lib/subfolder-model.ts).
func validSubfolderName(_ name: String) -> Bool {
  let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
  return (1...100).contains(name.unicodeScalars.count) && name.utf8.count <= 255
    && name.unicodeScalars.elementsEqual(name.precomposedStringWithCanonicalMapping.unicodeScalars)
    && !name.hasPrefix(" ") && !name.hasSuffix(" ") && !name.unicodeScalars.contains(where: { forbidden.contains($0) })
    && !name.hasPrefix(".") && name.lowercased() != "assets"
}
/// Stricter rule only for a name the user types: up to 50 characters, letters, digits, space, - and _. Older names stay valid.
func validNewSubfolderName(_ name: String) -> Bool {
  let allowed = CharacterSet.letters.union(.decimalDigits).union(.nonBaseCharacters).union(
    CharacterSet(charactersIn: " -_"))
  return validSubfolderName(name) && name.count <= 50 && name.unicodeScalars.allSatisfy { allowed.contains($0) }
}
/// Compares names like the default macOS volume (ignoring case and character composition).
func subfolderNameKey(_ name: String) -> String {
  name.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
}

/// The valid part of the tree: a known first-level parent, valid names unique within the parent; the rest is dropped.
func validSubfolderTree(_ list: [CloudSubfolder]) -> [CloudSubfolder] {
  var seen = Set<UUID>()
  var names = Set<String>()
  var result: [CloudSubfolder] = []
  let top = list.filter { $0.parent == nil }
  let firstLevel = Set(top.map(\.id))
  for item in top + list.filter({ $0.parent != nil })
  where result.count < maxSubfolders && !seen.contains(item.id) && validSubfolderName(item.name)
    && (item.parent == nil || (firstLevel.contains(item.parent!) && seen.contains(item.parent!)))
  {
    let key = (item.parent?.uuidString ?? "") + "/" + subfolderNameKey(item.name)
    guard !names.contains(key), item.revision.count <= 40 else { continue }
    seen.insert(item.id)
    names.insert(key)
    result.append(item)
  }
  return result
}
/// The tree in display order: first level by name, each followed by its children.
func orderedSubfolders(_ list: [CloudSubfolder]) -> [(CloudSubfolder, Int)] {
  func sorted(_ items: [CloudSubfolder]) -> [CloudSubfolder] {
    items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }
  return sorted(list.filter { $0.parent == nil }).flatMap { top in
    [(top, 0)] + sorted(list.filter { $0.parent == top.id }).map { ($0, 1) }
  }
}

/// Subfolder choice for capture: the key is the ID (cloud) or a relative path (local folder).
struct SubfolderChoice: Equatable {
  let key: String
  let name: String
  let depth: Int
  let parent: String?
}

/// Directories inside a local folder, whatever their name: no hidden items, symlinks, images or video frames.
func childDirectories(_ url: URL) throws -> [URL] {
  try fm.contentsOfDirectory(
    at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]
  ).filter { child in
    let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    return values.isDirectory == true && values.isSymbolicLink != true
      && child.lastPathComponent.lowercased() != "assets" && !child.lastPathComponent.hasSuffix(".frames")
  }
  .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
}
/// Local subfolders up to depth 2 (without assets and hidden items).
func localSubfolders(_ base: URL) -> [SubfolderChoice] {
  // macOS returns names decomposed; keys and names are NFC like on the server.
  func children(_ url: URL) -> [String] {
    ((try? childDirectories(url)) ?? []).map { $0.lastPathComponent.precomposedStringWithCanonicalMapping }
      .filter(validSubfolderName)
  }
  var result: [SubfolderChoice] = []
  for top in children(base).prefix(maxSubfolders) {
    result.append(SubfolderChoice(key: top, name: top, depth: 0, parent: nil))
    for child in children(base.appendingPathComponent(top, isDirectory: true)).prefix(maxSubfolders) {
      result.append(SubfolderChoice(key: top + "/" + child, name: child, depth: 1, parent: top))
    }
  }
  return Array(result.prefix(maxSubfolders))
}

/// Subfolders of the folder for the capture picker.
func subfolderChoices(_ topic: Topic) -> [SubfolderChoice] {
  if topic.cloudFolderID != nil {
    return orderedSubfolders(topic.subfolders ?? []).map {
      SubfolderChoice(
        key: $0.0.id.uuidString.lowercased(), name: $0.0.name, depth: $0.1, parent: $0.0.parent?.uuidString.lowercased()
      )
    }
  }
  guard topic.savesLocally, !topic.folder.isEmpty, let base = try? Topics.checkedDestination(topic.folder) else {
    return []
  }
  return localSubfolders(base)
}

/// Readable subfolder path "Parent › Child"; an unknown key is nil.
func subfolderPath(_ key: String?, in topic: Topic) -> String? {
  guard let key, let choice = subfolderChoices(topic).first(where: { $0.key == key }) else { return nil }
  let parent = choice.parent.flatMap { p in subfolderChoices(topic).first { $0.key == p }?.name }
  return [parent, choice.name].compactMap { $0 }.joined(separator: " › ")
}

/// Relative path of a local subfolder: only valid names, at most two levels, no `..`.
func validLocalSubfolderPath(_ path: String) -> Bool {
  let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
  return (1...2).contains(parts.count) && parts.allSatisfy(validSubfolderName)
}

/// Directory where a new session of a local folder is saved; the subfolder is created if needed.
func localSubfolderDirectory(_ topic: Topic, _ key: String?) throws -> URL {
  guard let key, topic.cloudFolderID == nil else { return topic.destination }
  guard validLocalSubfolderPath(key) else { throw CloudFailure(L("folders.subfolders.invalidSubfolderName")) }
  let url = topic.destination.appendingPathComponent(key, isDirectory: true)
  try fm.createDirectory(at: url, withIntermediateDirectories: true)
  return url
}

/// Last chosen subfolder per folder.
enum LastSubfolder {
  static let key = "lastSubfolder"
  static func get(_ topic: Topic) -> String? {
    (UserDefaults.standard.dictionary(forKey: key) as? [String: String])?[topic.id]
  }
  static func set(_ topic: Topic, _ value: String?) {
    guard !isExportingDesign else { return }
    var all = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
    all[topic.id] = value
    UserDefaults.standard.set(all, forKey: key)
  }
}
