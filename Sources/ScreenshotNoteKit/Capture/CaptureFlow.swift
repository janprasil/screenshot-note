import AppKit
import CoreGraphics

extension AppDelegate {
  /// Recording shortcut: opens the recording setup; during setup, countdown or recording it stops it.
  func toggleRecording() { if recording.state != .idle { recording.stop() } else { startRecording() } }
  /// immediate skips the recording setup and uses the remembered choice (Shortcuts action).
  func startRecording(
    request: CaptureRequest? = nil, maxDuration: TimeInterval? = nil, immediate: Bool = false,
    started: ((RecordingController.StartOutcome) -> Void)? = nil
  ) {
    guard !capturing, !browsingSavedSessions, recording.state == .idle, !deliveringRecording else { return }
    // "Save now" checks the chosen folder right away, like a screenshot; again on delivery (it may have vanished meanwhile).
    if request?.saveNow == true {
      do { _ = try quickTopic(request) } catch {
        started?(.failed)
        notifyLater(L("capture.unableSave") + error.localizedDescription)
        return
      }
    }
    if request?.saveNow != true { composer?.collapseCompact() }
    let browser = browserCaptureWindow()
    recordingBrowser = browser?.target
    recordingRequest = request
    recordingMac = [:]
    recording.onTarget = { [weak self] area, region in
      if GlobalContext.collected?.includeApp == true {
        self?.recordingMac = MacContext.current(area: area, region: region)
      }
      self?.recordingPages = PendingCaptureContext.startPages(policy: GlobalContext.collected, target: browser?.target)
    }
    // An extension in "only during a session" mode starts recording when the recording starts; the end is handled by updateRecordingState and recordingFinished.
    browserSessionStarting = true
    // Element track (ADR 0007) once the target is chosen, before the countdown.
    recording.startElementTrack = { target in
      VideoElementRecording.start(policy: GlobalContext.collected, browser: browser, target: target)
    }
    recording.makesCloudVersion = { [weak self] in self?.recordingFolder(request)?.cloudFolderID != nil }
    bestEffort("recordings folder") { try fm.createDirectory(at: recordingsRoot, withIntermediateDirectories: true) }
    recording.start(
      output: recordingsRoot.appendingPathComponent(UUID().uuidString + ".mp4"),
      maxDuration: maxDuration, immediate: immediate, started: started)
  }
  /// Session ID for the extension; the app has only one draft in progress.
  static let browserSession = "draft"
  /// Session for the extension's "only during a session" mode: an open note window, or a capture or recording into it.
  /// Saving, discarding and parking close the window and end the session.
  /// The end is sent with a delay: the hand-over between states (screenshot → window, recording → delivery) must not break the session,
  /// otherwise the extension would delete what it recorded.
  func syncBrowserSession() {
    let open = browserSessionStarting || composer != nil || capturing || deliveringRecording || recording.state != .idle
    browserSessionEnd?.cancel()
    browserSessionEnd = nil
    if open {
      BrowserBridge.shared.setSession(Self.browserSession, open: true)
      return
    }
    let end = DispatchWorkItem { BrowserBridge.shared.setSession(Self.browserSession, open: false) }
    browserSessionEnd = end
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.browserSessionGrace, execute: end)
  }
  static let browserSessionGrace: TimeInterval = 2
  func updateRecordingState() {
    let active = recording.state != .idle
    // The recording state keeps the session open by itself.
    if active { browserSessionStarting = false } else { syncBrowserSession() }
    // Esc stops selection, countdown and recording even when another app is frontmost.
    hotkeys.setEscape(recording.state.stopsOnEscape)
    composer?.setRecordingState(recording.state)
    stopEntry?.isHidden = !active
    recordEntry?.isEnabled = !active
    if recording.state == .recording {
      let seconds = Int(recording.elapsed)
      stopEntry?.title = LF("capture.stopRecording", videoDuration(seconds * 1000))
    } else {
      stopEntry?.title = L("common.stopRecording")
    }
    let symbol = recording.state == .recording ? "record.circle.fill" : active ? "timer" : "camera.viewfinder"
    // During recording a colored icon (red circle, white dot): the menu bar ignores the template tint on a dark background.
    if recording.state == .recording,
      let image = NSImage(systemSymbolName: symbol, accessibilityDescription: L("common.stopRecording"))?
        .withSymbolConfiguration(
          NSImage.SymbolConfiguration(pointSize: 15, weight: .regular).applying(
            NSImage.SymbolConfiguration(paletteColors: [.white, .systemRed])))
    {
      image.isTemplate = false
      item.button?.image = image
    } else {
      item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Screenshot Note")
    }
    item.button?.contentTintColor = nil
    // During setup, countdown and recording a click on the icon stops right away (no menu, from which a screenshot could be started).
    if let statusMenu {
      item.menu = active ? nil : statusMenu
      item.button?.target = active ? self : nil
      item.button?.action = active ? #selector(stopRecording) : nil
      item.button?.toolTip = active ? L("common.stopRecording") : nil
    }
  }
  /// Folder a finished recording goes to: the open window's, the stored draft's, or the Shortcuts action's.
  func recordingFolder(_ request: CaptureRequest?) -> Topic? {
    let quick = request?.saveNow == true
    var stored = quick ? nil : try? readDraft(draftRoot)
    if !quick, composer == nil, var draft = stored {
      applyRequestedTopic(request?.folderID, to: &draft)
      stored = draft
    }
    // Without a stored draft (also with "save now") a new session is created, and its folder also comes from the Shortcuts action.
    let topic =
      quick
      ? try? quickTopic(request)
      : recordingSessionTopic(
        composer: composer?.draft.topic, hasComposer: composer != nil, stored: stored?.topic,
        requested: requestedTopic(request), initial: Topics.initialTopic)
    return topic.flatMap { saved in Topics.all.first { $0.id == saved.id } }
  }
  /// Finished recording: waits for the element track when one runs (`VideoElementRecording.finish`), then delivers the video.
  func recordingFinished(_ result: Result<RecordingResult, Error>?) {
    let track = recording.elementTrack
    recording.elementTrack = nil
    guard let track, case .success(var recorded)? = result else {
      track?.cancel()
      deliverRecording(result)
      return
    }
    // Delivery in progress: keeps the extension's session open and blocks another capture meanwhile.
    deliveringRecording = true
    track.finish(recorded) { elements in
      recorded.elements = elements
      let found = recorded
      // A long track takes a while to read.
      DispatchQueue.global(qos: .userInitiated).async {
        let steps = found.steps.resolved(elements)
        DispatchQueue.main.async {
          var recorded = found
          recorded.steps = steps
          self.deliveringRecording = false
          self.deliverRecording(.success(recorded))
        }
      }
    }
  }
  /// The poster as the item's image, video, frames and element track next to it, browser context for the whole duration.
  /// `kept`: the recording could not be added to a note; the user is told where it is.
  func deliverRecording(
    _ result: Result<RecordingResult, Error>?, storage: URL = draftRoot, recordings: URL = recordingsRoot,
    kept: @escaping (_ video: URL, _ error: Error) -> Void = showKeptRecording
  ) {
    // Even a recording that never started (missing permission) ends the session; delivery holds it via deliveringRecording.
    defer { browserSessionStarting = false }
    // Without the request below (cancelled, failed) the extension drops the pages.
    var pages = recordingPages
    recordingPages = nil
    defer { if let pages { BrowserBridge.shared.stopPages(pages) } }
    guard let result else {
      composer?.expandCompact()
      return recordingDelivered()
    }
    let recorded: RecordingResult
    switch result {
    case .failure(let error):
      composer?.expandCompact()
      showError(error.localizedDescription)
      return recordingDelivered()
    case .success(let value): recorded = value
    }
    // The recording waits here until its note has it; the target is checked again on delivery.
    let holding = recordings.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let poster = holding.appendingPathComponent(UUID().uuidString + ".png")
    do {
      try fm.createDirectory(at: holding, withIntermediateDirectories: true)
      try storeRecording(recorded, poster: poster)
    } catch {
      composer?.expandCompact()
      // Without a poster or metadata (full disk) there is no item, but the video is never deleted: the user gets the file.
      guard
        let video = [videoSidecars(poster)[0], recorded.video].first(where: { fm.fileExists(atPath: $0.path) })
      else {
        showError(error.localizedDescription)
        return recordingDelivered()
      }
      kept(video, error)
      return recordingDelivered()
    }
    // After the delivery, so that the message does not hold it up.
    if let failure = recorded.failure {
      DispatchQueue.main.async { showError(LF("capture.recording.endedEarly", failure.localizedDescription)) }
    }
    let request = recordingRequest
    recordingRequest = nil
    let quick = request?.saveNow == true
    let window = recorded.durationMs + (recording.countdownSeconds + 5) * 1000
    let browser = recordingBrowser
    recordingBrowser = nil
    let seen = pages.flatMap { id in
      recorded.startedAt.map {
        PageRecordingRequest(
          id: id, startedAtMs: Int64(($0.timeIntervalSince1970 * 1000).rounded()), durationMs: recorded.durationMs)
      }
    }
    let context = PendingCaptureContext.start(
      policy: GlobalContext.collected, windowMs: window, pages: seen, target: { browser })
    // The request ends the recording of the pages.
    if context != nil, seen != nil { pages = nil }
    // The draft keeps everything: `outgoingContext` and `restrictContextFile` leave out what the folder the note is saved to
    // does not take.
    let app = recordingMac
    var mac = app
    mac["steps"] = macSteps(recorded.steps, names: GlobalContext.policy.includeTargetNames)
    recordingMac = [:]
    // Right away, so that a recording whose delivery fails has it on the next launch.
    if let files = CaptureContextFiles.combining(nil, mac: mac, text: false) {
      bestEffort("recording context write") { try files.write(besides: poster) }
    }
    deliveringRecording = true
    let deliver = { (files: CaptureContextFiles?) in
      self.deliveringRecording = false
      defer { self.recordingDelivered() }
      do {
        let active = quick ? nil : self.composer
        var draft: Draft
        let root: URL
        if let active {
          active.snapshotFields()
          if let topic = self.requestedTopic(request) { active.useRequestedTopic(topic) }
          draft = active.draft
          root = active.root
        }
        // A chosen folder that vanished does not silently change the target: the session ends among the unsaved ones.
        else if quick {
          root = try self.quickSessionRoot()
          draft = Draft(images: [], comment: "", topic: try? self.quickTopic(request))
        } else {
          let copy = try self.workingCopy(from: storage)
          draft = copy.0
          root = copy.1
          self.applyRequestedTopic(request?.folderID, to: &draft)
        }
        // Pages come with the browser bundle. They also change outside the recorded area and in a recording of a window.
        if let pages = files?.pageSteps, !pages.isEmpty, GlobalContext.policy.includeSteps {
          mac["steps"] = macSteps(
            (recorded.steps + pages).sorted { $0.t < $1.t }, names: GlobalContext.policy.includeTargetNames)
        }
        let attached =
          CaptureContextFiles.combining(files, mac: mac, text: false).flatMap {
            // A full browser bundle is worth more than the steps.
            $0.context.count <= maxContextBytes
              ? $0 : CaptureContextFiles.combining(files, mac: app, text: false)
          }.map { files in
            bestEffort("recording context write") { try files.write(besides: poster) }
          } ?? false
        let target = root.appendingPathComponent(poster.lastPathComponent)
        // A copy (on APFS without extra space): until the note has the recording, nothing leaves holding.
        do {
          for (source, side) in zip(
            [poster] + contextSidecars(poster) + videoSidecars(poster),
            [target] + contextSidecars(target) + videoSidecars(target))
          where fm.fileExists(atPath: source.path) { try fm.copyItem(at: source, to: side) }
        } catch {
          removeAnnotatedImage(target)
          if active == nil { try? fm.removeItem(at: root) }
          throw error
        }
        var rejected: Error?
        let stored: Bool
        if let active {
          let added: Bool
          (added, stored) = self.appendToComposer(active, target, root: root, attached: attached, request: request)
          active.expandCompact()
          if added { active.window.makeKeyAndOrderFront(nil) } else { rejected = ShotRejected() }
        } else {
          stored =
            self.deliverCapture(
              target.lastPathComponent, draft: draft, root: root, attached: attached, request: request, quick: quick,
              rejected: { rejected = $0 }
            ).stored
        }
        if let rejected { throw rejected }
        // Without a backup the note is only in a temporary folder; the recording stays for the next launch.
        if stored { try? fm.removeItem(at: holding) }
      } catch {
        if !quick { self.composer?.expandCompact() }
        kept(videoSidecars(poster)[0], error)
      }
    }
    if let context {
      context.wait(upTo: PendingCaptureContext.patience(pages: seen != nil), deliver)
    } else {
      deliver(nil)
    }
  }
  /// Recordings of the last run left by a crash or a failed delivery become unsaved notes. Called on launch, before a new
  /// recording can start. One that cannot be played goes to the Trash; after another error it stays for the next launch.
  /// Only files under the names the app gives are taken: Finder may have shown the folder to the user, who put others there.
  func recoverRecordings(
    from folder: URL = recordingsRoot, into unsaved: URL = unsavedQuickRoot,
    recycle: (URL) throws -> Void = { try fm.trashItem(at: $0, resultingItemURL: nil) }
  ) -> (notes: Int, unreadable: Int, failed: Int) {
    var result = (notes: 0, unreadable: 0, failed: 0)
    func files(_ directory: URL) -> [URL] {
      (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
    }
    func named(_ file: URL) -> Bool { UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil }
    // Playable versions in order of preference and all files of each recording.
    var left: [(videos: [URL], parts: [URL])] = []
    for entry in files(folder) {
      let base = entry.deletingPathExtension()
      if entry.pathExtension.isEmpty, named(entry) {
        for video in files(entry) where video.pathExtension == "mp4" {
          let poster = video.deletingPathExtension()
          guard poster.pathExtension == "png", named(poster) else { continue }
          left.append(([video], [poster] + contextSidecars(poster) + videoSidecars(poster)))
        }
      } else if entry.pathExtension == "mp4", named(entry) {
        let both = [entry, base.appendingPathExtension("cloud.mp4")]
        left.append((both, both))
      } else if entry.pathExtension == "mp4", base.pathExtension == "cloud", named(base),
        !fm.fileExists(atPath: base.deletingPathExtension().appendingPathExtension("mp4").path)
      {
        left.append(([entry], [entry]))
      }
    }
    for (videos, all) in left {
      let parts = all.filter { fm.fileExists(atPath: $0.path) }
      let root = unsaved.appendingPathComponent(UUID().uuidString, isDirectory: true)
      let image = root.appendingPathComponent(UUID().uuidString + ".png")
      let holding = videos[0].deletingLastPathComponent()
      let restored = bestEffort("recording recovery") {
        var draft = Draft(images: [image.lastPathComponent], comment: "", topic: Topics.initialTopic)
        // Only an empty holding folder goes.
        defer { if holding.path != folder.path { rmdir(holding.path) } }
        guard let video = videos.first(where: { recordingFromFile($0) != nil }) else {
          for file in parts { try recycle(file) }
          result.unreadable += 1
          return
        }
        do {
          try fm.createDirectory(at: root, withIntermediateDirectories: true)
          let poster = video.deletingPathExtension()
          if fm.fileExists(atPath: poster.path), readVideoInfo(videoSidecars(poster)[1]) != nil {
            for (source, target) in zip(
              [poster] + contextSidecars(poster) + videoSidecars(poster),
              [image] + contextSidecars(image) + videoSidecars(image))
            where fm.fileExists(atPath: source.path) { try fm.copyItem(at: source, to: target) }
            let context = contextSidecars(image)[0]
            if fm.fileExists(atPath: context.path) {
              draft.contexts = [image.lastPathComponent: context.lastPathComponent]
            }
          } else if var recorded = recordingFromFile(video) {
            recorded.video = root.appendingPathComponent("recording.mp4")
            try fm.copyItem(at: video, to: recorded.video)
            try storeRecording(recorded, poster: image)
            try VideoLayerFiles.read(poster: poster)?.write(to: videoLayer(image))
          }
          try stage(draft, root: root)
        } catch {
          try? fm.removeItem(at: root)
          throw error
        }
        result.notes += 1
        // An original that cannot be played, unlike its cloud version, may still be repaired.
        for file in parts {
          if file == videos[0], file != video { try recycle(file) } else { try fm.removeItem(at: file) }
        }
      }
      if !restored, !fm.fileExists(atPath: root.path) { result.failed += 1 }
    }
    return result
  }
  /// After each screenshot the draft is backed up outside the temporary directory; after a crash it is restored on launch.
  /// False = there is no backup of this state.
  @discardableResult func autosave(_ draft: Draft, root: URL) -> Bool {
    do {
      try persist(draft, root: root, to: draftBackup)
      return true
    } catch {
      // A damaged previous backup is replaced only by a complete new one (a full disk keeps the old one).
      let fresh = draftBackup.deletingLastPathComponent().appendingPathComponent(
        draftBackup.lastPathComponent + " " + UUID().uuidString, isDirectory: true)
      do {
        try persist(draft, root: root, to: fresh)
        try? fm.removeItem(at: draftBackup)
        try fm.moveItem(at: fresh, to: draftBackup)
        return true
      } catch {
        try? fm.removeItem(at: fresh)
        NSLog("Draft autosave failed: %@", error.localizedDescription)
        return false
      }
    }
  }
  /// Moves the backup from the last run into the note in progress; returns true when it restored something.
  @discardableResult func restoreRecoveredDraft(from recovery: URL = recoveryRoot, to storage: URL = draftRoot) throws
    -> Bool
  {
    let backup = recovery.appendingPathComponent("draft.json")
    guard fm.fileExists(atPath: backup.path) else { return false }
    // A newer stored draft wins; the older backup would overwrite it.
    func modified(_ url: URL) -> Date {
      (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }
    let saved = storage.appendingPathComponent("draft.json")
    if fm.fileExists(atPath: saved.path), modified(saved) >= modified(backup) {
      try? fm.removeItem(at: recovery)
      return false
    }
    let draft = try readDraft(recovery)
    guard !draft.images.isEmpty || !draft.comment.isEmpty || !(draft.title ?? "").isEmpty else {
      try? fm.removeItem(at: recovery)
      return false
    }
    try persist(draft, root: recovery, to: storage)
    try fm.removeItem(at: recovery)
    return true
  }
  func workingCopy(from storage: URL = draftRoot) throws -> (Draft, URL) {
    var draft = try readDraft(storage)
    // A draft in progress tied to a saved session that was deleted or moved.
    switch resolveDraftTarget(draft) {
    case .current(let resolved):
      if resolved.previous != draft.previous || resolved.topic != draft.topic {
        draft = resolved
        try stage(draft, root: draftRoot)
      }
    case .stale(let title):
      NSApp.activate(ignoringOtherApps: true)
      let keep = ask(
        LF("capture.draftSessionNoLonger", title),
        buttons: [L("capture.saveNewSession"), L("common.discard")])
      draft = try applyStaleChoice(draft, keep: keep == 0, root: draftRoot)
    }
    // A folder of a team you no longer have access to is replaced by the default.
    if let fallback = fallbackFromHiddenFolder(draft) {
      draft = fallback
      try stage(draft, root: draftRoot)
    }
    if draft.topic == nil { draft.topic = Topics.initialTopic }
    let root = fm.temporaryDirectory.appendingPathComponent("ScreenshotNote-" + UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    do {
      for image in draft.images {
        try fm.copyItem(at: draftRoot.appendingPathComponent(image), to: root.appendingPathComponent(image))
        try copyAnnotationSidecar(from: draftRoot.appendingPathComponent(image), to: root.appendingPathComponent(image))
      }
    } catch {
      try? fm.removeItem(at: root)
      throw error
    }
    session = root
    return (draft, root)
  }
  @objc func resume() {
    if let composer = composer {
      composer.reveal()
      return
    }
    guard !capturing, recording.state == .idle, !deliveringRecording else { return }
    do {
      let (draft, root) = try workingCopy()
      if !draft.images.isEmpty || !draft.comment.isEmpty || !(draft.title ?? "").isEmpty {
        present(draft, root: root)
        return
      }
      do {
        if let chosen = try chooseSavedSession(root: root) {
          present(chosen, root: root)
        } else {
          try? fm.removeItem(at: root)
          session = nil
        }
      } catch {
        try? fm.removeItem(at: root)
        session = nil
        throw error
      }
    } catch { showError(error.localizedDescription) }
  }
  func chooseSavedSession(root: URL) throws -> Draft? {
    browsingSavedSessions = true
    defer { browsingSavedSessions = false }
    var saved: [(Topic, PreviousSession)] = []
    for configuration in Topics.all where configuration.savesLocally {
      saved += try previousSessions(for: configuration).map { (configuration, $0) }
    }
    // Notes still in the upload queue have no file yet; they are listed so that a saved note never seems lost.
    let waiting = CloudLibrary.shared.waitingNotes(
      local: Set(saved.compactMap { $0.1.target.session?.lowercased() }))
    var entries = waiting.map { note in
      (
        date: note.saved, session: (Topic, PreviousSession)?.none,
        row: SessionChoice(
          title: note.title.isEmpty ? L("common.untitled") : note.title,
          detail: note.folder + (note.comment.isEmpty ? "" : " · " + note.comment), images: note.images,
          search: [note.title, note.comment, note.captions.joined(separator: "\n")], waiting: note.stateText)
      )
    }
    entries += saved.map { configuration, session in
      let assets = URL(fileURLWithPath: session.target.path).deletingLastPathComponent().appendingPathComponent(
        "assets")
      let row = SessionChoice(
        title: session.title,
        detail: configuration.displayName + " · " + session.display
          + (session.comment.isEmpty ? "" : " · " + session.comment),
        images: session.images.map { assets.appendingPathComponent($0) },
        // Saved annotation notes are part of the image captions.
        search: [
          session.title, session.comment, session.images.compactMap { session.imageNotes[$0] }.joined(separator: "\n"),
        ])
      return (date: session.modified, session: (configuration, session), row: row)
    }
    entries.sort { $0.date > $1.date }
    let rows =
      [SessionChoice(title: L("common.newSession"), detail: L("common.createNewNote"))] + entries.map(\.row)
    guard let index = SessionChoiceDialog().run(title: L("common.chooseSession"), choices: rows) else { return nil }
    if index == 0 { return Draft(images: [], comment: "", topic: Topics.initialTopic) }
    guard let (topic, session) = entries[index - 1].session else { return nil }
    return try workingDraft(from: session, topic: topic, root: root)
  }

  /// Screenshot or recording into the open note window: adds it and saves the draft; a rejected file is deleted.
  /// The caller restores the windows the way it hid them before the capture or recording (Dock, or the compact window).
  /// `stored`: the note has a copy that survives a crash.
  func appendToComposer(_ active: Composer, _ file: URL, root: URL, attached: Bool, request: CaptureRequest?)
    -> (added: Bool, stored: Bool)
  {
    guard active.appendCapturedImage(file.lastPathComponent, context: attached, request: request) else {
      removeAnnotatedImage(file)
      return (false, false)
    }
    active.snapshotFields()
    return (true, autosave(active.draft, root: root))
  }
  /// Delivers a screenshot or recording without an open note window: "save now" saves a new session, otherwise the draft opens.
  /// The quick-save target folder is checked only here, the same for screenshots and recordings. delivered false = the screenshot was not added or the session stayed among the unsaved ones; `stored` as in `appendToComposer`.
  func deliverCapture(
    _ name: String, draft before: Draft, root: URL, attached: Bool, request: CaptureRequest?, quick: Bool,
    rejected: (Error) -> Void = { notifyLater($0.localizedDescription) }
  ) -> (delivered: Bool, stored: Bool) {
    var draft = before
    do {
      try draft.appendShot(name, root: root, context: attached, request: request)
    }  // Message only after completion: the Shortcuts action must not wait for a modal alert.
    catch {
      removeAnnotatedImage(root.appendingPathComponent(name))
      if session == root { session = nil }
      try? fm.removeItem(at: root)
      rejected(error)
      return (false, false)
    }
    guard quick else {
      let stored = autosave(draft, root: root)
      present(draft, root: root, baseline: before)
      return (true, stored)
    }
    // A chosen folder that vanished does not silently change the target: the session ends among the unsaved ones.
    do {
      _ = try quickTopic(request)
      try saveNewSession(draft, root: root)
      try? fm.removeItem(at: root)
      return (true, true)
    } catch {
      return (false, keepUnsavedQuickSession(draft, root: root, error: error))
    }
  }
  /// The folder from a Shortcuts action applies only to a new empty session; one in progress keeps its own.
  func applyRequestedTopic(_ id: String?, to draft: inout Draft) {
    guard let id, draft.images.isEmpty, draft.comment.isEmpty, (draft.title ?? "").isEmpty, draft.previous == nil,
      let chosen = Topics.all.first(where: { $0.id == id }), !Topics.hasNoLocalDirectory(chosen)
    else { return }
    draft.topic = chosen
  }
  /// request (Shortcuts action): folder only for a new empty session, title and note, optionally a standalone session saved right away.
  func capture(
    full: Bool, fromComposer: Bool = false, request: CaptureRequest? = nil,
    completion: ((CaptureOutcome) -> Void)? = nil
  ) {
    // Every branch below ends with exactly one finish; the Shortcuts action waits for it.
    let quick = request?.saveNow == true
    // The open note window hides even for "Save now"; that does not change the session, the window comes back as it was.
    let open = composer
    // Only the capture that hid the window brings it back (not a rejected concurrent one).
    var departed = false
    func finish(_ outcome: CaptureOutcome) {
      if quick && departed { open?.returnFromDock(expand: false) }
      departed = false
      completion?(outcome)
    }
    // "Save now" goes around the open draft, which stays unchanged.
    let active = quick ? nil : composer
    let fromOpenComposer = fromComposer || active != nil
    // Cancel or error: the window returns in its pre-capture state (collapsed stays collapsed).
    func restoreComposer() { if fromOpenComposer { active?.returnFromDock(expand: false) } }
    // No screenshot during a recording (or its completion); both would deliver their own draft.
    guard !capturing && !browsingSavedSessions && recording.state == .idle && !deliveringRecording else {
      finish(.busy)
      return
    }
    if !CGPreflightScreenCaptureAccess() {
      finish(.failed)
      restoreComposer()
      _ = CGRequestScreenCaptureAccess()
      showError(
        L(
          "capture.allowScreenshotNoteSystem"
        ))
      NSWorkspace.shared.open(
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
      return
    }
    let screens = NSScreen.screens
    let pointerDisplay = screens.firstIndex { $0.frame.contains(NSEvent.mouseLocation) }
    capturePresentationScreen = pointerDisplay.map { screens[$0] } ?? NSScreen.main
    var hiddenWindows: [NSWindow] = []
    func restoreWindows() { for window in hiddenWindows.reversed() { window.orderFront(nil) } }
    do {
      var draft: Draft
      let root: URL
      if let active = active {
        active.snapshotFields()
        // An empty window (new session) takes the action's folder just like a new draft.
        if let topic = requestedTopic(request) { active.useRequestedTopic(topic) }
        draft = active.draft
        root = active.root
      } else if quick {
        let chosen = try quickTopic(request)
        root = try quickSessionRoot()
        draft = Draft(images: [], comment: "", topic: chosen)
      } else {
        let copy = try workingCopy()
        draft = copy.0
        root = copy.1
        applyRequestedTopic(request?.folderID, to: &draft)
      }
      let file = root.appendingPathComponent(UUID().uuidString + ".png")
      // Full screen always from the display under the cursor.
      let display = full ? DisplayCaptureTarget.current() : nil
      // The app selects the region itself (RegionSelector) so it knows its position for the element map.
      let process = ScreenCapture.process(arguments: display?.arguments ?? [], file: file)
      var region: CGRect?
      // Context from the frontmost browser is requested alongside the screenshot; without the extension it is nil right away.
      var browser: BrowserWindow?
      let folder = draft.topic.flatMap { saved in Topics.all.first { $0.id == saved.id } }
      // The draft gets what the global setting collects; the folder the note is saved to decides what goes out.
      let collected = GlobalContext.collected
      var mac: [String: Any] = [:]
      // The session start goes to the extension before the context request; capturing keeps it open afterwards.
      browserSessionStarting = true
      let context = PendingCaptureContext.start(
        policy: collected,
        target: {
          browser = browserCaptureWindow()
          return browser?.target
        })
      // Element map for full screen and region, only when it is collected.
      let window = context != nil && collected?.includeElements == true ? browser?.bounds : nil
      let probe = window.flatMap { bounds in browser.flatMap { WebAreaProbe(pid: $0.pid, window: bounds) } }
      capturing = true
      browserSessionStarting = false
      // The note window flies to the Dock by itself; with an open editor it just hides with the others.
      let docking = open.flatMap { ($0.window.isVisible || $0.isReturningFromDock) && !$0.childEditorOpen ? $0 : nil }
      hiddenWindows = NSApp.orderedWindows.filter { $0.isVisible && $0 !== docking?.window && !($0 is DockProxyWindow) }
      // orderedWindows may skip a floating panel; with an open editor the note window is hidden explicitly (below the editor).
      if docking == nil, let note = open?.window, note.isVisible, !hiddenWindows.contains(note) {
        hiddenWindows.append(note)
      }
      // Editor opened during the return from the Dock: the return is cancelled and the window comes back with the others.
      if docking == nil, let open, open.isReturningFromDock {
        open.cancelDockReturn()
        hiddenWindows.append(open.window)
      }
      for window in hiddenWindows { window.orderOut(nil) }
      // Completion after screencapture and after a region from the frozen screen; status is the screencapture exit code.
      let handle: (Int32) -> Void = { status in
        DispatchQueue.main.async {
          guard fm.fileExists(atPath: file.path) else {
            self.capturing = false
            if active == nil { try? fm.removeItem(at: root) }
            restoreWindows()
            restoreComposer()
            // Region selection has already ended (the selector handles Escape); a missing file is a failure.
            finish(.failed)
            if full && status != 0 {
              showError(L("capture.unableCaptureScreenCheck"))
            }
            return
          }
          CaptureSound.play()
          // "Save now" saves on delivery: the text is read meanwhile, so that the save does not block the app.
          let whenRead =
            quick && folder?.effectiveContextPolicy?.includeImageText == true ? self.quickSave(afterTextOf: file) : nil
          // After the screenshot, context is awaited for at most 1 s, then it continues without it.
          let deliver = { (files: CaptureContextFiles?) in
            self.capturing = false
            let geometry =
              files == nil || window == nil
              ? nil
              : display.map { $0.geometry(image: file, window: window, webAreas: probe?.result ?? []) }
                ?? region.flatMap {
                  CaptureGeometry.region($0, image: file, window: window, webAreas: probe?.result ?? [])
                }
            // Only elements visible in the screenshot stay in the context (for a region, only from the selected part).
            let attached =
              CaptureContextFiles.combining(files, mac: mac, text: collected?.includeImageText == true).map { files in
                bestEffort("capture context write") {
                  try files.restrictingElements(to: geometry).attaching(geometry).write(besides: file)
                }
              } ?? false
            if attached, geometry != nil, ElementDebug.enabled {
              DispatchQueue.global(qos: .utility).async {
                if let debug = ElementDebug.render(
                  image: file, elements: mapElements(contextFile: contextSidecars(file)[0]))
                {
                  NSLog("Browser bridge element map: %@", debug.path)
                }
              }
            }
            if let active = active {
              guard self.appendToComposer(active, file, root: root, attached: attached, request: request).added else {
                restoreWindows()
                restoreComposer()
                finish(.failed)
                return
              }
              // Keep an open annotation/Markdown editor in front. Otherwise grow from the Dock with the new thumbnail.
              restoreWindows()
              if !active.childEditorOpen { active.returnFromDock(expand: true) }
            } else {
              restoreWindows()
              let save = {
                let delivered = self.deliverCapture(
                  file.lastPathComponent, draft: draft, root: root, attached: attached, request: request, quick: quick
                ).delivered
                finish(delivered ? .captured : .failed)
              }
              guard let whenRead else { return save() }
              // Another capture may hide the note window again before the save, so it returns now.
              if departed { open?.returnFromDock(expand: false) }
              departed = false
              whenRead(save)
              return
            }
            finish(.captured)
          }
          if let context { context.wait(upTo: 1, deliver) } else { deliver(nil) }
        }
      }
      process.terminationHandler = { p in handle(p.terminationStatus) }
      // Give WindowServer a frame to remove our panels before taking the screenshot.
      let run = {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
          if let display, collected?.includeApp == true {
            mac = MacContext.current(area: CGDisplayBounds(display.id), region: false)
          }
          do { try process.run() } catch {
            self.capturing = false
            restoreWindows()
            restoreComposer()
            if active == nil { try? fm.removeItem(at: root) }
            finish(.failed)
            showError(error.localizedDescription)
          }
        }
      }
      departed = docking != nil
      if display != nil {
        if let docking { docking.departToDock(run) } else { run() }
      }
      // Without a display the selector creates no panel and never calls completion.
      else if NSScreen.screens.isEmpty {
        capturing = false
        restoreWindows()
        restoreComposer()
        if active == nil { try? fm.removeItem(at: root) }
        finish(.failed)
      } else {
        var selection: RegionSelection?
        var cancelled = false
        // Esc between hiding the windows and the selection overlay cancels the screenshot; the app below does not get it. Clicks cannot be blocked, an overlay would take hover from the page.
        hotkeys.setEscape(true)
        cancelPendingCapture = { [weak self] in
          cancelled = true
          selection?.cancel()
          self?.cancelPendingCapture = nil
          self?.hotkeys.setEscape(false)
          self?.capturing = false
          restoreWindows()
          restoreComposer()
          if active == nil { try? fm.removeItem(at: root) }
          finish(.cancelled)
        }
        let screens = NSScreen.screens
        // The screen is frozen before the selection overlay, otherwise the page below loses hover. The app's windows must disappear first.
        let select = {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard !cancelled else { return }
            FrozenScreens.capture(screens) { frozen in
              guard !cancelled else { return }
              // The windows of the frozen picture; they may change during the selection.
              let windows = frozen != nil && collected?.includeApp == true ? onScreenWindows() : nil
              // From now on the selection overlay handles Esc itself.
              self.hotkeys.setEscape(false)
              selection = RegionSelector.choose(on: screens, minimum: 4, frozen: frozen) { rect in
                self.cancelPendingCapture = nil
                // Escape: same behavior as a cancelled screencapture -i (no file is created).
                guard let rect else {
                  self.capturing = false
                  restoreWindows()
                  restoreComposer()
                  if active == nil { try? fm.removeItem(at: root) }
                  finish(.cancelled)
                  return
                }
                // Whole points like the region from the frozen snapshot, so the element map fits to the pixel.
                let whole = rect.integral
                region = quartzRect(whole)
                if collected?.includeApp == true {
                  mac = MacContext.current(area: region!, region: true, windows: windows ?? onScreenWindows())
                }
                if let frozen {
                  // A failed write must not leave a partial PNG that would be taken as a screenshot.
                  if frozen.crop(whole, to: file) {
                    handle(0)
                    return
                  }
                  // The region from the freeze failed: capture it live as before.
                  try? fm.removeItem(at: file)
                }
                // Without a freeze (the display snapshot failed) the region is captured only now, as before.
                process.arguments = ["-x"] + ScreenCapture.regionArguments(region!) + [file.path]
                run()
              }
            }
          }
        }
        if let docking { docking.departToDock(select) } else { select() }
      }
    } catch {
      capturing = false
      restoreWindows()
      restoreComposer()
      finish(.failed)
      showError(error.localizedDescription)
    }
  }
  func persist(_ draft: Draft, root: URL, to storage: URL = draftRoot) throws {
    try fm.createDirectory(at: storage, withIntermediateDirectories: true)
    let old = try readDraft(storage)
    var replacement = draft
    replacement.images = []
    replacement.previous?.imported = [:]
    replacement.origins = draft.origins.map { _ in [:] }
    replacement.imageNotes = [:]
    replacement.contexts = draft.contexts.map { _ in [:] }
    var created: [URL] = []
    do {
      for image in draft.images {
        let name = UUID().uuidString + ".png"
        let target = storage.appendingPathComponent(name)
        try fm.copyItem(at: root.appendingPathComponent(image), to: target)
        created.append(target)
        try copyAnnotationSidecar(from: root.appendingPathComponent(image), to: target)
        replacement.images.append(name)
        replacement.imageNotes?[name] = draft.imageNotes?[image]
        if draft.contexts?[image] != nil { replacement.contexts?[name] = name + ".context.json" }
        if let original = draft.previous?.imported[image] { replacement.previous?.imported[name] = original }
        if let origin = draft.origins?[image] { replacement.origins?[name] = origin }
      }
      try stage(replacement, root: storage)
    } catch {
      for url in created { removeAnnotatedImage(url) }
      throw error
    }
    for name in old.images { removeAnnotatedImage(storage.appendingPathComponent(name)) }
  }
  func present(_ draft: Draft, root: URL, baseline: Draft? = nil) {
    let view = Composer(draft: draft, root: root)
    composer = view
    // Cancel asks only when the content differs from the state the window started with.
    let pristine = draftSignature(baseline ?? draft, root: root)
    view.hasUnsavedWork = { [weak view] in view.map { draftSignature($0.draft, root: root) != pristine } ?? false }
    view.deletion = { [weak self] in self?.deletion(for: $0) }
    view.onCapture = { [weak self] full in self?.capture(full: full, fromComposer: true) }
    view.onRecord = { [weak self] in self?.startRecording() }
    view.onStopRecording = { [weak self] in self?.recording.stop() }
    view.setRecordingState(recording.state)
    view.recordingAvailable = { [weak self] in
      self.map { !$0.capturing && !$0.browsingSavedSessions && $0.recording.state == .idle && !$0.deliveringRecording }
        ?? false
    }
    view.complete = { [weak self, weak view] result, saved in
      guard let self, let view else { return }
      var draft = saved
      // A vanished folder directory is not silently recreated on save; ask first.
      if result == 2, draft.previous == nil, let topic = draft.topic, FolderDialogs.isMissing(topic) {
        guard let fixed = MainActor.assumeIsolated({ FolderDialogs.askMissing(topic, capture: true) }) else {
          view.window.makeKeyAndOrderFront(nil)
          return
        }
        draft.topic = fixed
        view.draft.topic = fixed
      }
      // The draft may carry an old copy; a directory chosen meanwhile in Configuration is taken over.
      if result == 2, draft.previous == nil, let topic = draft.topic, Topics.hasNoLocalDirectory(topic),
        let live = Topics.all.first(where: { $0.id == topic.id }), !live.folder.isEmpty
      {
        draft.topic?.folder = live.folder
        view.draft.topic?.folder = live.folder
      }
      // A cloud folder without a directory does not silently save to the cloud only; choose a folder first.
      if result == 2, draft.previous == nil, let topic = draft.topic, Topics.hasNoLocalDirectory(topic) {
        guard let fixed = MainActor.assumeIsolated({ FolderDialogs.askUnmapped(topic) }), !fixed.folder.isEmpty else {
          view.window.makeKeyAndOrderFront(nil)
          return
        }
        draft.topic = fixed
        view.draft.topic = fixed
      }
      // A session the cloud deleted after the plan ended stays local: it is extended on disk and never uploaded.
      let retained = draft.remote == nil && SessionIndex.shared.isRetained(draft.previous)
      let upload = result == 2 && draft.topic?.savesToCloud == true && !retained
      let cloudFolder = draft.topic?.cloudFolderID != nil
      // A cloud folder is written only through downloading, also when adding to a saved session.
      let cloudOnly = upload && (cloudFolder || (draft.topic?.savesLocally == false && draft.previous == nil))
      do {
        if upload { try CloudLibrary.shared.requireAccount() }
        // Discard also deletes the parked draft, otherwise the next screenshot would reopen it.
        if result == 3 {
          discardParkedDraft()
          // Discarded items from Photos can be sent again.
          if let keys = draft.remoteKeys, !keys.isEmpty { RemoteCaptureService.shared.batches.release(keys) }
        } else if result != 0 {
          try self.persist(draft, root: root)
          // The saved draft is newer than the backup; the backup would overwrite it after a crash.
          try? fm.removeItem(at: recoveryRoot)
          if result == 1 { try parkDraftInUnsaved() }
          if result == 2 {
            let stored = try readDraft(draftRoot)
            if cloudOnly {
              if cloudFolder, let previous = stored.previous, let topic = stored.topic {
                try appendToCloudSession(stored, previous: previous, topic: topic, root: draftRoot)
              } else {
                try CloudLibrary.shared.enqueue(stored, root: draftRoot, sessionID: cloudSessionID(stored))
              }
              clearDraft(stored, root: draftRoot)
            } else {
              try finishSession(stored, root: draftRoot)
            }
          }
        }
      } catch {
        showError(
          L("capture.unableSave") + error.localizedDescription
            + L("capture.windowStayOpenTry"))
        view.window.makeKeyAndOrderFront(nil)
        return
      }
      Topics.rememberLast(draft.topic)
      if upload {
        do {
          if !cloudOnly { try CloudLibrary.shared.enqueue(draft, root: root, sessionID: cloudSessionID(draft)) }
          // After saving, only the screenshot's folder is downloaded, not all of them.
          let folder = draft.topic?.cloudFolderID
          Task { @MainActor in
            await CloudLibrary.shared.sync()
            await CloudFolders.shared.refresh(
              CloudLibrary.shared.connection,
              folders: folder.flatMap { f in CloudLibrary.shared.takeChangedFolders().map { $0.union([f]) } })
          }
        } catch {
          showError(
            L("capture.noteSavedLocallyCloud") + " "
              + error.localizedDescription)
        }
      }
      try? fm.removeItem(at: root)
      try? fm.removeItem(at: recoveryRoot)
      self.session = nil
      self.composer = nil
    }
    view.show()
  }
  /// Delete of the saved session in the window: a local folder cuts it out of its file, a cloud session goes to the web Trash.
  /// Hidden for someone else's session in a team folder; the server refuses it there anyway.
  /// A session kept after a retention deletion is local now and is deleted on disk (also in a team folder).
  func deletion(for draft: Draft) -> (info: String, run: () async throws -> Void)? {
    guard let previous = draft.previous, let topic = draft.topic else { return nil }
    let cloudID: UUID?
    if let remote = draft.remote {
      guard remote.mayChange else { return nil }
      cloudID = previous.session.flatMap { UUID(uuidString: $0) }
    } else if topic.cloudFolderID != nil, !SessionIndex.shared.isRetained(previous) {
      cloudID = CloudFolders.shared.serverImages(for: previous, topic: topic).map(\.0).flatMap {
        CloudFolders.shared.mayChange($0, topic: topic) ? $0 : nil
      }
    } else {
      return (L("session.deleteLocalInfo"), { try deleteLocalSession(previous) })
    }
    guard let cloudID else { return nil }
    return (
      L("session.deleteCloudInfo"), { try await CloudFolders.shared.trashSession(cloudID, folder: topic.cloudFolderID) }
    )
  }
  /// Adds to a saved session of a cloud folder (screenshots or just text); the window and remote screenshots take the same path.
  func appendToCloudSession(_ stored: Draft, previous: PreviousSessionTarget, topic: Topic, root: URL) throws {
    // Adding sends the folder's current template; the server writes it from the manifest.
    func withFolderTemplates() -> Draft {
      var current = stored
      if let folder = CloudFolders.shared.topics.first(where: { $0.cloudFolderID == topic.cloudFolderID }) {
        current.topic?.markdownTemplate = folder.markdownTemplate
        current.topic?.commentTemplate = folder.commentTemplate
        current.topic?.imageTemplate = folder.imageTemplate
      }
      return current
    }
    // A session from a temporary folder: the base is from the server at download time, not from the index (the folder is not on the Mac).
    if let remote = stored.remote, let id = previous.session.flatMap({ UUID(uuidString: $0) }) {
      // A draft from another account or server (parked, restored after a crash) is not sent to the active account.
      guard let c = CloudLibrary.shared.connection, topic.cloudOrigin == c.endpoint,
        CloudFolders.shared.topics.contains(where: {
          $0.cloudFolderID == topic.cloudFolderID && $0.cloudOwnerID == topic.cloudOwnerID
            && $0.cloudOrigin == c.endpoint
        })
      else { throw CloudFailure.invalid }
      guard remote.mayChange else {
        throw CloudFailure(
          L("capture.onlyAuthorAdminAdd"))
      }
      if stored.images.count == remote.shas.count {
        try CloudLibrary.shared.enqueueEdit(
          stored, root: root, sessionID: id, base: remote.shas, original: remote.original, revision: remote.revision,
          draftBase: stored.cloudBase)
      } else {
        try CloudLibrary.shared.enqueue(
          withFolderTemplates(), root: root, sessionID: id, base: remote.shas, revision: remote.revision,
          original: remote.original)
      }
      return
    }
    guard let (id, shas) = CloudFolders.shared.serverImages(for: previous, topic: topic) else {
      throw CloudFailure(
        L("capture.sessionCantExtendedBecause"))
    }
    // Someone else's session in a team folder: the text stays only in the local file, screenshots cannot be added.
    if !CloudFolders.shared.mayChange(id, topic: topic) {
      guard stored.images.count == shas.count else {
        throw CloudFailure(
          L("capture.onlyAuthorAdminAdd"))
      }
      // Annotations of its videos stay local too.
      try saveVideoLayers(
        stored.images.indices.filter { videoLayerChanged(stored, stored.images[$0], root: root) }, of: stored,
        root: root, sessionID: id)
      CloudFolders.shared.keepLocalEdit(id, CloudLibrary.editFields(stored))
      CloudFolders.shared.notify(L("common.editAnotherMembersTeam"))
    } else if stored.images.count == shas.count {
      // Without new screenshots it is only a text edit (PATCH with a revision).
      guard let (original, revision) = CloudFolders.shared.editBase(id, topic: topic) else {
        throw CloudFailure(
          L("capture.sessionCantExtendedBecause"))
      }
      try CloudLibrary.shared.enqueueEdit(
        stored, root: root, sessionID: id, base: shas, original: original, revision: revision,
        draftBase: stored.cloudBase)
    } else {
      // The revision and texts of the downloaded version protect edits from the web from being overwritten.
      let downloaded = CloudFolders.shared.editBase(id, topic: topic)
      try CloudLibrary.shared.enqueue(
        withFolderTemplates(), root: root, sessionID: id, base: shas, revision: downloaded?.1, original: downloaded?.0)
    }
  }
  func discardParkedDraft(at storage: URL = draftRoot) {
    if let parked = try? readDraft(storage) {
      clearDraft(parked, root: storage)
    } else {
      try? fm.removeItem(at: storage.appendingPathComponent("draft.json"))
    }
  }
  func previewTest() {
    do {
      let root = fm.temporaryDirectory.appendingPathComponent("ScreenshotNote-Preview-" + UUID().uuidString)
      try fm.createDirectory(at: root, withIntermediateDirectories: true)
      session = root
      let image = NSImage(size: NSSize(width: 1000, height: 600))
      image.lockFocus()
      NSColor.windowBackgroundColor.setFill()
      NSRect(x: 0, y: 0, width: 1000, height: 600).fill()
      (L("capture.sampleScreenshot") as NSString).draw(
        at: NSPoint(x: 80, y: 300),
        withAttributes: [.font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.labelColor])
      image.unlockFocus()
      let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
      try rep.representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("preview.png"))
      present(
        Draft(images: ["preview.png"], comment: L("capture.noteAboutCapturedContent"), title: L("capture.sampleNote")),
        root: root)
    } catch { showError(error.localizedDescription) }
  }
}
/// Folder of the session a recording goes to: the open window's, the stored draft's, or the Shortcuts action's.
/// A new session without a chosen folder starts in the initial folder, like a screenshot; without it the context is lost.
func recordingSessionTopic(composer: Topic?, hasComposer: Bool, stored: Topic?, requested: Topic?, initial: Topic)
  -> Topic?
{
  composer ?? stored ?? (hasComposer ? nil : requested ?? initial)
}
