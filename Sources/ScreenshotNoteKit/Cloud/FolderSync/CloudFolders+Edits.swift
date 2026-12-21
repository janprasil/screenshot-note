import Foundation

extension CloudFolders {
  /// A confirmed uploaded local session is recorded as the materialized cloud session in place.
  /// `subfolder`: where it was uploaded. `ownDirectory`: the directory belongs to this session only (older sync);
  /// otherwise a directory below the root is a subfolder and stays unmarked.
  func adoptUpload(
    _ session: PreviousSession, id: UUID, source: Topic, target: Topic, changed: Bool, subfolder: UUID? = nil,
    ownDirectory: Bool = false
  ) {
    guard let base = try? Topics.checkedDestination(source.folder) else { return }
    let file = URL(fileURLWithPath: session.target.path)
    let directory = file.deletingLastPathComponent()
    let lower = id.uuidString.lowercased()
    let index = SessionIndex.shared
    let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
    let heading = title.isEmpty ? DefaultTitle.resolve(source) : title
    let template = compatibleSessionTemplate(source.markdownTemplate ?? defaultMarkdownTemplate)
    let path = "/api/v1/sessions/" + lower
    let assets = directory.appendingPathComponent("assets")
    var note = RemoteNote(
      id: id, title: heading, comment: session.comment, template: template,
      captions: session.images.map { session.imageNotes[$0] ?? "" },
      images: session.images.indices.map { .init(index: $0 + 1, path: path + "/images/\($0+1)") })
    // The fingerprint matches the file rendered with the source folder's templates.
    note.comment_template = source.commentTemplate
    note.image_template = source.imageTemplate
    let local = index.records(file: file).first { $0.id == session.target.session && !$0.isCloud }
    var record = SessionRecord(
      id: lower, file: SessionIndex.key(file), start: session.target.start, length: session.target.length,
      hash: sessionFingerprint(Data(session.target.original.utf8)), heading: firstLine(session.target.original),
      title: heading, comment: session.comment, template: template, images: session.images, notes: session.imageNotes,
      combined: source.combined, footer: local?.footer ?? "", files: [:], seen: 0, base: SessionIndex.key(base),
      folder: target.cloudFolderID?.uuidString.lowercased(), owner: target.cloudOwnerID?.uuidString.lowercased(),
      origin: target.cloudOrigin)
    // Changed during the move: without the server fingerprint the cloud version is written next to it as _cloud.
    record.digest = changed ? nil : sessionFingerprint((try? JSONEncoder.sorted.encode(note)) ?? Data())
    record.shas = session.images.map {
      (try? cloudImage(assets.appendingPathComponent($0))).map(sessionFingerprint) ?? ""
    }
    record.render = cloudRenderVersion
    record.imageTemplate = source.imageTemplate
    record.subfolder = subfolder?.uuidString.lowercased()
    // A session with its own directory is a separate file also in a combined folder; sync adds it to the combined one.
    let combined = source.combined && !ownDirectory
    record.combined = combined
    if !source.combined && !ownDirectory { record.flat = true }
    var hashes: [String: String] = [:]
    for image in session.images { hashes["assets/" + image] = fileHash(assets.appendingPathComponent(image)) }
    if combined {
      record.note = note
      record.stem = uniqueStem(
        readableSessionName(heading, created: Date(), fallback: DefaultTitle.resolve(source)), base: base,
        home: directory)
      record.files = hashes
    } else {
      // Changed during the move: with its current fingerprint sync would take the file for untouched and overwrite the edit.
      hashes[file.lastPathComponent] = changed ? "" : fileHash(file)
      record.files = hashes
    }
    index.batch {
      if let local { index.remove(local) }
      index.put(record)
    }
    if combined {
      tagCombinedFile(file)
    } else {
      if ownDirectory { writeSessionTag(directory, lower) }
      writeSessionTag(file, lower)
    }
  }
  /// The author or the owner/admin may edit or add to a team folder session; an unknown author = someone else.
  /// A session kept on disk after a retention deletion is local: anyone with the files may change it.
  func mayChange(_ id: UUID, topic: Topic) -> Bool {
    guard !topic.canManageCloudFolder, !SessionIndex.shared.isRetained(id.uuidString) else { return true }
    guard let account, !topic.folder.isEmpty, let base = try? Topics.checkedDestination(topic.folder),
      let record = SessionIndex.shared.cloud(id, base: base)
    else { return false }
    return record.authorID == account.0.uuidString.lowercased()
  }
  /// Hand-edited tags in .md go to the queue as a diff; the file then counts as untouched.
  func captureTagEdits(_ topic: Topic, base: URL, library: CloudLibrary = .shared) {
    guard let folder = topic.cloudFolderID else { return }
    let index = SessionIndex.shared
    let records = index.cloudRecords(base: base, folder: folder).filter {
      $0.trashed != true && $0.missingSince == nil && $0.held != true && $0.askDelete != true && !$0.file.isEmpty
    }
    for (path, group) in Dictionary(grouping: records, by: \.file) {
      let file = URL(fileURLWithPath: path)
      let combined = group.contains { $0.stem != nil }
      guard let baseline = combined ? index.generated(file) : group.first?.files[file.lastPathComponent],
        group.count == 1 || combined,
        let data = try? boundedData(file, max: markdownReadLimit), sessionFingerprint(data) != baseline,
        let text = String(data: data, encoding: .utf8)
      else { continue }
      let ordered = group.sorted { $0.start < $1.start }
      guard
        let result = revertTagLines(
          text,
          blocks: ordered.map {
            TagBlock(
              start: combined ? $0.start : 0, length: $0.length, template: $0.template, tags: $0.tags ?? [],
              hash: $0.hash)
          }),
        sessionFingerprint(Data(result.restored.utf8)) == baseline
      else { continue }
      let changed = ordered.indices.filter { Set(result.tags[$0]) != Set(ordered[$0].tags ?? []) }
      guard !changed.isEmpty else { continue }
      // Permission per session: someone else's team session stays only in the file, as with text.
      let foreign = Set(
        changed.filter { UUID(uuidString: ordered[$0].id).map { !mayChange($0, topic: topic) } ?? true })
      if !foreign.isEmpty, foreignTagNotices.insert(path).inserted {
        notify(L("common.editAnotherMembersTeam"))
      }
      if !combined && !foreign.isEmpty { continue }
      var queued = Set<Int>()
      for i in changed where !foreign.contains(i) {
        let old = Set(ordered[i].tags ?? [])
        let new = Set(result.tags[i])
        guard let id = UUID(uuidString: ordered[i].id), let (fields, _) = editBase(id, topic: topic),
          bestEffort(
            "tag edit enqueue",
            {
              try library.enqueueTags(
                .init(add: new.subtracting(old).sorted(), remove: old.subtracting(new).sorted()), sessionID: id,
                folder: folder, base: fields)
            })
        else { continue }
        queued.insert(i)
      }
      guard !queued.isEmpty else { continue }
      // The tag line of queued sessions is normalized to the written form so the next edit can be detected again.
      let output = NSMutableString(string: text)
      var ranges = combined ? result.ranges : [NSRange(location: 0, length: (text as NSString).length)]
      for i in queued.sorted().reversed() {
        let piece = output.substring(with: ranges[i])
        guard
          let normal = revertTagLines(
            piece,
            blocks: [
              TagBlock(
                start: 0, length: (piece as NSString).length, template: ordered[i].template, tags: result.tags[i],
                hash: nil)
            ])?.restored
        else { continue }
        output.replaceCharacters(in: ranges[i], with: normal)
        let delta = (normal as NSString).length - ranges[i].length
        ranges[i].length += delta
        for j in ranges.indices where j > i { ranges[j].location += delta }
      }
      let normalized = output as String
      let hash = sessionFingerprint(Data(normalized.utf8))
      if normalized != text,
        !bestEffort("tag line write", { try Data(normalized.utf8).write(to: file, options: .atomic) })
      {
        continue
      }
      // An unqueued change (someone else's session, queue error) keeps the file marked as hand-edited.
      let local = queued.count < changed.count
      index.batch {
        for (i, record) in ordered.enumerated() {
          var next = record
          if queued.contains(i) { next.tags = result.tags[i].isEmpty ? nil : result.tags[i] }
          if combined {
            next.start = ranges[i].location
            next.length = ranges[i].length
            next.hash = sessionFingerprint(Data((normalized as NSString).substring(with: ranges[i]).utf8))
          } else {
            next.files[file.lastPathComponent] = hash
            next.start = 0
            next.length = (normalized as NSString).length
            next.hash = hash
          }
          index.put(next)
        }
        // An unqueued change keeps the file marked as hand-edited (the fingerprint does not move).
        if combined && !local { index.setGenerated(file, hash) }
      }
    }
  }
  /// The server rejected the tags (the change is in Parked): the line in the file goes back to the state without it, so capturing keeps working.
  func tagsRejected(_ id: UUID, _ change: CloudLibrary.TagChange) {
    let index = SessionIndex.shared
    let inverse = CloudLibrary.TagChange(add: change.remove, remove: change.add)
    for target in index.all where target.isCloud && target.id == id.uuidString.lowercased() && !target.file.isEmpty {
      let file = URL(fileURLWithPath: target.file)
      let combined = target.stem != nil
      let group = index.all.filter { $0.isCloud && $0.file == target.file }.sorted { $0.start < $1.start }
      // A file edited after that stays as is; the next capture would not verify it anyway.
      guard let baseline = combined ? index.generated(file) : target.files[file.lastPathComponent],
        let data = try? boundedData(file, max: markdownReadLimit),
        sessionFingerprint(data) == baseline, let text = String(data: data, encoding: .utf8),
        let i = group.firstIndex(where: { $0.id == target.id })
      else { continue }
      let tags = inverse.applied(to: target.tags ?? [])
      let range =
        combined
        ? NSRange(location: target.start, length: target.length)
        : NSRange(location: 0, length: (text as NSString).length)
      guard NSMaxRange(range) <= (text as NSString).length else { continue }
      let piece = (text as NSString).substring(with: range)
      guard
        let normal = revertTagLines(
          piece,
          blocks: [
            TagBlock(start: 0, length: (piece as NSString).length, template: target.template, tags: tags, hash: nil)
          ])?.restored
      else { continue }
      let output = (text as NSString).replacingCharacters(in: range, with: normal)
      let delta = (normal as NSString).length - range.length
      let hash = sessionFingerprint(Data(output.utf8))
      if output != text,
        !bestEffort("rejected tag line write", { try Data(output.utf8).write(to: file, options: .atomic) })
      {
        continue
      }
      index.batch {
        for (j, record) in group.enumerated() {
          var next = record
          if j == i {
            next.tags = tags.isEmpty ? nil : tags
            next.length += delta
            next.hash = sessionFingerprint(Data(normal.utf8))
          } else if j > i {
            next.start += delta
          }
          if !combined {
            next.files[file.lastPathComponent] = hash
            next.start = 0
            next.length = (output as NSString).length
            next.hash = hash
          }
          index.put(next)
        }
        if combined { index.setGenerated(file, hash) }
      }
    }
  }
  /// Original texts and revision of a downloaded cloud session for a PATCH edit.
  func editBase(_ id: UUID, topic: Topic) -> (CloudLibrary.CloudEdit.Fields, String?)? {
    guard !topic.folder.isEmpty, let base = try? Topics.checkedDestination(topic.folder),
      let r = SessionIndex.shared.cloud(id, base: base), r.trashed != true, r.askDelete != true
    else { return nil }
    return (.init(title: r.title, comment: r.comment, captions: r.images.map { r.notes[$0] ?? "" }), r.revision)
  }
  /// On an edit conflict the local text stays in the session file; downloading then writes the cloud version as _cloud.md.
  @discardableResult func keepLocalEdit(_ id: UUID, _ fields: CloudLibrary.CloudEdit.Fields, base: URL? = nil) -> Bool {
    var written = false
    for r in SessionIndex.shared.all
    where r.isCloud && r.id == id.uuidString.lowercased() && r.stem == nil && r.trashed != true
      && (base.map { r.base == SessionIndex.key($0) } ?? true)
    {
      let file = URL(fileURLWithPath: r.file)
      guard fileHash(file) == r.files[file.lastPathComponent], r.images.count == fields.captions.count else { continue }
      // Without a text change the file stays as is (even in the older form), so the rewrite does not look like a local edit.
      if fields.title == r.title && fields.comment == r.comment
        && fields.captions == r.images.map({ r.notes[$0] ?? "" })
      {
        written = true
        continue
      }
      let screenshots = renderImageBlocks(
        zip(r.images, fields.captions.map(escapeServerMarkdown)).map { ImageBlock(name: $0.0, caption: $0.1) },
        template: r.imageTemplate)
      let text = renderSessionTemplate(
        r.template,
        title: titleWithoutLinks(
          fields.title.isEmpty
            ? (r.fallback.flatMap { $0.isEmpty ? nil : $0 } ?? DefaultTitle.global ?? builtInSessionTitle)
            : fields.title), screenshots: screenshots, text: escapeServerMarkdown(fields.comment),
        author: titleWithoutLinks(r.author ?? ""), tags: r.tags ?? [])
      guard bestEffort("kept local edit write", { try Data(text.utf8).write(to: file, options: .atomic) }) else {
        continue
      }
      writeSessionTag(file, r.id)
      written = true
    }
    return written
  }
  func finishTransfer(_ source: Topic, to target: Topic) throws {
    // The target is a personal or available team folder of the active account.
    guard let account, source.cloudFolderID == nil, target.cloudOrigin == account.1,
      let index = records.firstIndex(where: { matches($0, target) && $0.unavailable != true })
    else { throw CloudFailure.invalid }
    var updated = records
    if updated[index].folder.isEmpty {
      // The folder keeps the directory it already had; older nesting (nested: true) must not block the move once the upload is done.
      try Topics.validateDestination(
        updated[index].topic, folder: source.destination, among: otherTopics.filter { $0.id != source.id }, nested: true
      )
      updated[index].folder = source.folder
      updated[index].detached = nil
    }
    updated[index].migratedLocalIDs = Array(Set((updated[index].migratedLocalIDs ?? []) + [source.id])).sorted()
    try persist(updated)
    if UserDefaults.standard.string(forKey: "defaultTopic") == source.id {
      UserDefaults.standard.set(updated[index].topic.id, forKey: "defaultTopic")
    }
  }
}
