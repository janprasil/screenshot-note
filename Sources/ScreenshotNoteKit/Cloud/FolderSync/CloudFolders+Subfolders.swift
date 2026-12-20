import Foundation

// MARK: - Subfolders
private struct CreatedSubfolder: Decodable {
  let id: UUID
  let parent_id: UUID?
  let name: String
  let revision: FlexibleString
  let subfolders_revision: FlexibleString?
}
private struct Location: Decodable {
  let subfolder_id: UUID?
  let location_revision: FlexibleString
}
private struct LocationConflict: Decodable { let current: Location }

extension CloudFolders {
  /// Session directory of a subfolder from the last pass; an unknown subfolder is the folder root.
  func container(_ subfolder: String?, base: URL) -> URL {
    guard let subfolder, let id = UUID(uuidString: subfolder) else { return base }
    return resolvedSubfolders[SessionIndex.key(base)]?[id] ?? base
  }
  /// The root or a subfolder that has a directory in this pass; otherwise the location does not change.
  func resolved(_ subfolder: String?, base: URL) -> Bool {
    subfolder.flatMap(UUID.init(uuidString:)).map { resolvedSubfolders[SessionIndex.key(base)]?[$0] != nil } ?? true
  }
  /// Subfolder by directory: nil = root, .some(nil) does not exist; an unknown directory is nil.
  private func subfolder(at directory: URL, base: URL) -> String?? {
    let key = SessionIndex.key(directory)
    if key == SessionIndex.key(base) { return .some(nil) }
    // By directory identity; the path may differ in case.
    let identity = itemIdentity(directory)
    return (resolvedSubfolders[SessionIndex.key(base)] ?? [:]).first {
      SessionIndex.key($0.value) == key || (identity != nil && itemIdentity($0.value) == identity)
    }.map { .some($0.key.uuidString.lowercased()) }
  }
  /// Actual name of the item on disk (the default volume is case-insensitive in paths).
  private func diskName(_ url: URL) -> String {
    let identity = itemIdentity(url)
    return ((try? fm.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []).first {
      itemIdentity(url.deletingLastPathComponent().appendingPathComponent($0)) == identity
    } ?? url.lastPathComponent
  }
  /// Directory the session lies in: the Markdown of a flat session, otherwise the parent directory of an older subfolder.
  func home(_ record: SessionRecord, base: URL) -> URL {
    record.file.isEmpty
      ? base
      : isRoot(record, base) || record.stem != nil
        ? URL(fileURLWithPath: record.file).deletingLastPathComponent() : record.directory.deletingLastPathComponent()
  }
  /// Directory with assets/ of a flat session: next to the Markdown; a Markdown moved earlier without images has them in the root.
  func imageHome(_ record: SessionRecord, base: URL) -> URL {
    let home = home(record, base: base)
    guard record.stem == nil, let first = record.images.first, !first.contains("/"),
      !fm.fileExists(atPath: home.appendingPathComponent("assets/" + first).path),
      fm.fileExists(atPath: base.appendingPathComponent("assets/" + first).path)
    else { return home }
    return base
  }
  /// Subfolder directories up to depth 2 by identity.
  private func subfolderDirectories(_ base: URL) -> [String: URL] {
    var result: [String: URL] = [:]
    func children(_ url: URL) -> [URL] {
      ((try? fm.contentsOfDirectory(
        at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? [])
        .filter {
          let v = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
          return v?.isDirectory == true && v?.isSymbolicLink != true && $0.lastPathComponent != "assets"
        }
    }
    for top in children(base).prefix(5000) {
      if let id = itemIdentity(top) { result[id] = top }
      for child in children(top).prefix(5000) { if let id = itemIdentity(child) { result[id] = child } }
    }
    return result
  }
  /// The server tree on disk: directory by ID and identity, renames and moves atomically, new ones are created.
  /// A foreign directory with the same name is never merged, the subfolder gets a suffix. Returns directories of deleted subfolders.
  @discardableResult func applySubfolders(_ topic: Topic, base: URL) -> [(UUID, URL)] {
    let index = SessionIndex.shared
    let links = index.subfolderLinks(base: base)
    let key = SessionIndex.key(base)
    // An older server does not send the tree: the last known mapping stays.
    guard let list = topic.subfolders else {
      resolvedSubfolders[key] = links.compactMapValues {
        fm.fileExists(atPath: $0.path) ? URL(fileURLWithPath: $0.path, isDirectory: true) : nil
      }
      return []
    }
    var resolved: [UUID: URL] = [:]
    var claimed = Set<String>()
    var scanned: [String: URL]?
    func locate(_ link: SubfolderLink) -> URL? {
      guard let inode = link.inode else { return nil }
      let url = URL(fileURLWithPath: link.path, isDirectory: true)
      if itemIdentity(url) == inode { return url }
      if scanned == nil { scanned = subfolderDirectories(base) }
      return scanned?[inode].flatMap { itemIdentity($0) == inode ? $0 : nil }
    }
    for (item, _) in orderedSubfolders(list) {
      guard let parent = item.parent.map({ resolved[$0] }) ?? base else { continue }
      // The mapping is reread: renaming the parent shifted the children's paths.
      let current = index.subfolderLinks(base: base)[item.id].flatMap(locate).flatMap {
        claimed.contains(itemIdentity($0) ?? "") ? nil : $0
      }
      let identity = current.flatMap(itemIdentity)
      // A free name in the parent; one taken by another directory gets a suffix.
      let name = uniqueName(item.name) { candidate in
        let url = parent.appendingPathComponent(candidate)
        guard fm.fileExists(atPath: url.path) else { return false }
        return identity == nil || itemIdentity(url) != identity
      }
      var target = parent.appendingPathComponent(name, isDirectory: true)
      if let current {
        let old = SessionIndex.key(current)
        if old != SessionIndex.key(target) || diskName(current) != name {
          if rename(current.path, target.path) == 0 {
            index.movePaths(from: old, to: SessionIndex.key(target))
            scanned = nil
          } else {
            target = current
          }
        }
      } else {
        guard (try? fm.createDirectory(at: target, withIntermediateDirectories: false)) != nil else { continue }
      }
      resolved[item.id] = target
      if let id = itemIdentity(target) { claimed.insert(id) }
      index.setSubfolderLink(
        base: base, item.id, SubfolderLink(path: SessionIndex.key(target), inode: itemIdentity(target)))
    }
    // Subfolders deleted on the server: the mapping goes, an empty directory is cleaned up after the trash is processed.
    var orphans: [(UUID, URL)] = []
    let alive = Set(list.map(\.id))
    for (id, link) in links where !alive.contains(id) {
      if let url = locate(link), !claimed.contains(itemIdentity(url) ?? "") {
        orphans.append((id, url))
      } else {
        index.setSubfolderLink(base: base, id, nil)
      }
    }
    resolvedSubfolders[key] = resolved
    return orphans.sorted { $0.1.path.count > $1.1.path.count }
  }
  /// The directory of a deleted subfolder disappears only when nothing is left in it; otherwise it stays as a plain directory.
  func removeOrphans(_ orphans: [(UUID, URL)], base: URL) {
    for (id, url) in orphans {
      SessionIndex.shared.setSubfolderLink(base: base, id, nil)
      guard fm.fileExists(atPath: url.path) else { continue }
      let files =
        (fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])?
        .allObjects as? [URL] ?? []).filter {
          (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        }
      // An unchanged generated combined file counts as empty.
      if !hasForeignHiddenItems(url),
        files.allSatisfy({
          SessionIndex.shared.generated($0) != nil && SessionIndex.shared.generated($0) == fileHash($0)
        })
      {
        try? recycle(url)
      } else {
        let text = LF("cloud.subfolders.subfolderNoLongerCloud", url.lastPathComponent)
        if !messages.contains(text) { notify(text) }
      }
    }
  }
  /// Moves a session to another directory: Markdown, images with video and context; taken names get a suffix.
  /// `from` is the directory its images are in (for a move from Finder the Markdown already moved itself).
  func relocate(_ record: SessionRecord, from: URL, to target: URL, base: URL) -> SessionRecord? {
    guard record.trashed != true, record.stem == nil else { return nil }
    let index = SessionIndex.shared
    guard bestEffort("relocate directory", { try fm.createDirectory(at: target, withIntermediateDirectories: true) })
    else { return nil }
    if !isRoot(record, base) {
      // An older session directory moves as a whole.
      let directory = record.directory
      let markdown = URL(fileURLWithPath: record.file).lastPathComponent
      guard fm.fileExists(atPath: directory.path) else { return nil }
      if SessionIndex.key(directory.deletingLastPathComponent()) == SessionIndex.key(target) { return record }
      let destination = target.appendingPathComponent(
        mergedName(directory.lastPathComponent) { fm.fileExists(atPath: target.appendingPathComponent($0).path) },
        isDirectory: true)
      guard bestEffort("relocate session directory move", { try fm.moveItem(at: directory, to: destination) }) else {
        return nil
      }
      var next = record
      next.file = SessionIndex.key(destination.appendingPathComponent(markdown))
      next.inode = itemIdentity(destination)
      index.put(next)
      return next
    }
    var next = record
    var markdown = URL(fileURLWithPath: record.file)
    guard fm.fileExists(atPath: markdown.path) else { return nil }
    if SessionIndex.key(markdown.deletingLastPathComponent()) != SessionIndex.key(target) {
      let stem = markdown.deletingPathExtension().lastPathComponent
      let destination = target.appendingPathComponent(
        mergedName(stem) { fm.fileExists(atPath: target.appendingPathComponent($0 + ".md").path) } + ".md")
      guard bestEffort("relocate session move", { try fm.moveItem(at: markdown, to: destination) }) else { return nil }
      if let hash = next.files.removeValue(forKey: markdown.lastPathComponent) {
        next.files[destination.lastPathComponent] = hash
      }
      markdown = destination
      next.file = SessionIndex.key(destination)
    }
    var renamed: [String: String] = [:]
    if SessionIndex.key(from) != SessionIndex.key(target) {
      let sourceAssets = from.appendingPathComponent("assets")
      let targetAssets = target.appendingPathComponent("assets")
      let own = Set(ownImages(record, container: from))
      for image in record.images where fm.fileExists(atPath: sourceAssets.appendingPathComponent(image).path) {
        let stem = (image as NSString).deletingPathExtension
        let ext = (image as NSString).pathExtension
        let name =
          mergedName(stem) { candidate in
            [ext, "context.json", "har", "mp4", "frames", videoElementsExtension].contains {
              fm.fileExists(atPath: targetAssets.appendingPathComponent(candidate + "." + $0).path)
            }
          } + "." + ext
        let sources =
          [sourceAssets.appendingPathComponent(image)] + assetContextFiles(sourceAssets, image)
          + assetVideoFiles(sourceAssets, image)
        let targets =
          [targetAssets.appendingPathComponent(name)] + assetContextFiles(targetAssets, name)
          + assetVideoFiles(targetAssets, name)
        // An image that did not move keeps its name; only one that really reached the target gets a new name.
        bestEffort("relocate assets directory") {
          try fm.createDirectory(at: targetAssets, withIntermediateDirectories: true)
        }
        // Each file separately as before; the image (first source) decides the name.
        var placed = false
        for (n, (source, destination)) in zip(sources, targets).enumerated() where fm.fileExists(atPath: source.path) {
          let ok = bestEffort(
            "relocate image move",
            {
              if own.contains(image) {
                try fm.moveItem(at: source, to: destination)
              } else {
                try fm.copyItem(at: source, to: destination)
              }
            })
          // An image that did not move: the files next to it stay with it (under a new name they would be orphaned).
          if n == 0 {
            placed = ok
            if !ok { break }
          }
        }
        if placed && name != image { renamed[image] = name }
      }
    }
    if !renamed.isEmpty {
      // Taken name: the record and the Markdown links point to the renamed image.
      next.images = next.images.map { renamed[$0] ?? $0 }
      next.notes = Dictionary(next.notes.map { (renamed[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
      next.imageComments = next.imageComments.map {
        Dictionary($0.map { (renamed[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
      }
      for (old, new) in renamed {
        let o = (old as NSString).deletingPathExtension
        let n = (new as NSString).deletingPathExtension
        for (from, to) in [
          (old, new), (o + ".context.json", n + ".context.json"), (o + ".har", n + ".har"), (o + ".mp4", n + ".mp4"),
          (o + "." + videoElementsExtension, n + "." + videoElementsExtension),
        ] { if let hash = next.files.removeValue(forKey: "assets/" + from) { next.files["assets/" + to] = hash } }
      }
      if let text = (try? boundedData(markdown, max: markdownReadLimit)).flatMap({ String(data: $0, encoding: .utf8) })
      {
        let key = markdown.lastPathComponent
        let pristine = fileHash(markdown) == next.files[key]
        let output = rewriteImageLinks(text, order: record.images, rename: renamed)
        if output != text,
          bestEffort("relocated image links write", { try Data(output.utf8).write(to: markdown, options: .atomic) })
        {
          if pristine {
            next.files[key] = sessionFingerprint(Data(output.utf8))
            next.length = (output as NSString).length
            next.hash = sessionFingerprint(Data(output.utf8))
            next.heading = firstLine(output)
          }
        }
      }
    }
    index.put(next)
    writeSessionTag(markdown, record.id)
    return next
  }
  /// Session moved in Finder: a known subfolder goes to the server, otherwise it moves back to where the cloud has it.
  @MainActor func applyLocalMoves(
    _ moves: [(SessionRecord, URL)], topic: Topic, base: URL, active: inout [RemoteNoteList.Note],
    endpoint: CloudEndpoint, token: String
  ) async throws {
    let index = SessionIndex.shared
    func back(_ record: SessionRecord, _ message: String?) {
      let expected = container(record.subfolder, base: base)
      _ = relocate(record, from: expected, to: expected, base: base)
      if let message, !messages.contains(message) { notify(message) }
    }
    func patch(_ id: String, _ subfolder: UUID?, _ revision: String) {
      if let i = active.firstIndex(where: { $0.id.uuidString.lowercased() == id }) {
        active[i].subfolder_id = subfolder
        active[i].location_revision = FlexibleString(revision)
      }
    }
    for (record, actual) in moves {
      let expected = container(record.subfolder, base: base)
      let root = SessionIndex.key(base)
      let inside = SessionIndex.key(actual)
      let relative = inside.hasPrefix(root + "/") ? String(inside.dropFirst(root.count + 1)) : actual.lastPathComponent
      guard let target = subfolder(at: actual, base: base) else {
        back(record, LF("cloud.subfolders.directoryNotCloudSubfolder", relative))
        continue
      }
      // Only the author or an admin moves someone else's session in a team folder.
      let listed = active.first { $0.id.uuidString.lowercased() == record.id }
      let author = listed?.author?.id?.uuidString.lowercased() ?? record.authorID
      // Without a known location revision (first pass after a server upgrade) the server wins if it moved the session meanwhile.
      if record.location == nil, let listed, listed.subfolder != record.subfolder {
        var moved = record
        moved.subfolder = listed.subfolder
        moved.location = listed.location_revision?.value
        index.put(moved)
        _ = relocate(moved, from: expected, to: container(moved.subfolder, base: base), base: base)
        continue
      }
      guard topic.canManageCloudFolder || (account != nil && author == account?.0.uuidString.lowercased()) else {
        back(
          record,
          LF("cloud.subfolders.onlyAuthorTeamAdmin", record.title)
        )
        continue
      }
      let revision =
        record.location ?? active.first { $0.id.uuidString.lowercased() == record.id }?.location_revision?.value ?? "0"
      let body = try JSONSerialization.data(withJSONObject: [
        "subfolder_id": target.map { $0 as Any } ?? NSNull(), "location_revision": revision,
      ])
      do {
        let data = try await send(endpoint, "/api/v1/sessions/" + record.id + "/move", "POST", token, body)
        guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
        let result = try APIEnvelope<Location>.decode(data)
        guard var next = relocate(record, from: expected, to: actual, base: base) else { continue }
        next.subfolder = result.subfolder_id?.uuidString.lowercased()
        next.location = result.location_revision.value
        index.put(next)
        patch(record.id, result.subfolder_id, result.location_revision.value)
      } catch let failure as CloudFailure where failure.status == 409 && failure.code == .locationConflict {
        guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
        // The server wins: the session goes where the cloud has it.
        guard
          let current = failure.details.flatMap({ try? JSONDecoder().decode(LocationConflict.self, from: $0) })?.current
        else {
          back(record, nil)
          continue
        }
        var moved = record
        moved.subfolder = current.subfolder_id?.uuidString.lowercased()
        moved.location = current.location_revision.value
        index.put(moved)
        _ = relocate(moved, from: expected, to: container(moved.subfolder, base: base), base: base)
        patch(record.id, current.subfolder_id, current.location_revision.value)
        let text = LF("cloud.subfolders.someoneElseMovedMeantime", record.title)
        if !messages.contains(text) { notify(text) }
      } catch let failure as CloudFailure where failure.status == 409 && failure.code == .sessionTrashed {
        continue
      } catch let failure as CloudFailure where failure.isRoleForbidden {
        back(
          record,
          LF("cloud.subfolders.onlyAuthorTeamAdmin", record.title)
        )
      }  // A bare 404 (proxy, deploy) falls into the transient error below.
      catch let failure as CloudFailure where [400, 409].contains(failure.status) || failure.isConfirmedNotFound {
        back(record, LF("cloud.subfolders.notMovedCloudMoved", record.title))
      } catch {
        guard isCurrent(topic, token: token) else { throw error }
        // Transient error: the files stay, the move is retried in the next pass.
        localMoves.insert(record.id)
      }
    }
  }
  /// New subfolder of a cloud folder: the server first (own ID for retries), then the directory on disk.
  @MainActor func createSubfolder(_ topic: Topic, name raw: String, parent: UUID?, id: UUID = UUID()) async throws
    -> CloudSubfolder
  {
    let name = cleanSubfolderName(raw)
    guard validSubfolderName(name) else { throw Self.invalidSubfolderName }
    guard let c = currentConnection(), let endpoint = CloudEndpoint(c.endpoint), let folder = topic.cloudFolderID,
      topic.cloudOrigin == c.endpoint
    else { throw CloudFailure.invalid }
    activate(c)
    guard let record = records.first(where: { matches($0, topic) && $0.unavailable != true }) else {
      throw CloudFailure.invalid
    }
    guard record.topic.canManageCloudFolder else { throw Self.subfolderForbidden }
    var body: [String: Any] = ["id": id.uuidString.lowercased(), "name": name]
    if let parent { body["parent_id"] = parent.uuidString.lowercased() }
    let data: Data
    do {
      data = try await send(
        endpoint, "/api/v1/folders/" + folder.uuidString.lowercased() + "/subfolders", "POST", c.token,
        try JSONSerialization.data(withJSONObject: body))
    } catch let failure as CloudFailure {
      if failure.has(.parentNotFound, .subfolderConflict) { await refresh(c) }
      throw Self.friendlySubfolder(failure)
    }
    let created = try APIEnvelope<CreatedSubfolder>.decode(data)
    guard currentConnection()?.token == c.token, created.id == id, created.parent_id == parent,
      let i = records.firstIndex(where: { matches($0, topic) })
    else { throw CloudFailure.invalid }
    let value = CloudSubfolder(id: id, parent: parent, name: created.name, revision: created.revision.value)
    var updated = records
    var tree = updated[i].subfolders ?? []
    tree.removeAll { $0.id == id }
    tree.append(value)
    updated[i].subfolders = validSubfolderTree(tree)
    updated[i].subfoldersRevision = created.subfolders_revision?.value ?? updated[i].subfoldersRevision
    try persist(updated)
    // The directory is created only after the server confirms and is mapped by identity.
    if !updated[i].folder.isEmpty, let base = try? Topics.checkedDestination(updated[i].folder),
      fm.fileExists(atPath: base.path)
    {
      applySubfolders(updated[i].topic, base: base)
    }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    return value
  }
  /// Directory of a subfolder on this Mac (mapping by identity), or nil.
  func subfolderDirectory(_ topic: Topic, _ id: UUID) -> URL? {
    guard !topic.folder.isEmpty, let base = try? Topics.checkedDestination(topic.folder) else { return nil }
    if let url = resolvedSubfolders[SessionIndex.key(base)]?[id], fm.fileExists(atPath: url.path) { return url }
    return SessionIndex.shared.subfolderLinks(base: base)[id].flatMap {
      fm.fileExists(atPath: $0.path) ? URL(fileURLWithPath: $0.path, isDirectory: true) : nil
    }
  }
  static var invalidSubfolderName: CloudFailure {
    CloudFailure(
      L(
        "cloud.subfolders.subfolderName1100Characters"
      ), status: 400, code: .invalidSubfolderName)
  }
  static var subfolderForbidden: CloudFailure {
    CloudFailure(
      L("common.onlyTeamOwnersAdmins"), status: 403, code: .roleForbidden)
  }
  static func friendlySubfolder(_ failure: CloudFailure) -> CloudFailure {
    switch failure.code {
    case .subfolderNameTaken?: return failure.withMessage(L("common.subfolderNameAlreadyExists"))
    case .subfolderDepthLimit?: return failure.withMessage(L("cloud.subfolders.subfoldersMostTwoLevels"))
    case .subfolderLimit?: return failure.withMessage(L("cloud.subfolders.folderMost500Subfolders"))
    case .parentNotFound?, .subfolderConflict?:
      return failure.withMessage(L("cloud.subfolders.subfoldersChangedMeantimeCurrent"))
    case .invalidSubfolderName?: return failure.withMessage(invalidSubfolderName.message)
    case .roleForbidden?: return failure.withMessage(subfolderForbidden.message)
    case nil where failure.status == 404:
      return failure.withMessage(L("cloud.subfolders.serverDoesntSupportSubfolders"))
    default: return friendly(failure)
    }
  }
}
