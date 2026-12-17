import Foundation

extension CloudFolders {
  @MainActor func materializeCombined(
    _ items: [RemoteNoteList.Note], trashed: [RemoteNoteList.Note], topic: Topic, base: URL, endpoint: CloudEndpoint,
    token: String
  ) async throws {
    guard isCurrent(topic, token: token), let owner = topic.cloudOwnerID, let folderID = topic.cloudFolderID else {
      throw CloudFailure.invalid
    }
    let index = SessionIndex.shared
    let name = validCombinedFile(topic.combinedFile) ? topic.combinedFile : defaultCombinedFile
    var sections: [(SessionRecord, Int)] = []
    var refreshed = Set<String>()
    var relocated = Set<String>()
    var failure: Error?
    // Štítky bloku, který v souboru zůstává; nové patří až novému bloku.
    var blockTags: [String: [String]?] = [:]
    // Obrázky relace leží v assets/ vedle jejího společného souboru (kořen nebo podsložka).
    func assetsOf(_ r: SessionRecord) -> URL { home(r, base: base).appendingPathComponent("assets", isDirectory: true) }
    func present(_ r: SessionRecord) -> Bool {
      r.note != nil && !r.images.isEmpty
        && r.images.allSatisfy { fm.fileExists(atPath: assetsOf(r).appendingPathComponent($0).path) }
    }
    // Relace bez názvu: změna výchozího názvu přegeneruje její blok.
    func markFallback(_ r: inout SessionRecord) {
      let want =
        (r.note?.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? false)
        ? DefaultTitle.resolve(topic) : ""
      // Starší záznam s názvem jen dostane značku, bez přegenerování.
      if r.fallback != want {
        let silent = r.fallback == nil && want == ""
        r.fallback = want
        index.put(r)
        if !silent { refreshed.insert(r.id) }
      }
    }
    for (order, item) in items.enumerated() {
      var record = index.cloud(item.id, base: base)
      if let saved = record, saved.stem == nil { record = nil }
      if let saved = record, saved.trashed == true { record = restoreCombined(saved, base: base) }
      // Jiná podsložka na serveru: obrázky jdou k jejímu souboru, blok se přesune při zápisu.
      let want = container(item.subfolder, base: base)
      if var saved = record {
        saved.subfolder = item.subfolder
        saved.location = item.location_revision?.value ?? saved.location
        if topic.subfolders != nil, resolved(item.subfolder, base: base), !saved.file.isEmpty,
          SessionIndex.key(home(saved, base: base)) != SessionIndex.key(want)
        {
          if let moved = moveCombinedImages(saved, to: want, file: want.appendingPathComponent(name), base: base) {
            saved = moved
            relocated.insert(saved.id)
          }
        }
        if saved != record {
          index.put(saved)
          record = saved
        }
      }
      if var saved = record, let updated = item.updated_at, saved.updated == updated,
        item.revision == nil || item.revision?.value == saved.revision,
        renderUpToDate(saved.render, title: saved.title, combined: true), present(saved)
      {
        markFallback(&saved)
        sections.append((saved, order))
        continue
      }
      let fetched: (RemoteNote, RemoteNoteStamp?, String)
      do { fetched = try await fetchNote(item.id, endpoint: endpoint, token: token) } catch {
        // Nedostupná relace: známý blok zůstává beze změny, nová se přidá při dalším průchodu.
        guard isCurrent(topic, token: token), record?.note != nil || record == nil else { throw error }
        failure = failure ?? error
        if let saved = record { sections.append((saved, order)) }
        continue
      }
      let (note, stamp, digest) = fetched
      let created = stamp?.created_at ?? item.created_at
      if record == nil {
        record = migrateCombined(item.id, created: created, topic: topic, base: base, endpoint: endpoint, owner: owner)
      }
      if var saved = record, saved.digest == digest, Self.renderCurrent(saved, note, combined: true), present(saved) {
        saved.updated = stamp?.updated_at ?? item.updated_at
        saved.created = saved.created ?? created
        saved.revision = stamp?.revision?.value ?? saved.revision
        saved.render = cloudRenderVersion
        index.put(saved)
        markFallback(&saved)
        sections.append((saved, order))
        continue
      }
      let data: [Data]
      let contexts: [Int: [String: Data]]
      do {
        data = try await images(note, topic: topic, endpoint: endpoint, token: token)
        contexts = try await contextAttachments(note, topic: topic, endpoint: endpoint, token: token)
      } catch {
        guard isCurrent(topic, token: token), record?.note != nil || record == nil else { throw error }
        failure = failure ?? error
        if let saved = record { sections.append((saved, order)) }
        continue
      }
      guard try Topics.checkedDestination(topic.folder) == base, isCurrent(topic, token: token) else {
        throw CloudFailure.invalid
      }
      let assets = record.map(assetsOf) ?? want.appendingPathComponent("assets", isDirectory: true)
      try fm.createDirectory(at: assets, withIntermediateDirectories: true)
      let stem =
        record?.stem
        ?? uniqueStem(
          readableSessionName(
            note.title, created: parseServerDate(created) ?? Date(), fallback: DefaultTitle.resolve(topic)), base: base,
          home: want)
      var names = Array((record?.images ?? []).prefix(data.count))
      var files = record?.files ?? [:]
      for (i, bytes) in data.enumerated() {
        if i >= names.count {
          names.append(
            uniqueName(stem + "-\(i+1)") { assetStemTaken(assets, $0) || names.contains($0 + ".png") } + ".png")
        }
        let url = assets.appendingPathComponent(names[i])
        let existing = try? boundedData(url, max: 52_428_800)
        // Místně upravený obrázek zůstává; převzatý originál, ze kterého server vznikl, se nepřepisuje.
        let source =
          existing != nil && record?.shas?.indices.contains(i) == true && record?.shas?[i] == sessionFingerprint(bytes)
          && existing.map(sessionFingerprint) == files["assets/" + names[i]]
        if source { continue }
        if existing == nil || (existing != bytes && existing.map(sessionFingerprint) == files["assets/" + names[i]]) {
          try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
          try bytes.write(to: url, options: .atomic)
        }
        files["assets/" + names[i]] = sessionFingerprint(bytes)
      }
      // Přílohy kontextu i ve společném souboru; index relace nese jejich hashe.
      let sides = try writeContextAttachments(contexts, names: names, assets: assets, previous: record?.files ?? [:])
      files = files.filter {
        !$0.key.hasSuffix(".context.json") && !$0.key.hasSuffix(".har") && !$0.key.hasSuffix(".mp4")
      }.merging(sides) { a, _ in a }
      var next = cloudRecord(item.id, topic: topic, base: base, body: "", images: names, note: note)
      next.combined = true
      next.files = files.filter { names.contains(String($0.key.dropFirst(7))) || sides[$0.key] != nil }
      next.updated = stamp?.updated_at ?? item.updated_at
      next.created = record?.created ?? created
      // Nová relace patří do souboru své podsložky.
      next.digest = digest
      next.shas = data.map(sessionFingerprint)
      next.note = note
      next.stem = stem
      next.file = record?.file ?? SessionIndex.key(want.appendingPathComponent(name))
      next.revision = stamp?.revision?.value
      next.subfolder = item.subfolder
      next.location = item.location_revision?.value ?? record?.location
      // Metadata čtení patří bloku v souboru; nová se zapíšou až s novým blokem.
      next.render = cloudRenderVersion
      next.imageTemplate = record?.imageTemplate ?? note.image_template
      next.imageComments = record.map { $0.imageComments } ?? cloudImageComments(note, images: names)
      if let saved = record {
        blockTags[saved.id] = saved.tags
        next.start = saved.start
        next.length = saved.length
        next.hash = saved.hash
        next.heading = saved.heading
        next.footer = saved.footer
      }
      // Obsahově shodná relace (jen nové porovnání) se nebere jako změna.
      let same =
        record.map {
          $0.note.map { old in
            old.title == note.title && old.comment == note.comment && old.captions == note.captions
              && effectiveSessionTemplate(old.template) == effectiveSessionTemplate(note.template)
              && (!note.template.contains("{author}") || old.author == note.author)
              && old.comments == note.comments && old.comment_template == note.comment_template
              && old.image_template == note.image_template && old.issues == note.issues && old.tags == note.tags
          } ?? false && $0.render == cloudRenderVersion && $0.shas == next.shas
        } ?? false
      next.fallback = record?.fallback
      index.put(next)
      markFallback(&next)
      sections.append((next, order))
      if !same { refreshed.insert(next.id) }
    }
    // Relace mimo oba seznamy, kterou kontrola nesmazala ani nepřesunula (neznámý důvod 404, 404 bez obálky, limit kontrol): blok zůstává.
    let listed = Set((items + trashed).map { $0.id.uuidString.lowercased() })
    for record in index.cloudRecords(base: base, folder: folderID)
    where !listed.contains(record.id) && record.stem != nil && record.trashed != true && present(record) {
      sections.append((record, items.count + sections.count))
    }
    for item in trashed {
      guard var record = index.cloud(item.id, base: base), record.stem != nil, record.trashed != true else { continue }
      // Upravené obrázky zůstávají a blok také.
      if !trashCombined(&record, base: base) {
        notice(record)
        if present(record) { sections.append((record, items.count + sections.count)) }
      }
    }
    let dated = sections.map { parseServerDate($0.0.created) }
    let ordered =
      dated.allSatisfy({ $0 != nil })
      ? zip(sections, dated).sorted { ($0.1!, $0.0.1) < ($1.1!, $1.0.1) }.map(\.0) : sections.sorted { $0.1 < $1.1 }
    let marker = "\u{0}sessions\u{0}"
    // Název a popis složky jsou data ze serveru.
    let folderText = combinedFolderText(topic)
    var skeleton = renderCombinedTemplate(
      topic.combinedTemplate ?? defaultCombinedTemplate, folderName: folderText.0, folderDescription: folderText.1,
      sessions: marker)
    if !skeleton.contains(marker) { skeleton += marker }
    let split = (skeleton as NSString).range(of: marker)
    let header = (skeleton as NSString).substring(to: split.location)
    let footer = (skeleton as NSString).substring(from: NSMaxRange(split))
    // Jeden společný soubor na adresář: kořen vždy, podsložka s relacemi nebo s dřív zapsaným souborem.
    var groups: [String: (URL, [SessionRecord])] = [SessionIndex.key(base): (base, [])]
    for (record, _) in ordered {
      let dir = home(record, base: base)
      groups[SessionIndex.key(dir), default: (dir, [])].1.append(record)
    }
    for dir in (resolvedSubfolders[SessionIndex.key(base)] ?? [:]).values
    where groups[SessionIndex.key(dir)] == nil && index.generated(dir.appendingPathComponent(name)) != nil {
      groups[SessionIndex.key(dir)] = (dir, [])
    }
    guard try Topics.checkedDestination(topic.folder) == base, isCurrent(topic, token: token) else {
      throw CloudFailure.invalid
    }
    for (_, (dir, list)) in groups.sorted(by: { $0.key < $1.key }) {
      let assets = dir.appendingPathComponent("assets", isDirectory: true)
      var text = header
      var placed: [(SessionRecord, Int, String)] = []
      for (i, record) in list.enumerated() {
        if i > 0 { text += "\n\n---\n\n" }
        let body = cloudSessionBody(
          record.note!, images: record.images, contexts: diskContexts(record.images, assets: assets),
          fallbackTitle: DefaultTitle.resolve(topic))
        placed.append((record, (text as NSString).length, body))
        text += body
      }
      text += footer
      var target = dir.appendingPathComponent(name)
      let generated = Data(text.utf8)
      let existing = try? boundedData(target, max: markdownReadLimit)
      // Účtenka starší verze patří jen souboru v kořeni.
      let root = SessionIndex.key(dir) == SessionIndex.key(base)
      let baseline =
        index.generated(target)
        ?? (root
          ? readReceipt(receiptFile(endpoint, owner: owner, base: base, id: folderID, kind: "combined-file:" + name))?
            .fingerprint : nil)
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
      let mainKey = SessionIndex.key(target)
      let current = existing.flatMap { String(data: $0, encoding: .utf8) }.map { $0 as NSString }
      // Ručně vedený soubor, který už obsahuje všechny relace beze změny, nepotřebuje kopii _cloud.
      let covered =
        existing != generated && existing.map(sessionFingerprint) != baseline && current != nil && !placed.isEmpty
        && placed.allSatisfy { entry in
          entry.0.file == mainKey && !refreshed.contains(entry.0.id)
            && locateSession(entry.0, in: current!, avoid: []).map {
              sessionFingerprint(Data(current!.substring(with: $0.0).utf8)) == entry.0.hash
            } == true
        }
      if existing == generated || covered {
      } else if existing == nil || existing.map(sessionFingerprint) == baseline {
        try generated.write(to: target, options: .atomic)
      } else {
        target = try writeGeneratedCopy(
          generated, to: dir.appendingPathComponent((name as NSString).deletingPathExtension + "_cloud.md"))
      }
      index.batch {
        if !covered { index.setGenerated(target, sessionFingerprint(generated)) }
        for (record, start, body) in placed {
          // Bloky z ručně upraveného hlavního souboru se dál hlídají v něm a drží svou pozici.
          var next = record
          next.combined = true
          // Přesunutá relace vždy ukazuje tam, kam se její blok zapsal.
          if record.file == mainKey && (covered || SessionIndex.key(target) != mainKey)
            && !relocated.contains(record.id)
          {
            if let kept = blockTags[record.id] { next.tags = kept }
            index.put(next)
            continue
          }
          if let note = next.note {
            next.imageTemplate = note.image_template
            next.imageComments = cloudImageComments(note, images: next.images)
          }
          next.file = SessionIndex.key(target)
          next.start = start
          next.length = (body as NSString).length
          next.hash = sessionFingerprint(Data(body.utf8))
          next.heading = firstLine(body)
          next.footer = footer
          index.put(next)
        }
      }
      tagCombinedFile(target)
    }
    if let failure { throw failure }
  }
  /// Obrázky relace společného souboru se přesunou do assets/ jiného adresáře; obsazené názvy dostanou příponu.
  /// nil = některý přesun selhal: vše se vrátilo a blok zůstává ve svém adresáři (zkusí se při dalším průchodu).
  private func moveCombinedImages(_ record: SessionRecord, to target: URL, file: URL, base: URL) -> SessionRecord? {
    let source = home(record, base: base).appendingPathComponent("assets")
    let assets = target.appendingPathComponent("assets")
    var next = record
    var renamed: [String: String] = [:]
    var moved: [(URL, URL)] = []
    try? fm.createDirectory(at: assets, withIntermediateDirectories: true)
    for image in record.images
    where !image.contains("/") && fm.fileExists(atPath: source.appendingPathComponent(image).path) {
      let stem = (image as NSString).deletingPathExtension
      let ext = (image as NSString).pathExtension
      let name =
        mergedName(stem) { candidate in
          [ext, "context.json", "har", "mp4", "frames"].contains {
            fm.fileExists(atPath: assets.appendingPathComponent(candidate + "." + $0).path)
          }
        } + "." + ext
      // Obrázek s kontextem a videem jde jako celek; selhání vrátí všechny přesuny relace a relace zůstane, kde byla (M11).
      let pairs = Array(
        zip(
          [source.appendingPathComponent(image)] + assetContextFiles(source, image) + assetVideoFiles(source, image),
          [assets.appendingPathComponent(name)] + assetContextFiles(assets, name) + assetVideoFiles(assets, name)))
      guard moveAll(pairs, "combined image move") else {
        moveBack(moved)
        return nil
      }
      moved += pairs.filter { fm.fileExists(atPath: $0.1.path) }
      if name != image { renamed[image] = name }
    }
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
      ] { if let hash = next.files.removeValue(forKey: "assets/" + from) { next.files["assets/" + to] = hash } }
    }
    // Blok zatím v novém souboru není; zapíše se při skládání.
    next.file = SessionIndex.key(file)
    next.start = 0
    next.length = 0
    next.hash = ""
    return next
  }
}
