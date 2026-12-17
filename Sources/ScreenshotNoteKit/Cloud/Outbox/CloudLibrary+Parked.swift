import Foundation

extension CloudLibrary {
  private var conflictsDirectory: URL { queue.appendingPathComponent(".conflicts", isDirectory: true) }
  func parkedLocation(_ name: String) throws -> URL {
    try fm.createDirectory(
      at: conflictsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return conflictsDirectory.appendingPathComponent(
      uniqueName(name + "-" + String(Int(now().timeIntervalSince1970))) {
        fm.fileExists(atPath: self.conflictsDirectory.appendingPathComponent($0).path)
      }, isDirectory: true)
  }
  /// false: odložená kopie se nezapsala a úprava zůstává ve frontě i se svým počtem chyb (odstup běží dál).
  // Odložené a osiřelé položky fronty: vždy viditelné s možností Zkusit znovu / Uložit lokálně / Zahodit.
  struct ParkedItem {
    enum Kind { case upload, addition, edit, removal }
    let url: URL
    let kind: Kind
    let sessionID: UUID
    let title: String
    let reason: String?
    // Položka jiného účtu nebo bez připojení zůstala ve frontě.
    let stranded: Bool
    let retryable: Bool
  }
  private func belongs(_ endpoint: String, _ owner: UUID) -> Bool {
    connection?.endpoint == endpoint && connection?.ownerID == owner
  }
  var parkedItems: [ParkedItem] {
    var result: [ParkedItem] = []
    for url
      in ((try? fm.contentsOfDirectory(
        at: conflictsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []).sorted(by: {
        $0.lastPathComponent < $1.lastPathComponent
      })
    {
      let reason = (try? String(contentsOf: url.appendingPathComponent("reason.txt"), encoding: .utf8)).flatMap {
        $0.isEmpty ? nil : $0
      }
      if let job = readJob(url, strict: false) {
        result.append(
          ParkedItem(
            url: url, kind: job.manifest.base_images == nil ? .upload : .addition, sessionID: job.sessionID,
            title: job.manifest.title, reason: reason, stranded: false, retryable: belongs(job.endpoint, job.ownerID)))
      } else if let edit = readEdit(
        url.hasDirectoryPath || url.pathExtension.isEmpty ? url.appendingPathComponent("edit.json") : url)
        ?? readEdit(url)
      {
        result.append(
          ParkedItem(
            url: url, kind: .edit, sessionID: edit.sessionID, title: edit.fields.title, reason: reason, stranded: false,
            retryable: belongs(edit.endpoint, edit.ownerID)))
      } else if let removal = readRemoval(url.appendingPathComponent("removal.json")) {
        result.append(
          ParkedItem(
            url: url, kind: .removal, sessionID: removal.sessionID, title: sessionTitle(removal.sessionID),
            reason: reason, stranded: false, retryable: belongs(removal.endpoint, removal.ownerID)))
      }
    }
    // Fronta jiného účtu (nebo po odpojení) se nenahrává, ale nesmí zmizet z očí.
    for directory in entries() {
      if let job = readJob(directory), !belongs(job.endpoint, job.ownerID) {
        result.append(
          ParkedItem(
            url: directory, kind: job.manifest.base_images == nil ? .upload : .addition, sessionID: job.sessionID,
            title: job.manifest.title, reason: nil, stranded: true, retryable: false))
      }
    }
    for file
      in ((try? fm.contentsOfDirectory(
        at: editsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
    {
      if let edit = readEdit(file), !belongs(edit.endpoint, edit.ownerID) {
        result.append(
          ParkedItem(
            url: file, kind: .edit, sessionID: edit.sessionID, title: edit.fields.title, reason: nil, stranded: true,
            retryable: false))
      }
    }
    for file
      in ((try? fm.contentsOfDirectory(at: tagsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))
      ?? [])
    {
      if let edit = readEdit(file), !belongs(edit.endpoint, edit.ownerID) {
        result.append(
          ParkedItem(
            url: file, kind: .edit, sessionID: edit.sessionID, title: edit.fields.title, reason: nil, stranded: true,
            retryable: false))
      }
    }
    return result
  }
  private func editFile(_ item: ParkedItem) -> URL {
    item.url.pathExtension.lowercased() == "json" ? item.url : item.url.appendingPathComponent("edit.json")
  }
  /// Položku, kterou se nepodařilo uložit lokálně, přesune mezi odložené (Odložené…).
  func parkStopped(_ item: ParkedItem) throws {
    if item.kind == .edit {
      guard let edit = readEdit(editFile(item)) else { throw CloudFailure.invalid }
      guard parkEdit(editFile(item), edit, reason: Self.stoppedFailure.message) else {
        throw CloudFailure(L("Úpravu se nepodařilo odložit. Zůstává ve frontě."))
      }
      return
    }
    guard let job = readJob(item.url, strict: false) else { throw CloudFailure.invalid }
    try park(item.url, job, reason: Self.stoppedFailure.message)
  }
  /// Čekající nahrání, doplnění a úpravy jedné cloudové složky; relace složky podle ID z indexu.
  func folderQueue(folder: UUID, sessions: Set<UUID>) -> [ParkedItem] {
    var result: [ParkedItem] = []
    for (url, job) in jobs() where job.manifest.folder_id == folder || sessions.contains(job.sessionID) {
      result.append(
        ParkedItem(
          url: url, kind: job.manifest.base_images == nil ? .upload : .addition, sessionID: job.sessionID,
          title: job.manifest.title, reason: nil, stranded: false, retryable: false))
    }
    for (url, edit) in edits() where sessions.contains(edit.sessionID) {
      result.append(
        ParkedItem(
          url: url, kind: .edit, sessionID: edit.sessionID, title: edit.fields.title, reason: nil, stranded: false,
          retryable: false))
    }
    for (url, edit) in tagEdits() where sessions.contains(edit.sessionID) {
      result.append(
        ParkedItem(
          url: url, kind: .edit, sessionID: edit.sessionID, title: edit.fields.title, reason: nil, stranded: false,
          retryable: false))
    }
    return result
  }
  /// Čekající i odložená mazání příloh relací složky; po ukončení synchronizace se už neposílají.
  func folderRemovals(sessions: Set<UUID>) -> [URL] {
    removals().filter { sessions.contains($0.1.sessionID) }.map(\.0)
      + parkedItems.filter { $0.kind == .removal && sessions.contains($0.sessionID) }.map(\.url)
  }
  func dropRemovals(_ files: [URL]) {
    for file in files { try? fm.removeItem(at: file) }
    didChange?()
  }
  /// Text čekající úpravy (pro zápis do místního souboru).
  func editFields(_ item: ParkedItem) -> CloudEdit.Fields? {
    item.kind == .edit ? readEdit(editFile(item))?.fields : nil
  }
  /// Vrátí odloženou položku do fronty a vynuluje její chyby.
  func retryParked(_ item: ParkedItem) throws {
    guard item.retryable, !item.stranded else { throw CloudFailure.invalid }
    let lower = item.sessionID.uuidString.lowercased()
    if item.kind == .removal {
      // Čekající mazání stejné relace se sloučí; indexy se nezdvojí.
      guard let removal = readRemoval(item.url.appendingPathComponent("removal.json")) else {
        throw CloudFailure.invalid
      }
      // Ukončená synchronizace by mazání z fronty zahodila; zůstane odložené.
      if stopped(nil, item.sessionID) { throw Self.stoppedFailure }
      try storeRemoval(removal)
      try fm.removeItem(at: item.url)
      clearRemovalFailures(lower)
      retryAt = .distantPast
      didChange?()
      return
    }
    if item.kind == .edit {
      let target = editsDirectory.appendingPathComponent(lower + ".json")
      guard !fm.fileExists(atPath: target.path) else {
        throw CloudFailure(L("Pro tuto relaci už čeká jiná úprava. Zkus to znovu po jejím nahrání."))
      }
      try fm.createDirectory(
        at: editsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try fm.moveItem(at: editFile(item), to: target)
      if item.url != editFile(item) { try? fm.removeItem(at: item.url) }
    } else {
      let target = queue.appendingPathComponent(lower, isDirectory: true)
      guard !fm.fileExists(atPath: target.path) else {
        throw CloudFailure(L("Předchozí doplnění této relace ještě čeká na nahrání. Zkus to znovu po jeho dokončení."))
      }
      try? fm.removeItem(at: item.url.appendingPathComponent("reason.txt"))
      try fm.moveItem(at: item.url, to: target)
    }
    clearFailure("job:" + lower)
    clearFailure("edit:" + lower)
    retryAt = .distantPast
    didChange?()
  }
  /// Uloží obsah položky jako místní relaci do zvoleného adresáře a položku z fronty odebere.
  /// `onlyAdded`: u doplnění jen nové snímky (původní relace na disku už je).
  @discardableResult func saveParkedLocally(_ item: ParkedItem, to folder: URL, onlyAdded: Bool = false) throws -> URL {
    // Mazání příloh nemá co uložit.
    if item.kind == .removal { throw CloudFailure.invalid }
    if item.kind == .edit {
      guard let edit = readEdit(editFile(item)) else { throw CloudFailure.invalid }
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
      let file = folder.appendingPathComponent(
        uniqueName(readableSessionName(edit.fields.title, created: Date())) {
          fm.fileExists(atPath: folder.appendingPathComponent($0 + ".md").path)
        } + ".md")
      // Úprava nese jen text; popisky zůstanou v pořadí snímků.
      let captions = edit.fields.captions.enumerated().filter { !$0.element.isEmpty }.map {
        "\($0.offset+1). " + $0.element
      }.joined(separator: "\n\n")
      // Odložené štítky se použijí na poslední známé štítky relace.
      let known =
        SessionIndex.shared.all.first { $0.isCloud && $0.id == edit.sessionID.uuidString.lowercased() }?.tags ?? []
      try Data(
        renderSessionTemplate(
          defaultMarkdownTemplate, title: edit.fields.title, screenshots: captions, text: edit.fields.comment,
          tags: edit.allTags?.applied(to: known) ?? []
        ).utf8
      ).write(to: file, options: .withoutOverwriting)
      try discardParked(item, permanently: true)
      return file
    }
    guard let job = readJob(item.url, strict: false) else { throw CloudFailure.invalid }
    let work = fm.temporaryDirectory.appendingPathComponent(
      "ScreenshotNote-Parked-" + UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: work) }
    var draft = Draft(images: [], comment: job.manifest.comment, title: job.manifest.title, imageNotes: [:])
    let skip = onlyAdded ? (job.manifest.base_images ?? 0) : 0
    for (image, caption) in zip(job.manifest.images, job.manifest.captions) where image.index > skip {
      let name = "\(image.index).png"
      try fm.copyItem(at: item.url.appendingPathComponent(name), to: work.appendingPathComponent(name))
      draft.images.append(name)
      if !caption.isEmpty { draft.imageNotes?[name] = caption }
      // Video z úlohy (MP4 a snímky) se vrátí vedle posteru, jinak by se ztratilo.
      let items = (job.attachments ?? []).filter { $0.index == image.index }
      if let video = items.first(where: { $0.kind == "video" }), let duration = video.durationMs,
        let width = video.width, let height = video.height,
        fm.fileExists(atPath: item.url.appendingPathComponent(video.filename).path)
      {
        let poster = work.appendingPathComponent(name)
        let sides = videoSidecars(poster)
        try fm.copyItem(at: item.url.appendingPathComponent(video.filename), to: sides[0])
        try fm.createDirectory(at: sides[1], withIntermediateDirectories: true)
        var frames: [VideoInfo.Frame] = []
        for frame in items where frame.kind.hasPrefix("frame-") {
          guard let ms = frame.timestampMs, fm.fileExists(atPath: item.url.appendingPathComponent(frame.filename).path)
          else { continue }
          let file = String(frame.kind.dropFirst(6)) + ".png"
          try fm.copyItem(
            at: item.url.appendingPathComponent(frame.filename), to: sides[1].appendingPathComponent(file))
          frames.append(.init(file: file, ms: ms))
        }
        try JSONEncoder().encode(
          VideoInfo(
            durationMs: duration, width: width, height: height, frames: frames.sorted { $0.ms < $1.ms },
            startedAtMs: video.startedAtMs)
        ).write(to: sides[1].appendingPathComponent("video.json"))
      }
    }
    try finish(draft, root: work, dest: folder)
    try discardParked(item, permanently: true)
    return folder
  }
  /// Zahodí položku (do Koše v macOS); obsah po uložení lokálně se maže rovnou.
  func discardParked(_ item: ParkedItem, permanently: Bool = false) throws {
    if permanently { try fm.removeItem(at: item.url) } else { try recycle(item.url) }
    let lower = item.sessionID.uuidString.lowercased()
    clearFailure("job:" + lower)
    clearFailure("edit:" + lower)
    clearRemovalFailures(lower)
    didChange?()
  }
}
