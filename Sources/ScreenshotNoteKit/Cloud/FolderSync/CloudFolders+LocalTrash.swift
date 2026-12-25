import Foundation

extension CloudFolders {
  func notice(_ record: SessionRecord) {
    guard record.noticed != true else { return }
    var next = record
    next.noticed = true
    SessionIndex.shared.put(next)
    notify(LF("cloud.folders.trashedSessionEditedLocally", record.title))
  }
  func trashURL(_ base: URL) -> URL { base.appendingPathComponent(".trash", isDirectory: true) }
  /// Root (flat) session: not combined, its Markdown is in the root or marked flat.
  func isRoot(_ record: SessionRecord, _ base: URL) -> Bool {
    record.stem == nil && (record.flat == true || SessionIndex.key(record.directory) == SessionIndex.key(base))
  }
  /// Record file: for a flat session the Markdown by path, images from the shared assets/.
  func fileURL(_ record: SessionRecord, _ key: String, base: URL) -> URL {
    isRoot(record, base)
      ? (key == URL(fileURLWithPath: record.file).lastPathComponent
        ? URL(fileURLWithPath: record.file) : imageHome(record, base: base).appendingPathComponent(key))
      : record.directory.appendingPathComponent(key)
  }
  func flatStem(_ name: String, in home: URL? = nil, base: URL) -> String {
    let home = home ?? base
    return uniqueName(name) {
      fm.fileExists(atPath: home.appendingPathComponent($0 + ".md").path)
        || fm.fileExists(atPath: home.appendingPathComponent("assets/" + $0 + "-1.png").path)
        || fm.fileExists(atPath: self.trashURL(base).appendingPathComponent($0 + ".md").path)
    }
  }
  /// Older session subfolders are flattened into the root if nobody edited them; edited ones stay.
  func flatten(_ topic: Topic, base: URL) {
    guard !topic.combined, let folder = topic.cloudFolderID else { return }
    let index = SessionIndex.shared
    let assets = base.appendingPathComponent("assets")
    for var record in index.cloudRecords(base: base, folder: folder)
    where record.trashed != true && !isRoot(record, base)
      && SessionIndex.key(record.directory.deletingLastPathComponent()) == SessionIndex.key(base)
    {
      let directory = record.directory
      let source = URL(fileURLWithPath: record.file)
      guard fm.fileExists(atPath: directory.path), directoryUnmodified(directory, record.files),
        let text = (try? boundedData(source, max: markdownReadLimit)).flatMap({ String(data: $0, encoding: .utf8) })
      else { continue }
      let guid = directory.lastPathComponent.range(of: "^[0-9a-f]{8}-[0-9a-f]{4}-", options: .regularExpression) != nil
      let stem = flatStem(
        guid
          ? readableSessionName(record.title, created: parseServerDate(record.created) ?? Date())
          : directory.lastPathComponent, base: base)
      var output = text
      var names: [String: String] = [:]
      for (i, image) in record.images.enumerated() {
        // A free name also for the image's context and video, which go with it.
        let name =
          uniqueName(stem + "-\(i+1)") { candidate in
            assetStemTaken(assets, candidate)
              || ["context.json", "har"].contains {
                fm.fileExists(atPath: assets.appendingPathComponent(candidate + "." + $0).path)
              } || names.values.contains(candidate + ".png")
          } + ".png"
        names[image] = name
      }
      output = rewriteImageLinks(output, order: record.images, rename: names)
      let target = base.appendingPathComponent(stem + ".md")
      try? fm.createDirectory(at: assets, withIntermediateDirectories: true)
      // Images with context and video first (all or nothing), Markdown last: on error only the moves are undone and no file without a tag stays in the root (M11).
      let local = directory.appendingPathComponent("assets")
      let pairs = names.flatMap { old, new in
        zip(
          [local.appendingPathComponent(old)] + assetContextFiles(local, old) + assetVideoFiles(local, old),
          [assets.appendingPathComponent(new)] + assetContextFiles(assets, new) + assetVideoFiles(assets, new))
      }
      guard !fm.fileExists(atPath: target.path), moveAll(pairs, "flatten image move") else { continue }
      guard
        bestEffort("flatten markdown write", { try Data(output.utf8).write(to: target, options: .withoutOverwriting) })
      else {
        moveBack(pairs.filter { fm.fileExists(atPath: $0.1.path) })
        continue
      }
      bestEffort("flatten source removal") { try fm.removeItem(at: source) }
      // An empty subfolder (.DS_Store at most) is removed; other hidden items (.git) keep it.
      if !hasForeignHiddenItems(directory),
        ((fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])?
          .allObjects as? [URL]) ?? []).allSatisfy({
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile != true
          })
      {
        try? fm.removeItem(at: directory)
      }
      var files = [target.lastPathComponent: sessionFingerprint(Data(output.utf8))]
      for name in names.values { files["assets/" + name] = fileHash(assets.appendingPathComponent(name)) }
      // Context and video fingerprints move to the new name (the files moved unchanged).
      for (old, new) in names {
        let o = (old as NSString).deletingPathExtension
        let n = (new as NSString).deletingPathExtension
        for ext in assetSidecarExtensions {
          if let hash = record.files["assets/" + o + "." + ext] { files["assets/" + n + "." + ext] = hash }
        }
      }
      var notes: [String: String] = [:]
      for (old, name) in names { notes[name] = record.notes[old] }
      record.file = SessionIndex.key(target)
      record.images = record.images.map { names[$0] ?? $0 }
      record.notes = notes
      record.imageComments = record.imageComments.map {
        Dictionary($0.map { (names[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
      }
      record.files = files
      record.flat = true
      record.inode = nil
      record.length = (output as NSString).length
      record.hash = sessionFingerprint(Data(output.utf8))
      record.heading = firstLine(output)
      index.put(record)
      writeSessionTag(target, record.id)
    }
  }
  /// Images of a flat session that no other note in its directory (root or subfolder) uses.
  func ownImages(_ record: SessionRecord, container: URL) -> [String] {
    let key = SessionIndex.key(container)
    let others = SessionIndex.shared.all.filter {
      $0.id != record.id && $0.trashed != true && SessionIndex.key($0.directory) == key
    }.flatMap(\.images)
    let texts =
      ((try? fm.contentsOfDirectory(at: container, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
      .filter { $0.pathExtension.lowercased() == "md" && SessionIndex.key($0) != record.file }.compactMap {
        (try? boundedData($0, max: markdownReadLimit)).flatMap { String(data: $0, encoding: .utf8) }
      }
    return record.images.filter { name in !others.contains(name) && !texts.contains { containsImageLink($0, name) } }
  }
  /// Context and video of an image follow it to another assets/; a file already lying there is not overwritten.
  private func moveSidecars(_ image: String, from source: URL, to target: URL, as name: String) {
    for (from, to) in zip(
      assetContextFiles(source, image) + assetVideoFiles(source, image),
      assetContextFiles(target, name) + assetVideoFiles(target, name))
    where fm.fileExists(atPath: from.path) && !fm.fileExists(atPath: to.path) {
      bestEffort("image sidecar move") { try fm.moveItem(at: from, to: to) }
    }
  }
  /// Context that lies in assets/ without its image joins the image `name` of the record; only an untouched one is known
  /// to be ours.
  func moveLeftContext(_ record: SessionRecord, _ left: String, in assets: URL, to target: URL, as name: String) {
    guard !fm.fileExists(atPath: assets.appendingPathComponent(left).path) else { return }
    for (from, to) in zip(assetContextFiles(assets, left), assetContextFiles(target, name)) {
      guard let hash = record.files["assets/" + to.lastPathComponent], fileHash(from) == hash,
        !fm.fileExists(atPath: to.path)
      else { continue }
      bestEffort("left context move") { try fm.moveItem(at: from, to: to) }
    }
  }
  /// Session images go to .trash/assets: own ones are moved, ones shared with a live session are copied.
  func trashImages(_ record: SessionRecord, base: URL) -> (moved: [String], copied: [String]) {
    let home = imageHome(record, base: base)
    let assets = home.appendingPathComponent("assets")
    let trash = trashURL(base).appendingPathComponent("assets")
    let own = Set(ownImages(record, container: home))
    var moved: [String] = []
    var copied: [String] = []
    for image in record.images
    where fm.fileExists(atPath: assets.appendingPathComponent(image).path)
      && !fm.fileExists(atPath: trash.appendingPathComponent(image).path)
    {
      let target = trash.appendingPathComponent(image)
      try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      if own.contains(image) {
        if (try? fm.moveItem(at: assets.appendingPathComponent(image), to: target)) != nil {
          moved.append(image)
          // Context and video go with the image so they can be renamed along with it after a restore.
          moveSidecars(image, from: assets, to: trash, as: image)
        }
      } else if (try? fm.copyItem(at: assets.appendingPathComponent(image), to: target)) != nil {
        copied.append(image)
      }
    }
    return (moved, copied)
  }
  /// Copies of shared images disappear from .trash only if untouched.
  private func removeTrashCopies(_ record: SessionRecord, base: URL) {
    for image in record.trashCopies ?? [] {
      let url = trashURL(base).appendingPathComponent("assets/" + image)
      if fileHash(url) == record.files["assets/" + image] {
        bestEffort("trash copy removal") { try recycle(url) }
      }
    }
  }
  /// The web trashed a session from the root: only its Markdown and own images go to .trash.
  private func trashRoot(_ record: SessionRecord, base: URL) {
    var next = record
    let markdown = URL(fileURLWithPath: record.file)
    let name = markdown.lastPathComponent
    let assets = imageHome(record, base: base).appendingPathComponent("assets")
    guard fm.fileExists(atPath: markdown.path) else {
      next.trashed = true
      next.away = record.file
      next.rootMoved = []
      SessionIndex.shared.put(next)
      return
    }
    guard fileHash(markdown) == record.files[name],
      record.images.allSatisfy({ fileHash(assets.appendingPathComponent($0)) == record.files["assets/" + $0] })
    else {
      notice(record)
      return
    }
    let trash = trashURL(base)
    let target = trash.appendingPathComponent(
      uniqueName((name as NSString).deletingPathExtension) {
        fm.fileExists(atPath: trash.appendingPathComponent($0 + ".md").path)
      } + ".md")
    try? fm.createDirectory(at: trash.appendingPathComponent("assets"), withIntermediateDirectories: true)
    guard (try? fm.moveItem(at: markdown, to: target)) != nil else { return }
    let images = trashImages(record, base: base)
    if let hash = next.files.removeValue(forKey: name) { next.files[target.lastPathComponent] = hash }
    next.trashed = true
    next.away = record.file
    next.file = SessionIndex.key(target)
    next.rootMoved = images.moved
    next.trashCopies = images.copied
    SessionIndex.shared.put(next)
  }
  /// Returns the Markdown and moved images to their original places; taken names get a suffix.
  private func restoreRoot(_ record: SessionRecord, base: URL, markdown found: URL? = nil) -> SessionRecord {
    var next = record
    let trash = trashURL(base)
    next.trashed = false
    next.noticed = nil
    let original = URL(fileURLWithPath: record.away ?? record.file)
    let current = found ?? URL(fileURLWithPath: record.file)
    // Images return next to the Markdown: to the original directory (subfolder), otherwise to the root.
    let restoredHome =
      found?.deletingLastPathComponent()
      ?? (fm.fileExists(atPath: original.deletingLastPathComponent().path)
        ? original.deletingLastPathComponent() : base)
    let assets = restoredHome.appendingPathComponent("assets")
    if found != nil {
      next.file = SessionIndex.key(current)
    } else if fm.fileExists(atPath: current.path) {
      let stem = (original.lastPathComponent as NSString).deletingPathExtension
      let parent =
        fm.fileExists(atPath: original.deletingLastPathComponent().path) ? original.deletingLastPathComponent() : base
      let target = parent.appendingPathComponent(
        uniqueName(stem) { fm.fileExists(atPath: parent.appendingPathComponent($0 + ".md").path) } + ".md")
      if bestEffort("restored session move", { try fm.moveItem(at: current, to: target) }) {
        next.file = SessionIndex.key(target)
      }
    }
    if let hash = next.files.removeValue(forKey: current.lastPathComponent) {
      next.files[URL(fileURLWithPath: next.file).lastPathComponent] = hash
    }
    var renamed: [String: String] = [:]
    for image in record.rootMoved ?? []
    where fm.fileExists(atPath: trash.appendingPathComponent("assets/" + image).path) {
      let stem = (image as NSString).deletingPathExtension
      let ext = (image as NSString).pathExtension
      // Otherwise the context a version before #262 left in assets/ would take the image's name.
      moveLeftContext(record, image, in: assets, to: trash.appendingPathComponent("assets"), as: image)
      let name = uniqueName(stem) { assetStemTaken(assets, $0, ext: ext) } + "." + ext
      if bestEffort(
        "restored image move",
        {
          try fm.createDirectory(at: assets, withIntermediateDirectories: true)
          try fm.moveItem(at: trash.appendingPathComponent("assets/" + image), to: assets.appendingPathComponent(name))
        })
      {
        moveSidecars(image, from: trash.appendingPathComponent("assets"), to: assets, as: name)
        if name != image { renamed[image] = name }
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
        if let hash = next.files.removeValue(forKey: "assets/" + old) { next.files["assets/" + new] = hash }
        for suffix in assetSidecarExtensions {
          let video = { (name: String) -> String in "assets/" + (name as NSString).deletingPathExtension + "." + suffix
          }
          if let hash = next.files.removeValue(forKey: video(old)) { next.files[video(new)] = hash }
        }
      }
      let markdown = URL(fileURLWithPath: next.file)
      let key = markdown.lastPathComponent
      if let text = (try? boundedData(markdown, max: markdownReadLimit)).flatMap({ String(data: $0, encoding: .utf8) })
      {
        let pristine = fileHash(markdown) == next.files[key]
        let output = rewriteImageLinks(text, order: record.images, rename: renamed)
        if output != text,
          bestEffort("restored image links write", { try Data(output.utf8).write(to: markdown, options: .atomic) })
        {
          writeSessionTag(markdown, record.id)
          if pristine {
            next.files[key] = sessionFingerprint(Data(output.utf8))
            next.length = (output as NSString).length
            next.hash = sessionFingerprint(Data(output.utf8))
            next.heading = firstLine(output)
          }
        }
      }
    }
    removeTrashCopies(record, base: base)
    next.away = nil
    next.rootMoved = nil
    next.trashCopies = nil
    SessionIndex.shared.put(next)
    return next
  }
  /// Finds a session the user moved back from .trash into the folder.
  func userRestored(_ record: SessionRecord, base: URL) -> URL? {
    if record.rootMoved != nil {
      // Markdown the user moved back from .trash to the root.
      guard !fm.fileExists(atPath: record.file) else { return nil }
      let name = URL(fileURLWithPath: record.file).lastPathComponent
      let hash = record.files[name]
      // The root and the original subfolder.
      let places =
        [base]
        + [record.away.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }].compactMap { $0 }.filter {
          SessionIndex.key($0) != SessionIndex.key(base)
        }
      let files = places.flatMap {
        ((try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
          .filter { $0.pathExtension.lowercased() == "md" }
      }
      return files.first { readSessionTag($0) == record.id } ?? files.first { hash != nil && fileHash($0) == hash }
    }
    if record.stem != nil {
      guard let note = record.trashNote, !fm.fileExists(atPath: note) else { return nil }
      let direct = base.appendingPathComponent(URL(fileURLWithPath: note).lastPathComponent)
      if fm.fileExists(atPath: direct.path),
        sessionTagIDs(direct) == [record.id] || fileHash(direct) == record.trashHash
      {
        return direct
      }
      let files =
        (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
      return files.first { $0.pathExtension.lowercased() == "md" && sessionTagIDs($0) == [record.id] }
    }
    let directory = record.directory
    let markdown = URL(fileURLWithPath: record.file).lastPathComponent
    guard !fm.fileExists(atPath: directory.path) else { return nil }
    let children =
      (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
    let candidates =
      [base.appendingPathComponent(directory.lastPathComponent, isDirectory: true)]
      + children.filter { readSessionTag($0) == record.id }
    return candidates.first {
      fm.fileExists(atPath: $0.appendingPathComponent(markdown).path)
        && (readSessionTag($0) == record.id || fileHash($0.appendingPathComponent(markdown)) == record.files[markdown])
    }
  }
  func adoptUserRestore(_ record: SessionRecord, found: URL, base: URL) {
    if record.rootMoved != nil {
      _ = restoreRoot(record, base: base, markdown: found)
      return
    }
    var next = record
    next.trashed = false
    next.noticed = nil
    next.away = nil
    if record.stem != nil {
      removeTrashCopies(record, base: base)
      moveImagesBack(record, base: base)
      if fileHash(found) == record.trashHash { try? fm.removeItem(at: found) }
      next.trashNote = nil
      next.trashHash = nil
      next.trashCopies = nil
    } else {
      next.file = SessionIndex.key(found.appendingPathComponent(URL(fileURLWithPath: record.file).lastPathComponent))
    }
    SessionIndex.shared.put(next)
  }
  private func moveImagesBack(_ record: SessionRecord, base: URL) {
    let home = home(record, base: base)
    for name in record.images {
      let from = trashURL(base).appendingPathComponent("assets/" + name)
      let to = home.appendingPathComponent("assets/" + name)
      guard fm.fileExists(atPath: from.path), !fm.fileExists(atPath: to.path) else { continue }
      guard
        bestEffort(
          "restored image move",
          {
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: from, to: to)
          })
      else { continue }
      moveSidecars(name, from: from.deletingLastPathComponent(), to: to.deletingLastPathComponent(), as: name)
    }
  }
  /// Context and poster video in .trash. Context and a downloaded MP4 only if untouched (hash from the index), the frames
  /// folder with the MP4. An original recorded on this Mac has no hash and goes with its poster.
  private func removeTrashedSidecars(_ record: SessionRecord, image: String, base: URL) {
    let trash = trashURL(base).appendingPathComponent("assets")
    for url in assetContextFiles(trash, image) {
      guard let hash = record.files["assets/" + url.lastPathComponent], fileHash(url) == hash else { continue }
      bestEffort("trashed context removal") { try recycle(url) }
    }
    let files = assetVideoFiles(trash, image)
    if let hash = record.files["assets/" + files[0].lastPathComponent], fileHash(files[0]) != hash { return }
    for url in files where fm.fileExists(atPath: url.path) {
      bestEffort("trashed video removal") { try recycle(url) }
    }
  }
  /// A permanently deleted session leaves .trash only if nobody edited it, and goes to the system Trash, never straight off the disk.
  func purge(_ record: SessionRecord, base: URL) {
    let index = SessionIndex.shared
    if let moved = record.rootMoved {
      // Only what moved to .trash with the session is deleted, and only if untouched.
      let markdown = URL(fileURLWithPath: record.file)
      if SessionIndex.key(markdown).hasPrefix(SessionIndex.key(trashURL(base)) + "/"),
        fileHash(markdown) == record.files[markdown.lastPathComponent]
      {
        try? recycle(markdown)
      }
      for image in moved {
        let url = trashURL(base).appendingPathComponent("assets/" + image)
        if fileHash(url) == record.files["assets/" + image] {
          try? recycle(url)
          removeTrashedSidecars(record, image: image, base: base)
        }
      }
      removeTrashCopies(record, base: base)
      index.remove(record)
      return
    }
    if record.stem != nil {
      if record.trashed == true {
        if let note = record.trashNote, fileHash(URL(fileURLWithPath: note)) == record.trashHash {
          try? recycle(URL(fileURLWithPath: note))
        }
        for name in record.images {
          let url = trashURL(base).appendingPathComponent("assets/" + name)
          if fileHash(url) == record.files["assets/" + name] {
            try? recycle(url)
            removeTrashedSidecars(record, image: name, base: base)
          }
        }
      } else {
        var copy = record
        _ = trashCombined(&copy, base: base)
      }
    } else {
      let directory = record.directory
      // Only a directory inside .trash may be deleted, never the folder root.
      if record.trashed == true {
        if SessionIndex.key(directory).hasPrefix(SessionIndex.key(trashURL(base)) + "/"),
          directoryUnmodified(directory, record.files)
        {
          try? recycle(directory)
        }
      } else if isRoot(record, base) {
        trashRoot(record, base: base)
      } else if SessionIndex.key(directory).hasPrefix(SessionIndex.key(base) + "/"),
        !SessionIndex.key(directory).hasPrefix(SessionIndex.key(trashURL(base)) + "/"),
        directoryUnmodified(directory, record.files)
      {
        let trash = trashURL(base)
        try? fm.createDirectory(at: trash, withIntermediateDirectories: true)
        try? fm.moveItem(
          at: directory,
          to: trash.appendingPathComponent(
            uniqueName(directory.lastPathComponent) { fm.fileExists(atPath: trash.appendingPathComponent($0).path) }))
      }
    }
    index.remove(record)
  }
  /// Blocked content: files go to .trash even when edited and the record leaves the index.
  /// Trash cleanup (purge) works only with index records, so it will never delete these files.
  /// On a move error the record stays and the next sync tries again.
  func retain(_ record: SessionRecord, base: URL) -> Bool {
    let index = SessionIndex.shared
    let trash = trashURL(base)
    if record.trashed != true {
      if record.stem != nil {
        guard let note = record.note, let stem = record.stem, let renamed = retainImages(record, base: base) else {
          return false
        }
        let body = cloudSessionBody(
          note, images: record.images.map { renamed[$0] ?? $0 },
          fallbackTitle: record.fallback.flatMap { $0.isEmpty ? nil : $0 })
        let file = trash.appendingPathComponent(
          uniqueName(stem) { fm.fileExists(atPath: trash.appendingPathComponent($0 + ".md").path) } + ".md")
        guard
          bestEffort(
            "retained combined session write", { try Data(body.utf8).write(to: file, options: .withoutOverwriting) })
        else { return false }
        writeSessionTag(file, record.id)
      } else if isRoot(record, base) {
        // Images before the Markdown so links to renamed ones can be rewritten.
        guard let renamed = retainImages(record, base: base) else { return false }
        let markdown = URL(fileURLWithPath: record.file)
        if fm.fileExists(atPath: markdown.path), !SessionIndex.key(markdown).hasPrefix(SessionIndex.key(trash) + "/") {
          let target = trash.appendingPathComponent(
            uniqueName(markdown.deletingPathExtension().lastPathComponent) {
              fm.fileExists(atPath: trash.appendingPathComponent($0 + ".md").path)
            } + ".md")
          guard bestEffort("retained session move", { try fm.moveItem(at: markdown, to: target) }) else { return false }
          if !renamed.isEmpty,
            let text = (try? boundedData(target, max: markdownReadLimit)).flatMap({ String(data: $0, encoding: .utf8) })
          {
            let output = rewriteImageLinks(text, order: record.images, rename: renamed)
            // The session tag is written even after a failed link rewrite (as before), so the file keeps its ID.
            if output != text {
              bestEffort("retained image links write") { try Data(output.utf8).write(to: target, options: .atomic) }
              writeSessionTag(target, record.id)
            }
          }
        }
      } else {
        let directory = record.directory
        if fm.fileExists(atPath: directory.path), SessionIndex.key(directory).hasPrefix(SessionIndex.key(base) + "/"),
          !SessionIndex.key(directory).hasPrefix(SessionIndex.key(trash) + "/")
        {
          guard
            bestEffort(
              "retained session directory move",
              {
                try fm.createDirectory(at: trash, withIntermediateDirectories: true)
                try fm.moveItem(
                  at: directory,
                  to: trash.appendingPathComponent(
                    uniqueName(directory.lastPathComponent) {
                      fm.fileExists(atPath: trash.appendingPathComponent($0).path)
                    }))
              })
          else { return false }
        }
      }
    }
    // The move may have changed the record path; delete by ID and root.
    index.remove(record)
    if let id = UUID(uuidString: record.id), let current = index.cloud(id, base: base) { index.remove(current) }
    return true
  }
  /// Retention deletion: the local copy stays where it is (local use without a plan keeps working) and the record leaves the index.
  /// A block of a combined file is saved next to it as its own note, because the next rewrite of the combined file drops it.
  /// On a write error the record stays and the next sync tries again.
  func keepAfterRetention(_ record: SessionRecord, base: URL) -> Bool {
    let index = SessionIndex.shared
    if record.trashed != true, record.stem != nil {
      guard let note = record.note, let stem = record.stem else { return false }
      let home = imageHome(record, base: base)
      let assets = home.appendingPathComponent("assets", isDirectory: true)
      // Same body as the block in the combined file, so video and context links survive.
      let body = cloudSessionBody(
        note, images: record.images, contexts: diskContexts(record.images, assets: assets), assets: assets,
        fallbackTitle: record.fallback.flatMap { $0.isEmpty ? nil : $0 })
      let file = home.appendingPathComponent(
        uniqueName(stem) { fm.fileExists(atPath: home.appendingPathComponent($0 + ".md").path) } + ".md")
      guard
        bestEffort(
          "retention combined session write", { try Data(body.utf8).write(to: file, options: .withoutOverwriting) })
      else { return false }
      writeSessionTag(file, record.id)
    }
    // One write: a record removed without the mark would stay a broken cloud session for good.
    index.batch {
      index.remove(record)
      if let id = UUID(uuidString: record.id), let current = index.cloud(id, base: base) { index.remove(current) }
      index.markRetained(record.id)
    }
    return true
  }
  /// Session images with video and context go to .trash/assets; a taken name gets a suffix.
  /// Own ones are moved, ones shared with another session copied; nil = the move failed.
  private func retainImages(_ record: SessionRecord, base: URL) -> [String: String]? {
    let home = imageHome(record, base: base)
    let assets = home.appendingPathComponent("assets")
    let trash = trashURL(base).appendingPathComponent("assets")
    let own = Set(ownImages(record, container: home))
    var renamed: [String: String] = [:]
    for image in record.images where fm.fileExists(atPath: assets.appendingPathComponent(image).path) {
      let stem = (image as NSString).deletingPathExtension
      let ext = (image as NSString).pathExtension
      let name = uniqueName(stem) { assetStemTaken(trash, $0, ext: ext) } + "." + ext
      let sources =
        [assets.appendingPathComponent(image)] + assetContextFiles(assets, image) + assetVideoFiles(assets, image)
      let targets =
        [trash.appendingPathComponent(name)] + assetContextFiles(trash, name) + assetVideoFiles(trash, name)
      guard
        bestEffort(
          "retained image move",
          {
            try fm.createDirectory(at: trash, withIntermediateDirectories: true)
            for (source, target) in zip(sources, targets) where fm.fileExists(atPath: source.path) {
              if own.contains(image) {
                try fm.moveItem(at: source, to: target)
              } else {
                try fm.copyItem(at: source, to: target)
              }
            }
          })
      else { return nil }
      if name != image { renamed[image] = name }
    }
    return renamed
  }
  func restoreSeparate(_ record: SessionRecord, base: URL) -> SessionRecord {
    if record.rootMoved != nil { return restoreRoot(record, base: base) }
    var next = record
    next.trashed = false
    next.noticed = nil
    let directory = record.directory
    let markdown = URL(fileURLWithPath: record.file).lastPathComponent
    if fm.fileExists(atPath: directory.path),
      SessionIndex.key(directory).hasPrefix(SessionIndex.key(trashURL(base)) + "/")
    {
      let original = record.away.map { URL(fileURLWithPath: $0).lastPathComponent } ?? directory.lastPathComponent
      let target = base.appendingPathComponent(
        uniqueName(original) { fm.fileExists(atPath: base.appendingPathComponent($0).path) }, isDirectory: true)
      if (try? fm.moveItem(at: directory, to: target)) != nil {
        next.file = SessionIndex.key(target.appendingPathComponent(markdown))
      }
    }
    next.away = nil
    SessionIndex.shared.put(next)
    return next
  }
  func trashSeparate(_ id: UUID, base: URL) {
    let index = SessionIndex.shared
    guard var record = index.cloud(id, base: base), record.trashed != true, record.stem == nil else { return }
    if isRoot(record, base) {
      trashRoot(record, base: base)
      return
    }
    let directory = record.directory
    let markdown = URL(fileURLWithPath: record.file).lastPathComponent
    // An older session directory can be in a subfolder too, but never in .trash.
    guard SessionIndex.key(directory).hasPrefix(SessionIndex.key(base) + "/"),
      !SessionIndex.key(directory).hasPrefix(SessionIndex.key(trashURL(base)) + "/")
    else { return }
    if !fm.fileExists(atPath: directory.path) {
      record.trashed = true
      record.away = SessionIndex.key(directory)
      index.put(record)
      return
    }
    guard directoryUnmodified(directory, record.files) else {
      notice(record)
      return
    }
    let trash = trashURL(base)
    try? fm.createDirectory(at: trash, withIntermediateDirectories: true)
    let target = trash.appendingPathComponent(
      uniqueName(directory.lastPathComponent) { fm.fileExists(atPath: trash.appendingPathComponent($0).path) },
      isDirectory: true)
    guard (try? fm.moveItem(at: directory, to: target)) != nil else { return }
    record.away = SessionIndex.key(directory)
    record.trashed = true
    record.file = SessionIndex.key(target.appendingPathComponent(markdown))
    index.put(record)
  }
  /// A block of the combined file is saved in the trash as a separate note with images.
  func trashCombined(_ record: inout SessionRecord, base: URL) -> Bool {
    guard let note = record.note, let stem = record.stem else { return false }
    let assets = home(record, base: base).appendingPathComponent("assets")
    let trash = trashURL(base)
    for name in record.images {
      let url = assets.appendingPathComponent(name)
      if fm.fileExists(atPath: url.path),
        fileHash(url) != record.files["assets/" + name]
          || fm.fileExists(atPath: trash.appendingPathComponent("assets/" + name).path)
      {
        return false
      }
    }
    record.trashCopies = trashImages(record, base: base).copied
    let body = cloudSessionBody(
      note, images: record.images, fallbackTitle: record.fallback.flatMap { $0.isEmpty ? nil : $0 })
    let file = trash.appendingPathComponent(
      uniqueName(stem) { fm.fileExists(atPath: trash.appendingPathComponent($0 + ".md").path) } + ".md")
    guard (try? Data(body.utf8).write(to: file, options: .withoutOverwriting)) != nil else { return false }
    writeSessionTag(file, record.id)
    record.trashNote = SessionIndex.key(file)
    record.trashHash = sessionFingerprint(Data(body.utf8))
    record.trashed = true
    SessionIndex.shared.put(record)
    return true
  }
  func restoreCombined(_ record: SessionRecord, base: URL) -> SessionRecord {
    removeTrashCopies(record, base: base)
    moveImagesBack(record, base: base)
    if let note = record.trashNote, fileHash(URL(fileURLWithPath: note)) == record.trashHash {
      try? fm.removeItem(atPath: note)
    }
    var next = record
    next.trashed = false
    next.trashNote = nil
    next.trashHash = nil
    next.noticed = nil
    next.trashCopies = nil
    SessionIndex.shared.put(next)
    return next
  }
}
