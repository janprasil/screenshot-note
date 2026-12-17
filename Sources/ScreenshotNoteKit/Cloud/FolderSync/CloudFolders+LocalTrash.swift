import Foundation

extension CloudFolders {
  func notice(_ record: SessionRecord) {
    guard record.noticed != true else { return }
    var next = record
    next.noticed = true
    SessionIndex.shared.put(next)
    notify(LF("Relace „%@“ je na webu v koši, ale místní kopie je upravená, proto zůstává na místě.", record.title))
  }
  func trashURL(_ base: URL) -> URL { base.appendingPathComponent(".trash", isDirectory: true) }
  /// Najde relaci, kterou uživatel vrátil z .trash zpět do složky.
  func isRoot(_ record: SessionRecord, _ base: URL) -> Bool {
    record.stem == nil && (record.flat == true || SessionIndex.key(record.directory) == SessionIndex.key(base))
  }
  /// Soubor záznamu: u ploché relace Markdown podle cesty, obrázky ze společného assets/.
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
  /// Starší podsložky relací se zploští do kořene, pokud je nikdo neupravil; upravené zůstávají.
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
        // Volné jméno i pro kontext a video obrázku, které jdou s ním.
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
      // Nejdřív obrázky s kontextem a videem (vše, nebo nic), Markdown až nakonec: při chybě se vrátí jen přesuny a v kořeni nezůstane soubor bez tagu (M11).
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
      // Prázdná podsložka (jen skryté soubory) se odstraní.
      if ((fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])?
        .allObjects as? [URL]) ?? []).allSatisfy({
          (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile != true
        })
      {
        try? fm.removeItem(at: directory)
      }
      var files = [target.lastPathComponent: sessionFingerprint(Data(output.utf8))]
      for name in names.values { files["assets/" + name] = fileHash(assets.appendingPathComponent(name)) }
      // Otisky kontextu a videa se přenesou pod nový název (soubory se přesunuly beze změny).
      for (old, new) in names {
        let o = (old as NSString).deletingPathExtension
        let n = (new as NSString).deletingPathExtension
        for suffix in [".context.json", ".har", ".mp4"] {
          if let hash = record.files["assets/" + o + suffix] { files["assets/" + n + suffix] = hash }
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
  /// Obrázky ploché relace, které nepoužívá žádná jiná poznámka v jejím adresáři (kořen nebo podsložka).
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
  /// Obrázky relace jdou do .trash/assets: vlastní se přesunou, sdílené s živou relací zkopírují.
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
          // Video jde s posterem, aby se po obnovení dalo přejmenovat spolu s ním.
          for (source, side) in zip(assetVideoFiles(assets, image), assetVideoFiles(trash, image))
          where fm.fileExists(atPath: source.path) && !fm.fileExists(atPath: side.path) {
            bestEffort("trashed video move") { try fm.moveItem(at: source, to: side) }
          }
        }
      } else if (try? fm.copyItem(at: assets.appendingPathComponent(image), to: target)) != nil {
        copied.append(image)
      }
    }
    return (moved, copied)
  }
  /// Kopie sdílených obrázků z .trash zmizí, jen pokud jsou netknuté.
  private func removeTrashCopies(_ record: SessionRecord, base: URL) {
    for image in record.trashCopies ?? [] {
      let url = trashURL(base).appendingPathComponent("assets/" + image)
      if fileHash(url) == record.files["assets/" + image] {
        bestEffort("trash copy removal") { try fm.removeItem(at: url) }
      }
    }
  }
  /// Web přesunul do koše relaci z kořene: do .trash jde jen její Markdown a vlastní obrázky.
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
  /// Vrátí Markdown a přesunuté obrázky na původní místa; obsazené názvy dostanou příponu.
  private func restoreRoot(_ record: SessionRecord, base: URL, markdown found: URL? = nil) -> SessionRecord {
    var next = record
    let trash = trashURL(base)
    next.trashed = false
    next.noticed = nil
    let original = URL(fileURLWithPath: record.away ?? record.file)
    let current = found ?? URL(fileURLWithPath: record.file)
    // Obrázky se vrací vedle Markdownu: do původního adresáře (podsložky), jinak do kořene.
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
      let name =
        uniqueName(stem) { candidate in
          [ext, "mp4", "frames"].contains {
            fm.fileExists(atPath: assets.appendingPathComponent(candidate + "." + $0).path)
          }
        } + "." + ext
      if bestEffort(
        "restored image move",
        {
          try fm.createDirectory(at: assets, withIntermediateDirectories: true)
          try fm.moveItem(at: trash.appendingPathComponent("assets/" + image), to: assets.appendingPathComponent(name))
        })
      {
        for (source, side) in zip(
          assetVideoFiles(trash.appendingPathComponent("assets"), image), assetVideoFiles(assets, name))
        where fm.fileExists(atPath: source.path) && !fm.fileExists(atPath: side.path) {
          bestEffort("restored video move") { try fm.moveItem(at: source, to: side) }
        }
        if name != image { renamed[image] = name }
      }
    }
    if !renamed.isEmpty {
      // Obsazený název: záznam i odkazy v Markdownu ukazují na přejmenovaný obrázek.
      next.images = next.images.map { renamed[$0] ?? $0 }
      next.notes = Dictionary(next.notes.map { (renamed[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
      next.imageComments = next.imageComments.map {
        Dictionary($0.map { (renamed[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
      }
      for (old, new) in renamed {
        if let hash = next.files.removeValue(forKey: "assets/" + old) { next.files["assets/" + new] = hash }
        let video = { (name: String) -> String in "assets/" + (name as NSString).deletingPathExtension + ".mp4" }
        if let hash = next.files.removeValue(forKey: video(old)) { next.files[video(new)] = hash }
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
  func userRestored(_ record: SessionRecord, base: URL) -> URL? {
    if record.rootMoved != nil {
      // Markdown vrácený uživatelem z .trash do kořene.
      guard !fm.fileExists(atPath: record.file) else { return nil }
      let name = URL(fileURLWithPath: record.file).lastPathComponent
      let hash = record.files[name]
      // Kořen i původní podsložka.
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
      for (source, side) in zip(
        assetVideoFiles(trashURL(base).appendingPathComponent("assets"), name),
        assetVideoFiles(home.appendingPathComponent("assets"), name))
      where fm.fileExists(atPath: source.path) && !fm.fileExists(atPath: side.path) {
        bestEffort("restored video move") { try fm.moveItem(at: source, to: side) }
      }
    }
  }
  /// Video posteru v .trash: MP4 jen netknuté (hash z indexu), složka snímků s ním.
  private func removeTrashedVideo(_ record: SessionRecord, image: String, base: URL) {
    let files = assetVideoFiles(trashURL(base).appendingPathComponent("assets"), image)
    guard let hash = record.files["assets/" + (image as NSString).deletingPathExtension + ".mp4"],
      fileHash(files[0]) == hash
    else { return }
    for url in files { try? fm.removeItem(at: url) }
  }
  /// Natrvalo smazaná relace zmizí z .trash, jen pokud ji nikdo neupravil.
  func purge(_ record: SessionRecord, base: URL) {
    let index = SessionIndex.shared
    if let moved = record.rootMoved {
      // Smaže se jen to, co se do .trash přesunulo s relací, a jen netknuté.
      let markdown = URL(fileURLWithPath: record.file)
      if SessionIndex.key(markdown).hasPrefix(SessionIndex.key(trashURL(base)) + "/"),
        fileHash(markdown) == record.files[markdown.lastPathComponent]
      {
        try? fm.removeItem(at: markdown)
      }
      for image in moved {
        let url = trashURL(base).appendingPathComponent("assets/" + image)
        if fileHash(url) == record.files["assets/" + image] {
          try? fm.removeItem(at: url)
          removeTrashedVideo(record, image: image, base: base)
        }
      }
      removeTrashCopies(record, base: base)
      index.remove(record)
      return
    }
    if record.stem != nil {
      if record.trashed == true {
        if let note = record.trashNote, fileHash(URL(fileURLWithPath: note)) == record.trashHash {
          try? fm.removeItem(atPath: note)
        }
        for name in record.images {
          let url = trashURL(base).appendingPathComponent("assets/" + name)
          if fileHash(url) == record.files["assets/" + name] {
            try? fm.removeItem(at: url)
            removeTrashedVideo(record, image: name, base: base)
          }
        }
      } else {
        var copy = record
        _ = trashCombined(&copy, base: base)
      }
    } else {
      let directory = record.directory
      // Mazat se smí jen adresář uvnitř .trash, nikdy kořen složky.
      if record.trashed == true {
        if SessionIndex.key(directory).hasPrefix(SessionIndex.key(trashURL(base)) + "/"),
          directoryUnmodified(directory, record.files)
        {
          try? fm.removeItem(at: directory)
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
  /// Retenční smazání: soubory jdou do .trash i upravené a záznam z indexu zmizí.
  /// Úklid koše (purge) pracuje jen se záznamy indexu, takže tyto soubory už nikdy nesmaže.
  /// Při chybě přesunu záznam zůstává a další synchronizace to zkusí znovu.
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
        // Obrázky dřív než Markdown, aby šlo přepsat odkazy na přejmenované.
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
            // Štítek relace se zapíše i po nepovedeném přepisu odkazů (jako dřív), aby soubor nepřišel o ID.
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
    // Přesun mohl změnit cestu záznamu; maže se podle ID a kořene.
    index.remove(record)
    if let id = UUID(uuidString: record.id), let current = index.cloud(id, base: base) { index.remove(current) }
    return true
  }
  /// Obrázky relace s videem a kontextem jdou do .trash/assets; obsazený název dostane příponu.
  /// Vlastní se přesunou, sdílené s jinou relací zkopírují; nil = přesun selhal.
  private func retainImages(_ record: SessionRecord, base: URL) -> [String: String]? {
    let home = imageHome(record, base: base)
    let assets = home.appendingPathComponent("assets")
    let trash = trashURL(base).appendingPathComponent("assets")
    let own = Set(ownImages(record, container: home))
    var renamed: [String: String] = [:]
    for image in record.images where fm.fileExists(atPath: assets.appendingPathComponent(image).path) {
      let stem = (image as NSString).deletingPathExtension
      let ext = (image as NSString).pathExtension
      let name =
        uniqueName(stem) { candidate in
          [ext, "context.json", "har", "mp4", "frames"].contains {
            fm.fileExists(atPath: trash.appendingPathComponent(candidate + "." + $0).path)
          }
        } + "." + ext
      let sources =
        [assets.appendingPathComponent(image)] + assetContextFiles(assets, image) + assetVideoFiles(assets, image)
      let targets = [trash.appendingPathComponent(name)] + assetContextFiles(trash, name) + assetVideoFiles(trash, name)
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
    // Starší adresář relace může ležet i v podsložce, nikdy ale v .trash.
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
  /// Blok společného souboru se v koši uloží jako samostatná poznámka s obrázky.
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
