import AppKit

/// Screenshot or video parameters from a Shortcuts action; the menu and keyboard shortcuts do not use them.
public struct CaptureRequest: Equatable {
  public var folderID: String?
  public var title: String?
  public var note: String?
  /// A new standalone session saved without the dialog; the draft in progress stays unchanged.
  public var saveNow: Bool
  public init(folderID: String? = nil, title: String? = nil, note: String? = nil, saveNow: Bool = false) {
    self.folderID = folderID
    self.title = Self.text(title)
    self.note = Self.text(note)
    self.saveNow = saveNow
  }
  /// Shared by Shortcuts and the CLI; counted after trimming, longer texts are refused, not cut.
  public static let titleLimit = 200
  public static let noteLimit = 4000
  public var withinLimits: Bool { (title?.count ?? 0) <= Self.titleLimit && (note?.count ?? 0) <= Self.noteLimit }
  private static func text(_ value: String?) -> String? {
    value.flatMap {
      let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }
  }
}

/// A screenshot that does not belong in the draft: duplicate, name with a slash, or a file outside the draft directory.
struct ShotRejected: LocalizedError {
  var errorDescription: String? { L("capture.quick.screenshotCouldntAddedSession") }
}
extension Draft {
  /// The only place where a screenshot or recording enters a draft: the note window, delivery without a window, and an iPhone
  /// screenshot into a parked draft (RemoteSessions.moveRemote).
  /// Browser context is written as <name>.context.json; the title and note come from the Shortcuts action.
  mutating func appendShot(_ name: String, root: URL, context: Bool, request: CaptureRequest?) throws {
    // Only a regular file directly in the draft directory (attributesOfItem does not follow symlinks).
    guard !name.isEmpty, !images.contains(name), !name.contains("/"), name != ".", name != "..",
      (try? fm.attributesOfItem(atPath: root.appendingPathComponent(name).path))?[.type] as? FileAttributeType
        == .typeRegular
    else { throw ShotRejected() }
    images.append(name)
    if context { contexts = (contexts ?? [:]).merging([name: name + ".context.json"]) { $1 } }
    applyCaptureTexts(request, image: name, to: &self)
  }
}

/// The title only for a session without one; the note belongs to the added screenshot.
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

/// Message without blocking the caller (the alert is modal).
func notifyLater(_ message: String) { DispatchQueue.main.async { showError(message) } }

/// Unsaved sessions from "save now"; outside temporary files so the system does not delete them.
let unsavedQuickRoot = draftRoot.deletingLastPathComponent().appendingPathComponent("Unsaved", isDirectory: true)

/// Recordings until a note has them; also outside temporary files, for `recoverRecordings` after a crash.
let recordingsRoot = draftRoot.deletingLastPathComponent().appendingPathComponent("Recordings", isDirectory: true)
/// A recording that did not get into a note: the user is told why and gets the file.
func showKeptRecording(_ video: URL, _ error: Error) {
  NSWorkspace.shared.activateFileViewerSelecting([video])
  showError(LF("capture.recording.keptAsFile", error.localizedDescription, video.path))
}

extension AppDelegate {
  /// Folder from the Shortcuts action, only one with a local directory.
  func requestedTopic(_ request: CaptureRequest?) -> Topic? {
    request?.folderID.flatMap { id in Topics.all.first { $0.id == id && !Topics.hasNoLocalDirectory($0) } }
  }
  /// Folder of a standalone session: the chosen one, otherwise the default; a chosen folder that vanished is an error, not a silent swap.
  /// A missing directory is rejected right away, as on save (the screenshot or recording then does not start at all).
  func quickTopic(_ request: CaptureRequest?) throws -> Topic {
    let topic: Topic
    if request?.folderID == nil {
      topic = Topics.initialTopic
    } else {
      guard let requested = requestedTopic(request) else {
        throw CloudFailure(L("common.folderNoLongerExists"))
      }
      topic = requested
    }
    if FolderDialogs.isMissing(topic) {
      throw CloudFailure(LF("common.localDirectoryFolderMissing", topic.displayName))
    }
    return topic
  }
  /// An unsaved standalone session is not lost and is not mixed into the draft.
  /// Without a draft it opens in the window (the draft backup is the permanent copy), otherwise it goes with draft.json to "Unsaved".
  /// False = the files are only in a temporary folder.
  func keepUnsavedQuickSession(
    _ draft: Draft, root: URL, error: Error, into unsaved: URL = unsavedQuickRoot,
    shown: (String, URL) -> Void = {
      notifyLater($0)
      NSWorkspace.shared.activateFileViewerSelecting([$1])
    }
  ) -> Bool {
    var draft = draft
    let parked =
      (try? readDraft(draftRoot)).map { !$0.images.isEmpty || !$0.comment.isEmpty || !($0.title ?? "").isEmpty }
      ?? false
    let message = L("capture.unableSave") + error.localizedDescription
    // Another capture or recording may have started while the text was being read; no window covers it.
    if composer == nil && !parked && !isBusy {
      // A vanished or unusable folder is not offered again; the user confirms the target in the window.
      if let live = draft.topic.flatMap({ saved in
        Topics.all.first { $0.id == saved.id && !Topics.hasNoLocalDirectory($0) && !FolderDialogs.isMissing($0) }
      }) {
        draft.topic = live
      } else {
        draft.topic = Topics.initialTopic
        stripContexts(&draft, root: root)
      }
      let stored = autosave(draft, root: root)
      // Quitting the app then parks the session as a draft (applicationShouldTerminate reads session).
      session = root
      present(draft, root: root, baseline: Draft(images: [], comment: ""))
      // Asynchronous: the shortcut gets the error right away, without waiting for the alert to close.
      notifyLater(message + L("capture.windowStayOpenTry"))
      return stored
    }
    let target = unsaved.appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
      try fm.createDirectory(at: unsaved, withIntermediateDirectories: true)
      try fm.moveItem(at: root, to: target)
      try stage(draft, root: target)
      shown(message + "\n" + LF("capture.quick.screenshotsStayedFolder", target.path), target)
      return true
    } catch let keep {
      // The permanent copy failed: the files are only in a temporary folder the system may delete.
      let kept = fm.fileExists(atPath: target.path) ? target : root
      shown(
        message + "\n" + LF("capture.quick.screenshotsNotSetAside", keep.localizedDescription, kept.path), kept)
      return false
    }
  }
  /// Browser context was collected under the original folder's rules; it is dropped when the target changes. The Mac part of
  /// a recording stays, its rules apply when the note is saved.
  /// shortcut: not with Element annotations, a context lets their selectors and names out; keep it once that asks for a browser part.
  func stripContexts(_ draft: inout Draft, root: URL) {
    for image in draft.images {
      let file = root.appendingPathComponent(image)
      let sides = contextSidecars(file)
      let keeps =
        draft.contexts?[image] != nil && fm.fileExists(atPath: videoSidecars(file)[0].path)
        && captionPageData(file).isEmpty
      let mac = keeps ? (try? Data(contentsOf: sides[0])).flatMap(macOnlyContext) : nil
      for file in sides { try? fm.removeItem(at: file) }
      if let mac, fm.createFile(atPath: sides[0].path, contents: mac, attributes: [.posixPermissions: 0o600]) {
        continue
      }
      draft.contexts?[image] = nil
    }
    if draft.contexts?.isEmpty == true { draft.contexts = nil }
  }
  /// Starts reading the text of a "save now" screenshot; the returned function runs the save once it is read, after `limit`
  /// at the latest or before quitting. The app is free meanwhile.
  func quickSave(afterTextOf image: URL, limit: TimeInterval = 5, reader: ImageText = .shared) -> (
    @escaping () -> Void
  ) -> Void {
    var read = false
    reader.prepare([image], limit: limit) {
      read = true
      self.waitingQuickSaves.removeValue(forKey: image)?()
    }
    return { save in if read { save() } else { self.waitingQuickSaves[image] = save } }
  }
  /// Working directory of a standalone session for "save now"; the draft in draftRoot is not used.
  func quickSessionRoot() throws -> URL {
    let root = fm.temporaryDirectory.appendingPathComponent(
      "ScreenshotNote-Quick-" + UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }
  /// Saves a new session without the dialog the same way as the Save button; dialog questions become an error.
  func saveNewSession(_ draft: Draft, root: URL) throws {
    var draft = draft
    guard let saved = draft.topic, let live = Topics.all.first(where: { $0.id == saved.id }) else {
      throw CloudFailure(L("common.folderNoLongerExists"))
    }
    if FolderDialogs.isMissing(live) { throw CloudFailure(LF("common.localDirectoryFolderMissing", live.displayName)) }
    if Topics.hasNoLocalDirectory(live) { throw CloudFailure(L("common.folderNoLongerExists")) }
    draft.topic = live
    // Same as the window: the folder's remembered subfolder, if it still exists.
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
          L("capture.noteSavedLocallyCloud") + " " + error.localizedDescription)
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
  /// "Keep for later", quitting and crash recovery all end in Unsaved sessions; the draft slot stays empty,
  /// so the next screenshot starts a new session and Open session shows the session list.
  func parkDraftInUnsaved(from storage: URL = draftRoot, into unsaved: URL = unsavedQuickRoot) throws {
    let draft = try readDraft(storage)
    guard !draft.images.isEmpty || !draft.comment.isEmpty || !(draft.title ?? "").isEmpty else { return }
    try fm.createDirectory(at: unsaved, withIntermediateDirectories: true)
    try fm.moveItem(at: storage, to: unsaved.appendingPathComponent(UUID().uuidString, isDirectory: true))
  }
  /// Parked unsaved sessions, newest first; a folder without a readable draft.json or without content is skipped.
  func unsavedQuickSessions(in unsaved: URL = unsavedQuickRoot) -> [(root: URL, draft: Draft, modified: Date)] {
    let dirs =
      (try? fm.contentsOfDirectory(
        at: unsaved, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]))
      ?? []
    return dirs.compactMap { dir in
      guard let draft = try? readDraft(dir),
        !draft.images.isEmpty || !draft.comment.isEmpty || !(draft.title ?? "").isEmpty
      else { return nil }
      return (
        dir, draft,
        (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
      )
    }.sorted { $0.modified > $1.modified }
  }
  /// "Unsaved sessions" menu: the chosen session opens in the window only when there is no other draft (the app has one draft slot).
  /// Sessions can be deleted (moved to the Trash) from the list even while a draft is open.
  @objc func openUnsaved() {
    let list = unsavedQuickSessions()
    guard !list.isEmpty else { return }
    guard !isBusy else {
      showError(L("capture.quick.saveDiscardCurrentDraft"))
      return
    }
    let rows = list.map { item in
      SessionChoice(
        title: (item.draft.title ?? "").isEmpty ? L("common.untitled") : item.draft.title!,
        detail: DateFormatter.localizedString(from: item.modified, dateStyle: .medium, timeStyle: .short)
          + (item.draft.topic.map { " · " + $0.displayName } ?? ""),
        images: item.draft.images.map { item.root.appendingPathComponent($0) },
        search: [
          item.draft.title ?? "", item.draft.comment,
          item.draft.images.compactMap { item.draft.imageNotes?[$0] }.joined(separator: "\n"),
          item.draft.images.map { annotationNotes(item.root.appendingPathComponent($0)) }.joined(separator: "\n"),
        ])
    }
    let dialog = SessionChoiceDialog()
    dialog.deletable = true
    browsingSavedSessions = true
    let index = dialog.run(title: L("capture.quick.unsavedSessions"), choices: rows)
    browsingSavedSessions = false
    if let deletion = dialog.deletion {
      if deleteUnsaved(deletion, in: list.map(\.root)) { openUnsaved() }
      return
    }
    guard let index else { return }
    let parked =
      (try? readDraft(draftRoot)).map { !$0.images.isEmpty || !$0.comment.isEmpty || !($0.title ?? "").isEmpty }
      ?? false
    guard composer == nil, !parked else {
      showError(L("capture.quick.saveDiscardCurrentDraft"))
      return
    }
    presentUnsaved(list[index].draft, root: list[index].root)
  }
  /// Moves parked sessions to the Trash (recoverable there); "delete all" asks first. false = cancelled or failed.
  func deleteUnsaved(_ deletion: SessionChoiceDialog.Deletion, in roots: [URL]) -> Bool {
    let targets: [URL]
    switch deletion {
    case .one(let i): targets = [roots[i]]
    case .all:
      guard
        ask(
          L("capture.quick.deleteAllUnsavedConfirm"), L("capture.quick.deleteUnsavedTrashInfo"),
          buttons: [L("common.deleteAll"), L("common.cancel")]) == 0
      else { return true }
      targets = roots
    }
    do { try targets.forEach { try fm.trashItem(at: $0, resultingItemURL: nil) } } catch {
      showError(error.localizedDescription)
      return false
    }
    return true
  }
  /// Opens a parked session in the window; iPhone screenshots are merged with the current version of the target session.
  func presentUnsaved(_ draft: Draft, root: URL) {
    if offerTrashedRestore(draft, root: root) { return }
    var draft = draft
    draft.replacing = nil
    if draft.appendTo != nil {
      do { draft = try materializeRemote(draft, root: root) } catch {
        // The screenshots don't get stuck: they can be opened as a new session, or wait.
        NSApp.activate(ignoringOtherApps: true)
        let open = ask(
          L("capture.quick.targetSessionCannotOpened"),
          error.localizedDescription + "\n\n"
            + L(
              "capture.quick.openIphoneShotsNew"
            ),
          buttons: [L("capture.quick.openNewSession"), L("capture.quick.wait")])
        guard open == 0 else { return }
        draft.appendTo = nil
      }
    }
    // Current state of the folder (its directory may have changed); a vanished folder is replaced by the default.
    if let live = draft.topic.flatMap({ saved in
      Topics.all.first { $0.id == saved.id && !Topics.hasNoLocalDirectory($0) && !FolderDialogs.isMissing($0) }
    }) {
      draft.topic = live
    } else {
      draft.topic = Topics.initialTopic
      stripContexts(&draft, root: root)
    }
    // The window works directly in the session folder; saving or cancelling deletes it. After a crash it stays in the list too (better twice than never).
    autosave(draft, root: root)
    session = root
    present(draft, root: root, baseline: Draft(images: [], comment: ""))
  }
}
