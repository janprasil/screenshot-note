import Foundation

// Download receipt; an older version was only the text "fingerprint\ndirectory".
struct DownloadReceipt: Codable {
  var fingerprint: String
  var name: String
  var updated: String? = nil
  var shas: [String]? = nil
  var files: [String: String]? = nil
  var note: RemoteNote? = nil
}
// MARK: - Web link to a session outside the downloaded folders
private struct LinkedNote: Decodable {
  let id: UUID
  let title: String
  let folder_id: UUID?
  let deleting: Bool?
  let trashed_at: String?
}
/// Where the linked session is according to the server: in a downloaded folder (not arrived yet), in a folder without a local directory,
/// in a folder with sync turned off (local copy), or outside the folders this Mac knows.
enum LinkedFolder {
  case synced(Topic)
  case unmapped(Topic, title: String)
  case stopped(Topic, local: Topic, title: String)
  case unknown
}
extension CloudFolders {
  func cloudRecord(_ id: UUID, topic: Topic, base: URL, body: String, images names: [String], note: RemoteNote)
    -> SessionRecord
  {
    SessionRecord(
      id: id.uuidString.lowercased(), file: "", start: 0, length: (body as NSString).length,
      hash: sessionFingerprint(Data(body.utf8)), heading: firstLine(body), title: note.title, comment: note.comment,
      template: note.template, images: names,
      notes: Dictionary(zip(names, note.captions), uniquingKeysWith: { a, _ in a }), combined: false, footer: "",
      files: [:], seen: 0, base: SessionIndex.key(base), folder: topic.cloudFolderID?.uuidString.lowercased(),
      owner: topic.cloudOwnerID?.uuidString.lowercased(), origin: topic.cloudOrigin, author: note.author?.name,
      authorID: note.author?.id?.uuidString.lowercased(), tags: note.markdownTags.isEmpty ? nil : note.markdownTags)
  }
  /// An older `<uuid>/Note.md` download is renamed if nobody edited it; an edited one stays in place.
  private func migrateSeparate(
    _ id: UUID, note: RemoteNote, created: String?, topic: Topic, base: URL, endpoint: CloudEndpoint, owner: UUID
  ) -> SessionRecord? {
    let lower = id.uuidString.lowercased()
    let receipt = readReceipt(receiptFile(endpoint, owner: owner, base: base, id: id))
    let name = receipt?.name ?? lower
    guard name == lower || (name.hasPrefix(lower + "-") && name.count == lower.count + 13) else { return nil }
    let directory = base.appendingPathComponent(name, isDirectory: true)
    let markdown = directory.appendingPathComponent("Note.md")
    guard let data = try? boundedData(markdown, max: markdownReadLimit), let text = String(data: data, encoding: .utf8),
      let (body, metadata) = legacyCloudBody(text)
    else { return nil }
    var record = cloudRecord(id, topic: topic, base: base, body: body, images: metadata.images, note: note)
    record.title = metadata.title
    record.comment = metadata.comment
    record.template = metadata.template
    record.notes = metadata.imageNotes
    record.file = SessionIndex.key(markdown)
    record.files = receipt?.files ?? [:]
    record.updated = receipt?.updated
    record.created = created
    record.digest = receipt?.fingerprint
    record.shas = receipt?.shas
    if let files = receipt?.files, sessionFingerprint(Data(body.utf8)) == metadata.bodyHash,
      directoryUnmodified(directory, files)
    {
      let readable = uniqueName(
        readableSessionName(
          note.title, created: parseServerDate(created) ?? Date(), fallback: DefaultTitle.resolve(topic))
      ) { fm.fileExists(atPath: base.appendingPathComponent($0).path) }
      let target = base.appendingPathComponent(readable, isDirectory: true)
      let renamed = target.appendingPathComponent(readable + ".md")
      if (try? fm.moveItem(at: directory, to: target)) != nil {
        if (try? Data(body.utf8).write(to: renamed, options: .withoutOverwriting)) != nil {
          try? fm.removeItem(at: target.appendingPathComponent("Note.md"))
          var updated = files
          updated.removeValue(forKey: "Note.md")
          updated[readable + ".md"] = sessionFingerprint(Data(body.utf8))
          record.file = SessionIndex.key(renamed)
          record.files = updated
          record.inode = itemIdentity(target)
          writeSessionTag(target, lower)
          writeSessionTag(renamed, lower)
        } else {
          record.file = SessionIndex.key(target.appendingPathComponent("Note.md"))
          record.files = [:]
        }
      }
    }
    SessionIndex.shared.put(record)
    return record
  }
  /// Versions before #262 renamed a restored image and left its context under the old name.
  private func adoptLeftContext(_ record: SessionRecord, assets: URL) {
    for image in record.images {
      let old = (image as NSString).deletingPathExtension.replacingOccurrences(
        of: " [0-9]+$", with: "", options: .regularExpression)
      moveLeftContext(record, old + "." + (image as NSString).pathExtension, in: assets, to: assets, as: image)
    }
  }
  @MainActor func download(
    _ item: RemoteNoteList.Note, topic: Topic, base: URL, endpoint: CloudEndpoint, token: String
  ) async throws {
    let id = item.id
    let lower = id.uuidString.lowercased()
    let index = SessionIndex.shared
    guard isCurrent(topic, token: token), let owner = topic.cloudOwnerID else { throw CloudFailure.invalid }
    var record = index.cloud(id, base: base)
    if let saved = record, saved.stem != nil { record = nil }
    // A locally deleted session waits for confirmation and is not downloaded again.
    if let saved = record, saved.missingSince != nil || saved.held == true { return }
    // A session moved to .trash waits to be trashed on the web; it does not reappear in the root.
    // One moved back from .trash (the file is no longer there) is downloaded as before, even if the trash list is missing this pass.
    if let saved = record, let pending = saved.trashPending, saved.trashed != true, fm.fileExists(atPath: pending) {
      return
    }
    // A session restored on the web comes back from the trash.
    // A move from Finder waits for the server: nothing is downloaded or moved, the images still lie in the old place.
    if localMoves.contains(lower), record?.trashed != true { return }
    if let saved = record, saved.trashed == true { record = restoreSeparate(saved, base: base) }
    func exists(_ r: SessionRecord) -> Bool {
      isRoot(r, base) ? fm.fileExists(atPath: r.file) : fm.fileExists(atPath: r.directory.path)
    }
    // Location by the server: another subfolder means moving files (the server wins), not a new download.
    let want = container(item.subfolder, base: base)
    if var saved = record {
      if saved.subfolder != item.subfolder
        || (item.location_revision != nil && saved.location != item.location_revision?.value)
      {
        saved.subfolder = item.subfolder
        saved.location = item.location_revision?.value ?? saved.location
        index.put(saved)
        record = saved
      }
      // An older server does not know subfolders: the location on disk stays up to the user.
      if topic.subfolders != nil, !localMoves.contains(lower), resolved(item.subfolder, base: base), exists(saved),
        SessionIndex.key(home(saved, base: base)) != SessionIndex.key(want),
        let moved = relocate(saved, from: imageHome(saved, base: base), to: want, base: base)
      {
        record = moved
      }
    }
    func present(_ r: SessionRecord) -> Bool {
      !r.files.isEmpty && r.files.keys.allSatisfy { fm.fileExists(atPath: self.fileURL(r, $0, base: base).path) }
    }
    // Nothing is downloaded without a change on the server.
    // A changed revision (edit, comment, template) means a new rendering even without an updated_at change.
    // A session without a title is rendered again after a default title change too.
    // fallback: nil = older record, "" = the server has a title, otherwise the default title used.
    func fallbackCurrent(_ r: SessionRecord) -> Bool {
      guard let f = r.fallback else { return !r.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
      return f.isEmpty || f == DefaultTitle.resolve(topic)
    }
    if let saved = record, let updated = item.updated_at, saved.updated == updated,
      item.revision == nil || item.revision?.value == saved.revision,
      renderUpToDate(saved.render, title: saved.title, combined: false), fallbackCurrent(saved), present(saved)
    {
      return
    }
    let (note, stamp, digest) = try await fetchNote(id, endpoint: endpoint, token: token)
    let created = stamp?.created_at ?? item.created_at
    if record == nil {
      record = migrateSeparate(
        id, note: note, created: created, topic: topic, base: base, endpoint: endpoint, owner: owner)
    }
    if var saved = record, saved.digest == digest, Self.renderCurrent(saved, note, combined: false),
      fallbackCurrent(saved), present(saved)
    {
      saved.updated = stamp?.updated_at ?? item.updated_at
      saved.created = saved.created ?? created
      saved.revision = stamp?.revision?.value ?? saved.revision
      saved.render = cloudRenderVersion
      if saved != record { index.put(saved) }
      return
    }
    let data = try await images(note, topic: topic, endpoint: endpoint, token: token)
    let shas = data.map(sessionFingerprint)
    var contexts = try await contextAttachments(
      note, topic: topic, endpoint: endpoint, token: token, record: record, base: base, shas: shas)
    if let record { addLocalVideos(record, base: base, to: &contexts) }
    func sidecar(_ key: String) -> Bool { assetSidecarExtensions.contains { key.hasSuffix("." + $0) } }
    guard try Topics.checkedDestination(topic.folder) == base, isCurrent(topic, token: token) else {
      throw CloudFailure.invalid
    }
    try Topics.validateDestination(topic, folder: base, among: otherTopics, nested: true)
    func finished(_ file: URL, _ body: String, _ names: [String], _ files: [String: String]) -> SessionRecord {
      var next = cloudRecord(id, topic: topic, base: base, body: body, images: names, note: note)
      next.updated = stamp?.updated_at ?? item.updated_at
      next.created = record?.created ?? created
      next.digest = digest
      next.shas = shas
      next.revision = stamp?.revision?.value
      next.file = SessionIndex.key(file)
      next.files = files
      next.flat = true
      next.render = cloudRenderVersion
      next.imageTemplate = note.image_template
      next.imageComments = cloudImageComments(note, images: names)
      next.fallback =
        note.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? DefaultTitle.resolve(topic) : ""
      next.subfolder = item.subfolder
      next.location = item.location_revision?.value ?? record?.location
      return next
    }
    if let saved = record, !isRoot(saved, base), fm.fileExists(atPath: saved.directory.path),
      directoryUnmodified(saved.directory, saved.files)
    {
      // An older untouched subfolder is updated in place; it is flattened on the next sync.
      let directory = saved.directory
      let markdown = URL(fileURLWithPath: saved.file).lastPathComponent
      let names = note.images.map { "\($0.index).png" }
      let body = cloudSessionBody(
        note, images: names, contexts: contexts, assets: directory.appendingPathComponent("assets"),
        fallbackTitle: DefaultTitle.resolve(topic))
      var files: [String: Data] = [markdown: Data(body.utf8)]
      for (name, bytes) in zip(names, data) { files["assets/" + name] = bytes }
      try fm.createDirectory(at: directory.appendingPathComponent("assets"), withIntermediateDirectories: true)
      for (name, bytes) in files { try bytes.write(to: directory.appendingPathComponent(name), options: .atomic) }
      let sides = try writeContextAttachments(
        contexts, names: names, assets: directory.appendingPathComponent("assets"), previous: saved.files)
      for name in saved.files.keys where files[name] == nil && sides[name] == nil {
        try? fm.removeItem(at: directory.appendingPathComponent(name))
      }
      var next = finished(
        URL(fileURLWithPath: saved.file), body, names, files.mapValues(sessionFingerprint).merging(sides) { a, _ in a })
      next.flat = nil
      next.inode = itemIdentity(directory)
      index.put(next)
      writeSessionTag(directory, lower)
      writeSessionTag(directory.appendingPathComponent(markdown), lower)
      return
    }
    if let saved = record, exists(saved) {
      let flat = isRoot(saved, base)
      let markdown = URL(fileURLWithPath: saved.file)
      let stem = markdown.deletingPathExtension().lastPathComponent
      let folderAssets =
        flat
        ? imageHome(saved, base: base).appendingPathComponent("assets")
        : saved.directory.appendingPathComponent("assets")
      let incomplete = !present(saved)
      if incomplete { adoptLeftContext(saved, assets: folderAssets) }
      // An incomplete note looked edited and got a _cloud.md; once it takes over the cloud version, an untouched one goes.
      func removeCloudCopy() {
        let copy = markdown.deletingLastPathComponent().appendingPathComponent(stem + "_cloud.md")
        guard incomplete, let hash = saved.cloudCopy, fileHash(copy) == hash else { return }
        bestEffort("cloud copy removal") { try recycle(copy) }
      }
      var names: [String] = []
      for i in data.indices {
        names.append(
          i < saved.images.count
            ? saved.images[i]
            : (flat
              ? uniqueName(stem + "-\(i+1)") { assetStemTaken(folderAssets, $0) || names.contains($0 + ".png") }
                + ".png" : "\(i+1).png"))
      }
      // A missing attachment is not an edit: it is downloaded again next to its image.
      let unmodified =
        !saved.files.isEmpty
        && saved.files.allSatisfy {
          let url = fileURL(saved, $0.key, base: base)
          return fileHash(url) == $0.value || (sidecar($0.key) && !fm.fileExists(atPath: url.path))
        }
      if unmodified, saved.shas == shas,
        !flat
          || fileHash(markdown)
            == sessionFingerprint(
              Data(
                cloudSessionBody(
                  note, images: names, contexts: contexts, assets: folderAssets,
                  fallbackTitle: DefaultTitle.resolve(topic)
                ).utf8)),
        saved.title == note.title, saved.comment == note.comment,
        effectiveSessionTemplate(saved.template) == effectiveSessionTemplate(note.template),
        saved.images.map({ saved.notes[$0] ?? "" }) == note.captions,
        !note.template.contains("{author}") || saved.author == note.author?.name,
        (saved.tags ?? []) == note.markdownTags
      {
        // The untouched copy matches the cloud; only the server fingerprint is written.
        var same = saved
        same.files = saved.files.filter { !sidecar($0.key) }.merging(
          try writeContextAttachments(contexts, names: names, assets: folderAssets, previous: saved.files)
        ) { a, _ in a }
        same.digest = digest
        same.author = note.author?.name
        same.authorID = note.author?.id?.uuidString.lowercased()
        same.revision = stamp?.revision?.value
        same.updated = stamp?.updated_at ?? item.updated_at
        same.created = saved.created ?? created
        same.render = cloudRenderVersion
        same.imageTemplate = note.image_template
        same.imageComments = cloudImageComments(note, images: names)
        index.put(same)
        removeCloudCopy()
        return
      }
      if flat && unmodified {
        // An untouched flat session is updated in place; new screenshots get the next -N in the shared assets/.
        let body = cloudSessionBody(
          note, images: names, contexts: contexts, assets: folderAssets, fallbackTitle: DefaultTitle.resolve(topic))
        var files = [markdown.lastPathComponent: sessionFingerprint(Data(body.utf8))]
        try fm.createDirectory(at: folderAssets, withIntermediateDirectories: true)
        for (name, bytes) in zip(names, data) {
          let url = folderAssets.appendingPathComponent(name)
          if fileHash(url) != sessionFingerprint(bytes) { try bytes.write(to: url, options: .atomic) }
          files["assets/" + name] = sessionFingerprint(bytes)
        }
        try Data(body.utf8).write(to: markdown, options: .atomic)
        files.merge(try writeContextAttachments(contexts, names: names, assets: folderAssets, previous: saved.files)) {
          a, _ in a
        }
        index.put(finished(markdown, body, names, files))
        writeSessionTag(markdown, lower)
        removeCloudCopy()
        return
      }
      // The edited local copy stays; the cloud version goes next to it as <name>_cloud.md.
      var links: [String] = []
      var fresh: [Int: [String: Data]] = [:]
      for (position, (name, bytes)) in zip(names, data).enumerated() {
        let url = folderAssets.appendingPathComponent(name)
        let hash = fileHash(url)
        if hash == nil {
          try fm.createDirectory(at: folderAssets, withIntermediateDirectories: true)
          try bytes.write(to: url, options: .withoutOverwriting)
          links.append(name)
          fresh[position + 1] = contexts[position + 1]
        } else if hash == sessionFingerprint(bytes) {
          links.append(name)
        } else {
          links.append(
            try writeGeneratedCopy(
              bytes, to: folderAssets.appendingPathComponent((name as NSString).deletingPathExtension + "_cloud.png")
            ).lastPathComponent)
          fresh[position + 1] = contexts[position + 1]
        }
      }
      // Video and context only for newly written images; local files of an edited session are neither changed nor deleted.
      let videoFree = { (position: Int) -> Bool in
        !assetVideoFiles(folderAssets, links[position - 1]).contains { fm.fileExists(atPath: $0.path) }
          && !assetContextFiles(folderAssets, links[position - 1]).contains { fm.fileExists(atPath: $0.path) }
      }
      fresh = fresh.filter { videoFree($0.key) }
      // A video that already lies next to its image is linked from the copy too.
      for (position, side) in contexts where fresh[position] == nil && links[position - 1] == names[position - 1] {
        guard let json = side["video.json"],
          fm.fileExists(atPath: assetVideoFiles(folderAssets, names[position - 1])[0].path)
        else { continue }
        fresh[position] = ["video.keep": Data(), "video.json": json]
      }
      let sides = try writeContextAttachments(fresh, names: links, assets: folderAssets)
      let copy = markdown.deletingLastPathComponent().appendingPathComponent(stem + "_cloud.md")
      let text = Data(
        cloudSessionBody(
          note, images: links, contexts: fresh, assets: folderAssets, fallbackTitle: DefaultTitle.resolve(topic)
        ).utf8)
      if !fm.fileExists(atPath: copy.path) || fileHash(copy) == saved.cloudCopy {
        try text.write(to: copy, options: .atomic)
      }
      var kept = saved
      kept.fallback =
        note.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? DefaultTitle.resolve(topic) : ""
      kept.digest = digest
      kept.revision = stamp?.revision?.value
      kept.updated = stamp?.updated_at ?? item.updated_at
      kept.shas = shas
      // Images added on the web or from another draft lie in assets/ under these names; the note keeps its own ones.
      for i in links.indices.dropFirst(saved.images.count) {
        kept.images.append(links[i])
        kept.notes[links[i]] = note.captions[i]
        kept.files["assets/" + links[i]] = shas[i]
      }
      kept.cloudCopy = sessionFingerprint(text)
      kept.render = cloudRenderVersion
      kept.files.merge(sides) { _, b in b }
      // What stays missing in assets/ is no longer waited for, otherwise every sync would download the note again.
      kept.files = kept.files.filter {
        !$0.key.hasPrefix("assets/") || fm.fileExists(atPath: fileURL(kept, $0.key, base: base).path)
      }
      index.put(kept)
      return
    }
    // New session: "YYYY-MM-DD Title.md" in the root or a subfolder, images "YYYY-MM-DD Title-N.png" in its assets/.
    let home = want
    let homeAssets = home.appendingPathComponent("assets")
    try fm.createDirectory(at: homeAssets, withIntermediateDirectories: true)
    let stem = flatStem(
      readableSessionName(
        note.title, created: parseServerDate(record?.created ?? created) ?? Date(),
        fallback: DefaultTitle.resolve(topic)), in: home, base: base)
    var names: [String] = []
    for i in data.indices {
      names.append(
        uniqueName(stem + "-\(i+1)") { assetStemTaken(homeAssets, $0) || names.contains($0 + ".png") } + ".png")
    }
    let markdown = home.appendingPathComponent(stem + ".md")
    var files: [String: String] = [:]
    for (name, bytes) in zip(names, data) {
      try bytes.write(to: homeAssets.appendingPathComponent(name), options: .withoutOverwriting)
      files["assets/" + name] = sessionFingerprint(bytes)
    }
    let body = cloudSessionBody(
      note, images: names, contexts: contexts, assets: homeAssets, fallbackTitle: DefaultTitle.resolve(topic))
    files[markdown.lastPathComponent] = sessionFingerprint(Data(body.utf8))
    try Data(body.utf8).write(to: markdown, options: .withoutOverwriting)
    files.merge(try writeContextAttachments(contexts, names: names, assets: homeAssets)) { a, _ in a }
    index.put(finished(markdown, body, names, files))
    writeSessionTag(markdown, lower)
  }
  func uniqueStem(_ name: String, base: URL, home: URL? = nil) -> String {
    let used = Set(SessionIndex.shared.all.filter { $0.base == SessionIndex.key(base) }.compactMap(\.stem))
    let home = home ?? base
    return uniqueName(name) {
      used.contains($0) || fm.fileExists(atPath: base.appendingPathComponent("assets/" + $0 + "-1.png").path)
        || fm.fileExists(atPath: home.appendingPathComponent("assets/" + $0 + "-1.png").path)
        || fm.fileExists(atPath: self.trashURL(base).appendingPathComponent($0 + ".md").path)
    }
  }
  /// Older images `assets/<uuid>/N.png` are renamed if nobody edited them.
  func migrateCombined(
    _ id: UUID, created: String?, topic: Topic, base: URL, endpoint: CloudEndpoint, owner: UUID
  ) -> SessionRecord? {
    let lower = id.uuidString.lowercased()
    guard let receipt = readReceipt(receiptFile(endpoint, owner: owner, base: base, id: id, kind: "combined")),
      let note = receipt.note
    else { return nil }
    let assets = base.appendingPathComponent("assets")
    let legacy = assets.appendingPathComponent(lower)
    let stem = uniqueStem(
      readableSessionName(
        note.title, created: parseServerDate(created) ?? Date(), fallback: DefaultTitle.resolve(topic)), base: base)
    var names: [String] = []
    var files: [String: String] = [:]
    for image in note.images {
      let old = legacy.appendingPathComponent("\(image.index).png")
      let hash = fileHash(old)
      let recorded = receipt.files?["\(image.index).png"]
      let renamed = stem + "-\(image.index).png"
      let target = assets.appendingPathComponent(renamed)
      if hash == nil
        || (hash == recorded && !fm.fileExists(atPath: target.path) && (try? fm.moveItem(at: old, to: target)) != nil)
      {
        names.append(renamed)
        files["assets/" + renamed] = recorded ?? ""
      } else {
        names.append(lower + "/\(image.index).png")
        files["assets/" + lower + "/\(image.index).png"] = recorded ?? hash
      }
    }
    if (try? fm.contentsOfDirectory(atPath: legacy.path))?.filter({ !$0.hasPrefix(".") }).isEmpty == true {
      try? fm.removeItem(at: legacy)
    }
    var record = cloudRecord(id, topic: topic, base: base, body: "", images: names, note: note)
    record.combined = true
    record.files = files
    record.updated = receipt.updated
    record.created = created
    record.digest = receipt.fingerprint
    record.shas = receipt.shas
    record.note = note
    record.stem = stem
    SessionIndex.shared.put(record)
    return record
  }
  /// Image fingerprints the server has for a downloaded session.
  func serverImages(for target: PreviousSessionTarget, topic: Topic) -> (UUID, [String])? {
    guard let id = target.session.flatMap({ UUID(uuidString: $0) }) ?? cloudSessionID(target.original),
      let owner = topic.cloudOwnerID, let origin = topic.cloudOrigin, let endpoint = CloudEndpoint(origin),
      !topic.folder.isEmpty, let base = try? Topics.checkedDestination(topic.folder)
    else { return nil }
    // A session known to the index is never added to if it is in the trash or deleted from disk; an old receipt does not override that.
    if let record = SessionIndex.shared.cloud(id, base: base) {
      return record.trashed != true && record.askDelete != true && record.missingSince == nil
        ? record.shas.map { (id, $0) } : nil
    }
    let parent = URL(fileURLWithPath: target.path).deletingLastPathComponent()
    if let separate = readReceipt(receiptFile(endpoint, owner: owner, base: base, id: id)),
      separate.name == parent.lastPathComponent, let shas = separate.shas
    {
      return (id, shas)
    }
    if let combined = readReceipt(receiptFile(endpoint, owner: owner, base: base, id: id, kind: "combined")),
      let shas = combined.shas
    {
      return (id, shas)
    }
    return nil
  }
  func receiptFile(_ endpoint: CloudEndpoint, owner: UUID, base: URL, id: UUID, kind: String = "") -> URL {
    file.deletingLastPathComponent().appendingPathComponent("Cloud Downloads").appendingPathComponent(
      sessionFingerprint(Data((endpoint.url.absoluteString + owner.uuidString + base.path + id.uuidString + kind).utf8))
    )
  }
  func readReceipt(_ url: URL) -> DownloadReceipt? {
    guard let data = try? boundedData(url, max: markdownReadLimit) else { return nil }
    if let receipt = try? JSONDecoder().decode(DownloadReceipt.self, from: data) { return receipt }
    guard let text = String(data: data, encoding: .utf8), let split = text.firstIndex(of: "\n") else { return nil }
    return DownloadReceipt(fingerprint: String(text[..<split]), name: String(text[text.index(after: split)...]))
  }
  /// Folder of a session from the server detail; only folders of the active account that the app knows.
  @MainActor func linkedFolder(of id: UUID) async throws -> LinkedFolder {
    guard let c = currentConnection(), let endpoint = CloudEndpoint(c.endpoint), let account, account.0 == c.ownerID
    else { throw CloudFailure.invalid }
    let data = try await request(
      endpoint, "/api/v1/sessions/" + id.uuidString.lowercased(), c.token, CloudTransport.jsonLimit)
    let note = try APIEnvelope<LinkedNote>.decode(data)
    guard note.id == id, note.deleting != true, note.trashed_at == nil, let folder = note.folder_id,
      let record = records.first(where: {
        mine($0) && $0.id == folder && $0.remoteDeleted != true && $0.unavailable != true
      })
    else { return .unknown }
    // The API returns raw text, the server escapes nothing (CLOUD-REST.md).
    let title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
    if record.stopped == true {
      guard
        let local = Topics.local.first(where: {
          $0.formerCloudFolderID == folder && $0.formerCloudOwnerID == record.owner
            && $0.formerCloudOrigin == record.origin
        })
      else { return .unknown }
      return .stopped(record.topic, local: local, title: title)
    }
    return record.folder.isEmpty ? .unmapped(record.topic, title: title) : .synced(record.topic)
  }
  /// Only this session into the temporary folder root: screenshots byte-identical to the server (fingerprints for additions), texts and revision.
  /// Nothing is written to the index or the folder directory; saving goes through the queue to the cloud.
  @MainActor func temporaryCopy(
    _ id: UUID, topic: Topic, root: URL,
    queuedEdit: (UUID) -> CloudLibrary.CloudEdit.Fields? = { CloudLibrary.shared.queuedEdit($0) }
  ) async throws -> Draft {
    guard let c = currentConnection(), let endpoint = CloudEndpoint(c.endpoint), let account, account.0 == c.ownerID,
      isCurrent(topic, token: c.token)
    else { throw CloudFailure.invalid }
    let (note, stamp, _) = try await fetchNote(id, endpoint: endpoint, token: c.token)
    let data = try await images(note, topic: topic, endpoint: endpoint, token: c.token)
    var names: [String] = []
    var notes: [String: String] = [:]
    do {
      for (index, bytes) in data.enumerated() {
        let name = UUID().uuidString + ".png"
        try bytes.write(to: root.appendingPathComponent(name), options: .atomic)
        names.append(name)
        let caption = note.captions[index]
        if !caption.isEmpty { notes[name] = caption }
      }
    } catch {
      for name in names { try? fm.removeItem(at: root.appendingPathComponent(name)) }
      throw error
    }
    // Team session: the author or an admin may add to it, as with a downloaded session.
    let mayChange = topic.canManageCloudFolder || note.author?.id == account.0
    let original = CloudLibrary.CloudEdit.Fields(title: note.title, comment: note.comment, captions: note.captions)
    let title = note.title
    // Target without a file: the window treats it as a saved session (only add screenshots and change text); saving uses remote.
    let target = PreviousSessionTarget(
      path: root.appendingPathComponent("cloud-session.md").path, start: 0, length: 0, original: "",
      fingerprint: "remote:" + id.uuidString.lowercased(), session: id.uuidString.lowercased())
    var draft = Draft(
      images: names, comment: note.comment, title: title, topic: topic, previous: target, imageNotes: notes)
    draft.remote = RemoteBase(
      title: title.isEmpty ? DefaultTitle.resolve(topic) : title, shas: data.map(sessionFingerprint),
      original: original, revision: stamp?.revision?.value, mayChange: mayChange)
    // A waiting text edit from the queue is shown instead of the server version so a second edit does not lose it.
    if let queued = queuedEdit(id), queued.captions.count == names.count {
      draft.title = queued.title
      draft.comment = queued.comment
      draft.cloudBase = queued
      for (name, caption) in zip(names, queued.captions) { draft.imageNotes?[name] = caption.isEmpty ? nil : caption }
    }
    return draft
  }
}
