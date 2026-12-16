import AppKit

/// Parametry snímku nebo videa z akce Zkratek; menu a klávesové zkratky je nepoužívají.
public struct CaptureRequest: Equatable {
  public var folderID: String?
  public var title: String?
  public var note: String?
  /// Nová samostatná relace uložená bez dialogu; rozpracovaný koncept zůstane beze změny.
  public var saveNow: Bool
  public init(folderID: String? = nil, title: String? = nil, note: String? = nil, saveNow: Bool = false) {
    self.folderID = folderID
    self.title = Self.text(title)
    self.note = Self.text(note)
    self.saveNow = saveNow
  }
  private static func text(_ value: String?) -> String? {
    value.flatMap {
      let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }
  }
}

/// Snímek, který do konceptu nepatří: duplicita, název s lomítkem nebo soubor mimo adresář konceptu.
struct ShotRejected: LocalizedError { var errorDescription: String? { L("Snímek se nepodařilo přidat do relace.") } }
extension Draft {
  /// Jediné místo, kde snímek nebo záznam vstupuje do konceptu: okno poznámky, doručení bez okna i snímek z iPhonu
  /// do odloženého konceptu (RemoteSessions.moveRemote).
  /// Kontext z prohlížeče se zapíše jako <název>.context.json, nadpis a poznámka přijdou z akce Zkratek.
  mutating func appendShot(_ name: String, root: URL, context: Bool, request: CaptureRequest?) throws {
    // Jen běžný soubor přímo v adresáři konceptu (attributesOfItem nenásleduje symlink).
    guard !name.isEmpty, !images.contains(name), !name.contains("/"), name != ".", name != "..",
      (try? fm.attributesOfItem(atPath: root.appendingPathComponent(name).path))?[.type] as? FileAttributeType
        == .typeRegular
    else { throw ShotRejected() }
    images.append(name)
    if context { contexts = (contexts ?? [:]).merging([name: name + ".context.json"]) { $1 } }
    applyCaptureTexts(request, image: name, to: &self)
  }
}

/// Nadpis jen relaci bez nadpisu, poznámka patří k přidanému snímku.
func applyCaptureTexts(_ request: CaptureRequest?, image: String, to draft: inout Draft) {
  guard let request else { return }
  if let title = request.title, (draft.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
    draft.title = title
  }
  if let note = request.note {
    var notes = draft.imageNotes ?? [:]
    notes[image] = note
    draft.imageNotes = notes
  }
}

/// Hláška bez blokování volajícího (alert je modální).
func notifyLater(_ message: String) { DispatchQueue.main.async { showError(message) } }

/// Neuložené relace z „hned uložit“; mimo dočasné soubory, aby je systém nesmazal.
let unsavedQuickRoot = draftRoot.deletingLastPathComponent().appendingPathComponent("Unsaved", isDirectory: true)

extension AppDelegate {
  /// Složka z akce Zkratek, jen s místním adresářem.
  func requestedTopic(_ request: CaptureRequest?) -> Topic? {
    request?.folderID.flatMap { id in Topics.all.first { $0.id == id && !Topics.hasNoLocalDirectory($0) } }
  }
  /// Složka samostatné relace: zvolená, jinak výchozí; zmizelá zvolená složka je chyba, ne tichá záměna.
  /// Chybějící adresář se odmítne hned, stejně jako při uložení (snímek i záznam se pak vůbec nespustí).
  func quickTopic(_ request: CaptureRequest?) throws -> Topic {
    let topic: Topic
    if request?.folderID == nil {
      topic = Topics.initialTopic
    } else {
      guard let requested = requestedTopic(request) else {
        throw CloudFailure(L("Složka už neexistuje nebo nemá místní adresář."))
      }
      topic = requested
    }
    if FolderDialogs.isMissing(topic) { throw CloudFailure(LF("Místní adresář složky %@ chybí.", topic.displayName)) }
    return topic
  }
  /// Neuložená samostatná relace se neztratí a nepřimíchá se do konceptu.
  /// Bez konceptu se otevře v okně (trvalou kopií je záloha konceptu), jinak jde i s draft.json do „Unsaved“.
  func keepUnsavedQuickSession(_ draft: Draft, root: URL, error: Error) {
    var draft = draft
    let parked =
      (try? readDraft(draftRoot)).map { !$0.images.isEmpty || !$0.comment.isEmpty || !($0.title ?? "").isEmpty }
      ?? false
    let message = L("Uložení se nepodařilo: ") + error.localizedDescription
    if composer == nil && !parked {
      // Zmizelá nebo nepoužitelná složka se nenabídne znovu; uživatel cíl potvrdí v okně.
      if let live = draft.topic.flatMap({ saved in
        Topics.all.first { $0.id == saved.id && !Topics.hasNoLocalDirectory($0) && !FolderDialogs.isMissing($0) }
      }) {
        draft.topic = live
      } else {
        draft.topic = Topics.initialTopic
        stripContexts(&draft, root: root)
      }
      autosave(draft, root: root)
      // Ukončení appky pak relaci odloží jako koncept (applicationShouldTerminate čte session).
      session = root
      present(draft, root: root, baseline: Draft(images: [], comment: ""))
      // Asynchronně: zkratka dostane chybu hned, nečeká na zavření alertu.
      notifyLater(message + L("\nOkno zůstává otevřené, můžeš to zkusit znovu."))
      return
    }
    let target = unsavedQuickRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
      try fm.createDirectory(at: unsavedQuickRoot, withIntermediateDirectories: true)
      try fm.moveItem(at: root, to: target)
      try stage(draft, root: target)
      notifyLater(message + "\n" + LF("Snímky zůstaly ve složce %@.", target.path))
      NSWorkspace.shared.activateFileViewerSelecting([target])
    } catch let keep {
      // Trvalá kopie selhala: soubory jsou jen v dočasné složce, kterou systém může smazat.
      let kept = fm.fileExists(atPath: target.path) ? target : root
      notifyLater(
        message + "\n"
          + LF(
            "Snímky se nepodařilo bezpečně odložit (%@). Zkopíruj si je ze složky %@.", keep.localizedDescription,
            kept.path))
      NSWorkspace.shared.activateFileViewerSelecting([kept])
    }
  }
  /// Kontext z prohlížeče se sbíral podle pravidel původní složky; při změně cíle se zahodí.
  func stripContexts(_ draft: inout Draft, root: URL) {
    for image in draft.images {
      for file in contextSidecars(root.appendingPathComponent(image)) { try? fm.removeItem(at: file) }
    }
    draft.contexts = nil
  }
  /// Pracovní adresář samostatné relace pro „hned uložit“; koncept v draftRoot se nepoužije.
  func quickSessionRoot() throws -> URL {
    let root = fm.temporaryDirectory.appendingPathComponent(
      "ScreenshotNote-Quick-" + UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }
  /// Uloží novou relaci bez dialogu stejnou cestou jako tlačítko Uložit; dotazy dialogu nahradí chybou.
  func saveNewSession(_ draft: Draft, root: URL) throws {
    var draft = draft
    guard let saved = draft.topic, let live = Topics.all.first(where: { $0.id == saved.id }) else {
      throw CloudFailure(L("Složka už neexistuje nebo nemá místní adresář."))
    }
    if FolderDialogs.isMissing(live) { throw CloudFailure(LF("Místní adresář složky %@ chybí.", live.displayName)) }
    if Topics.hasNoLocalDirectory(live) { throw CloudFailure(L("Složka už neexistuje nebo nemá místní adresář.")) }
    draft.topic = live
    // Stejně jako okno: zapamatovaná podsložka složky, pokud pořád existuje.
    let supported = live.cloudFolderID != nil ? live.subfolders != nil : live.savesLocally
    if draft.subfolder == nil, supported, let key = LastSubfolder.get(live),
      subfolderChoices(live).contains(where: { $0.key == key })
    {
      draft.subfolder = key
    }
    let upload = live.savesToCloud == true
    let cloudOnly = upload && (live.cloudFolderID != nil || live.savesLocally == false)
    if upload { try CloudLibrary.shared.requireAccount() }
    let id = draft.sessionID.flatMap(UUID.init(uuidString:)) ?? UUID()
    if cloudOnly {
      try CloudLibrary.shared.enqueue(draft, root: root, sessionID: id)
    } else {
      try finishSession(draft, root: root)
    }
    if upload {
      do { if !cloudOnly { try CloudLibrary.shared.enqueue(draft, root: root, sessionID: id) } } catch {
        notifyRemote(
          L("Poznámka je uložená lokálně. Cloudovou kopii se nepodařilo připravit.") + " " + error.localizedDescription)
      }
      let folder = live.cloudFolderID
      Task { @MainActor in
        await CloudLibrary.shared.sync()
        await CloudFolders.shared.refresh(
          CloudLibrary.shared.connection,
          folders: folder.flatMap { f in CloudLibrary.shared.takeChangedFolders().map { $0.union([f]) } })
      }
    }
  }
  /// Odložené neuložené relace, nejnovější první; složka bez čitelného draft.json nebo bez snímků se přeskočí.
  func unsavedQuickSessions() -> [(root: URL, draft: Draft, modified: Date)] {
    let dirs =
      (try? fm.contentsOfDirectory(
        at: unsavedQuickRoot, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]))
      ?? []
    return dirs.compactMap { dir in
      guard let draft = try? readDraft(dir), !draft.images.isEmpty else { return nil }
      return (
        dir, draft,
        (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
      )
    }.sorted { $0.modified > $1.modified }
  }
  /// Menu „Neuložené relace“: vybraná relace se otevře v okně, jen když jiný koncept není (appka má jedno místo pro koncept).
  @objc func openUnsaved() {
    let list = unsavedQuickSessions()
    guard !list.isEmpty else { return }
    let parked =
      (try? readDraft(draftRoot)).map { !$0.images.isEmpty || !$0.comment.isEmpty || !($0.title ?? "").isEmpty }
      ?? false
    guard composer == nil, !parked, !isBusy else {
      showError(L("Nejdřív ulož nebo zahoď rozpracovanou poznámku."))
      return
    }
    let rows = list.map { item in
      SessionChoice(
        title: (item.draft.title ?? "").isEmpty ? L("Bez názvu") : item.draft.title!,
        detail: DateFormatter.localizedString(from: item.modified, dateStyle: .medium, timeStyle: .short)
          + (item.draft.topic.map { " · " + $0.displayName } ?? ""),
        images: item.draft.images.map { item.root.appendingPathComponent($0) })
    }
    browsingSavedSessions = true
    let index = SessionChoiceDialog().run(title: L("Neuložené relace"), choices: rows)
    browsingSavedSessions = false
    guard let index else { return }
    presentUnsaved(list[index].draft, root: list[index].root)
  }
  /// Otevře odloženou relaci v okně; snímky z iPhonu se spojí s aktuální verzí cílové relace.
  func presentUnsaved(_ draft: Draft, root: URL) {
    if offerTrashedRestore(draft, root: root) { return }
    var draft = draft
    draft.replacing = nil
    if draft.appendTo != nil {
      do { draft = try materializeRemote(draft, root: root) } catch {
        // Snímky se nezaseknou: jdou otevřít jako nová relace, nebo počkají.
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("Cílovou relaci teď nejde otevřít.")
        alert.informativeText =
          error.localizedDescription + "\n\n"
          + L(
            "Snímky z iPhonu můžeš otevřít jako novou relaci, nebo počkat a zkusit to později z menu Neuložené relace.")
        alert.addButton(withTitle: L("Otevřít jako novou relaci"))
        alert.addButton(withTitle: L("Počkat"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        draft.appendTo = nil
      }
    }
    // Aktuální podoba složky (adresář se mohl změnit); zmizelá složka se nahradí výchozí.
    if let live = draft.topic.flatMap({ saved in
      Topics.all.first { $0.id == saved.id && !Topics.hasNoLocalDirectory($0) && !FolderDialogs.isMissing($0) }
    }) {
      draft.topic = live
    } else {
      draft.topic = Topics.initialTopic
      stripContexts(&draft, root: root)
    }
    // Okno pracuje přímo ve složce relace; uložení nebo zrušení ji smaže. Po pádu zůstane i v seznamu (raději dvakrát než vůbec).
    autosave(draft, root: root)
    session = root
    present(draft, root: root, baseline: Draft(images: [], comment: ""))
  }
}
