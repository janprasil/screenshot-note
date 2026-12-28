import AppKit
import ScreenshotNoteLink

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
  var folderEntry: NSMenuItem?
  var parkedEntry: NSMenuItem?
  var pausedEntry: NSMenuItem?
  // Folders whose local directory is gone; hidden while none is missing.
  var missingEntry: NSMenuItem?
  /// Unsaved sessions from "save right away"; hidden while there are none.
  var unsavedEntry: NSMenuItem?
  var waitingEntry: NSMenuItem?
  var updateEntry: NSMenuItem?
  let cloudSettings = CloudSettings()
  var item: NSStatusItem!
  var statusMenu: NSMenu?
  let hotkeys = Hotkeys()
  var settings: SettingsController!
  var composer: Composer? { didSet { syncBrowserSession() } }
  var capturing = false { didSet { syncBrowserSession() } }
  /// "Save now" screenshots waiting for the text of their image, by its file.
  var waitingQuickSaves: [URL: () -> Void] = [:]
  var browsingSavedSessions = false
  var session: URL?
  /// The app is quitting: remote series are parked without windows.
  var terminatingRemote = false
  /// Target session title after the series, for the indicator.
  var remoteTitles: [UUID: String] = [:]
  /// Library for the iPhone without an open session; the iPhone asks every few seconds and reading all sessions is expensive.
  var remoteLibraryCache: (snapshot: LibrarySnapshot, at: Date, composer: ObjectIdentifier?)?
  /// Since when the session in the window has been open; a fixed date, so the library does not change when nothing changed.
  var remoteOpenSince: (id: String, date: Date)?
  private var folderTimer: Timer?
  private(set) var nextFolderRefresh = Date.distantPast
  let recording = RecordingController()
  /// Where `autosave` keeps the open note.
  var draftBackup = recoveryRoot
  /// Quitting waits until the running recording is in a note.
  private var quitsAfterRecording = false
  var replyToQuit: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
  var stopEntry: NSMenuItem?
  var recordEntry: NSMenuItem?
  /// Browser window in front when the recording starts; the context is requested from it after stop.
  var recordingBrowser: [String: Any]?
  /// The running recording of its pages (ADR 0013).
  var recordingPages: String?
  /// App and system info of the recorded target (`MacContext`).
  var recordingMac: [String: Any] = [:]
  /// Shortcuts action request for a video (folder, texts, save right away).
  var recordingRequest: CaptureRequest?
  /// The finished video waits for its context and delivery into the draft; no screenshot or new recording yet.
  var deliveringRecording = false { didSet { syncBrowserSession() } }
  /// A capture or recording is starting: the session opens before the window, the capture or the recording state exists.
  var browserSessionStarting = false { didSet { syncBrowserSession() } }
  var browserSessionEnd: DispatchWorkItem?
  /// Cancels the region selection in progress from outside (stopped shortcut); works only until a region is chosen, after that the screenshot is already taken.
  var cancelPendingCapture: (() -> Void)?
  /// A capture, session picker or recording is running; a new action would silently not start.
  var isBusy: Bool { capturing || browsingSavedSessions || recording.state != .idle || deliveringRecording }
  func applicationDidFinishLaunching(_ notification: Notification) {
    // The guide decides before the old folder is pinned, otherwise that folder would look like an existing install.
    let automated = CommandLine.arguments.dropFirst().contains(where: { $0.hasPrefix("--") })
    let showGuide =
      CommandLine.arguments.contains("--onboarding") || (!automated && !isExportingDesign && Onboarding.pending())
    // The old folder is pinned also when launched from automation (--capture), otherwise the first screenshot would go to the new default.
    if !isExportingDesign && !CommandLine.arguments.contains(where: { $0.hasSuffix("-test") }) {
      pinLegacyDestination()
      if !showGuide { Topics.prepareLocalDirectories() }
      GlobalContext.migrate()
      if !GlobalContext.policy.fitsExtension {
        Task { @MainActor in await showModal { showError(L("settings.context.tooManyNames")) } }
      }
      if !automated, CloudContextPolicies.announcesPages() { notifyLater(L("app.cloudContextVideoPages")) }
    }
    sessionIsOpen = { [weak self] in self.map { $0.composer != nil || $0.capturing } ?? false }
    installEditingMenu()
    CloudFolders.shared.activate(CloudLibrary.shared.connection)
    CloudLibrary.shared.onEditConflict = { id, fields in CloudFolders.shared.keepLocalEdit(id, fields) }
    CloudLibrary.shared.onTagsRejected = { CloudFolders.shared.tagsRejected($0, $1) }
    // 401 during folder sync switches the Mac to the re-pairing state.
    CloudFolders.shared.onUnauthorized = { token in CloudLibrary.shared.markRevoked(token: token) }
    // The queue sends nothing to a folder this Mac stopped syncing.
    CloudFolders.shared.outbox = .shared
    CloudLibrary.shared.isStopped = { folder, session in CloudFolders.shared.isStopped(folder: folder, session: session)
    }
    // 403 device_forbidden: check the device state right away; a removed Mac goes to the disconnected state.
    let verify: (String) -> Void = { [weak self] token in
      DispatchQueue.main.async {
        if CloudLibrary.shared.verifySoon(token: token) { self?.nextFolderRefresh = .distantPast }
      }
    }
    CloudFolders.shared.onDeviceForbidden = verify
    CloudLibrary.shared.onDeviceForbidden = verify
    SessionIndex.onWriteFailure = { message in Task { @MainActor in await showModal { showError(message) } } }
    // A draft backup from the last run (crash, force quit) comes back as an unfinished note.
    do {
      if try restoreRecoveredDraft() {
        DispatchQueue.main.async {
          showError(L("app.unsavedNotePreviousRun"))
        }
      }
    } catch { NSLog("Draft recovery failed: %@", error.localizedDescription) }
    // A test run beside the app must not take the recording it is making.
    if !CommandLine.arguments.contains(where: { $0.hasSuffix("-test") }) {
      let left = recoverRecordings()
      if left.notes > 0 { notifyLater(L("app.unsavedNotePreviousRun")) }
      if left.unreadable > 0 { notifyLater(L("app.recordingPreviousRunUnreadable")) }
      if left.failed > 0 { notifyLater(L("app.recordingPreviousRunNotRestored")) }
    }
    // Also moves a draft parked by an older version.
    do { try parkDraftInUnsaved() } catch { NSLog("Parking the draft failed: %@", error.localizedDescription) }
    TrashNotifier.shared.install()
    // Personal plan or storage: a dialog with a link to the plan, at most once a day.
    // Team folder: a message with the team name, each at most once an hour.
    var teamQuotaShown: [String: Date] = [:]
    CloudLibrary.shared.onQuotaFailure = { failure in
      DispatchQueue.main.async { [weak self] in
        if failure.team {
          if let shown = teamQuotaShown[failure.message], Date().timeIntervalSince(shown) < 3600 { return }
          teamQuotaShown[failure.message] = Date()
          Task { @MainActor in await showModal { showError(failure.message) } }
          return
        }
        // Only stored here; the refresh tick shows the dialog when nothing is being captured or edited.
        SyncBlockNotice.shared.record(failure)
        _ = self
      }
    }
    CloudLibrary.shared.onDrained = { DispatchQueue.main.async { SyncBlockNotice.shared.clear() } }
    CloudLibrary.shared.onPersonalRecovered = { DispatchQueue.main.async { SyncBlockNotice.shared.clear() } }
    CloudLibrary.shared.onAccess = { owner, cloud, at in
      DispatchQueue.main.async { CloudFolders.shared.noteAccess(owner: owner, cloud: cloud, requestedAt: at) }
    }
    CloudFolders.shared.onAccess = { cloud, at in SyncBlockNotice.shared.accessUpdated(cloud, requestedAt: at) }
    SyncBlockNotice.shared.onReconnect = { [weak self] in self?.cloudSettings.show() }
    SyncBlockNotice.shared.onLocalOnly = { [weak self] in self?.cloudSettings.disconnectMac() }
    folderTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
      self?.refreshCloudFolders()
    }
    // Uploads are retried also while a folder dialog is open.
    if let folderTimer { RunLoop.main.add(folderTimer, forMode: .modalPanel) }
    NotificationCenter.default.addObserver(forName: .cloudConnectionActivated, object: nil, queue: .main) {
      [weak self] _ in
      // Only after refreshConnection finishes (connecting is already false).
      DispatchQueue.main.async {
        self?.nextFolderRefresh = .distantPast
        self?.refreshCloudFolders()
      }
    }
    refreshCloudFolders()
    // Older local notes lose their hidden markers once.
    // A new install has no older markers; reading the default folder in ~/Documents would trigger an access prompt right away.
    if !showGuide {
      for topic in Topics.local where topic.savesLocally {
        migrateLegacyMarkers(in: topic.destination)
        migrateImageLinks(in: topic.destination)
      }
    }
    NativeHostRegistration.applyStoredSetting()
    // iPhone listener only in builds with the flag; it runs only with a paired device or open pairing.
    if LinkFeature.enabled && !CommandLine.arguments.contains(where: { $0.hasSuffix("-test") }) { startLink() }
    Updates.shared.start()
    settings = SettingsController(hotkeys: hotkeys)
    installStatusMenu()
    hotkeys.callback = { [weak self] id in
      switch id {
      case Hotkeys.escapeID:
        if self?.capturing == true, let cancel = self?.cancelPendingCapture { cancel() } else { self?.recording.stop() }
      case 3: self?.toggleRecording()
      default: self?.capture(full: id == 2)
      }
    }
    recording.onChange = { [weak self] in self?.updateRecordingState() }
    recording.escapeAvailable = { [weak self] in self?.hotkeys.escapeActive ?? false }
    recording.onFinish = { [weak self] result in self?.recordingFinished(result) }
    let errors = CommandLine.arguments.contains("--preview-test") ? [] : hotkeys.register()
    if !errors.isEmpty { DispatchQueue.main.async { showError(errors.joined(separator: "\n")) } }
    settings.showGuide = { [weak self] in self?.onboarding.show(at: .welcome) }
    // First-launch guide (not in tests or automated runs with switches); --onboarding forces it.
    if showGuide { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.onboarding.show() } }
    if CommandLine.arguments.contains("--preview-test") {
      previewTest()
    } else if case .command = CLICommand.parse(Array(CommandLine.arguments.dropFirst())) {
      // Launched by LaunchServices with a CLI action (`open -a … --args --capture`); nobody waits for the result.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
        Task { _ = await Self.performCLI(Array(CommandLine.arguments.dropFirst())) }
      }
    }
    if !CommandLine.arguments.contains(where: { $0.hasSuffix("-test") }) {
      do { try Self.cliServer.start() } catch { NSLog("CLI channel failed: %@", error.localizedDescription) }
      Self.saveCLIFolders()
    }
    captureLinksReady()
  }
  lazy var onboarding: Onboarding = {
    let guide = Onboarding(hotkeys: hotkeys)
    guide.manageFolders = { [weak self] in self?.settings.topicSettings.show() }
    guide.onFinish = { [weak self] capture in
      guard let self else { return }
      // Folder dialogs waited for the guide to end; with the first screenshot they wait for the note to close.
      if capture {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.capture(full: false) }
      } else {
        self.nextFolderRefresh = .distantPast
        self.refreshCloudFolders()
      }
    }
    return guide
  }()
  /// Folder sync dialogs are not shown over another modal window or during the guide.
  /// The sync paused notice does not interrupt capturing, editing or recording.
  var canNotifySyncBlock: Bool { folderDialogsAllowed && composer == nil }
  private var folderDialogsAllowed: Bool {
    dialogsAllowed && !capturing && !deliveringRecording && recording.state == .idle
  }
  /// A refresh is asking about folders; the next one only uploads and downloads.
  private var askingAboutFolders = false
  // Choosing what to sync in the Cloud Library window replaces the folder dialogs after pairing.
  var dialogsAllowed: Bool { NSApp.modalWindow == nil && !onboarding.isVisible && !cloudSettings.choosingSync }
  /// Uploads and downloads go on under any modal dialog, only questions and notices wait until it closes.
  func refreshCloudFolders() {
    // Five-second tick; does not wait for folder downloads, snoozing keeps the dialog to once a day.
    if canNotifySyncBlock { SyncBlockNotice.shared.present() }
    CloudFolders.shared.activate(CloudLibrary.shared.connection)
    guard Date() >= nextFolderRefresh, !CloudFolders.shared.syncing else { return }
    nextFolderRefresh = Date().addingTimeInterval(60)
    Task { @MainActor in
      let library = CloudLibrary.shared
      // The active connection is checked now and then; a revoked or expired one goes to the re-pairing state.
      if library.connection?.ownerID != nil, !library.needsRepair { try? await library.refreshConnection() }
      if library.needsRepair { return }
      // A running pass may still wait for an AI title; the download waits for it to finish.
      if library.syncing || library.pendingCount > 0 { await library.sync() }
      library.sendPendingVideos()
      // A full download also covers folders changed by uploads; the next save does not download them again.
      _ = library.takeChangedFolders()
      await FolderTransfers.shared.resume()
      // After an error, folders wait for Retry-After or a growing backoff.
      if Date() >= CloudFolders.shared.retryAt { await CloudFolders.shared.refresh(library.connection) }
      await TemplateDefaults.shared.refresh()
      guard !self.askingAboutFolders else { return }
      self.askingAboutFolders = true
      defer { self.askingAboutFolders = false }
      // A dialog whose turn comes during a capture or in another modal dialog waits for its end.
      await FolderDialogs.$allowed.withValue({ [weak self] in self?.folderDialogsAllowed ?? false }) {
        if self.folderDialogsAllowed { await FolderDialogs.resolveHeld() }
        if self.folderDialogsAllowed { await FolderDialogs.confirmDeletes() }
      }
      await FolderDialogs.$allowed.withValue({ [weak self] in self?.canNotifySyncBlock ?? false }) {
        await self.askAboutFolders()
      }
    }
  }
  @MainActor private func askAboutFolders() async {
    if canNotifySyncBlock { await FolderDialogs.resolveMissing() }
    if canNotifySyncBlock { await FolderDialogs.resolveDeleted() }
    if canNotifySyncBlock, CloudFolders.shared.lastError == nil { await FolderDialogs.offerRepair() }
    if canNotifySyncBlock, CloudFolders.shared.lastError == nil { await FolderDialogs.mapUnmapped() }
    // After each Mac connection, offers to upload local folders; without a plan it waits until one is active.
    guard canNotifySyncBlock, CloudFolders.shared.lastError == nil, !FolderTransfers.shared.busy,
      CloudFolders.shared.canMoveToCloud, let c = CloudLibrary.shared.connection, let owner = c.ownerID,
      !Topics.local.isEmpty
    else { return }
    let key = FolderDialogs.transferOfferKey(c, owner: owner)
    guard !UserDefaults.standard.bool(forKey: key) else { return }
    let local = Topics.local
    let answer = await showModal {
      FolderListDialog().run(
        title: L("common.syncLocalFoldersCloud"), message: L("common.selectedFoldersUploadedCloud"),
        folders: local, checkboxes: true, buttons: [L("common.sync"), L("common.notNow")])
    }
    UserDefaults.standard.set(true, forKey: key)
    let chosen = zip(local, answer.checked).filter { $0.1 }.map(\.0)
    if answer.choice == 0, !chosen.isEmpty { await FolderDialogs.move(chosen, confirm: false, pairing: c.id) }
  }
  func applicationWillTerminate(_ notification: Notification) {
    Self.cliServer.stop()
    Self.saveCLIFolders()
    // The bridge also sends an offline hello after the app quits; this ends the session right away.
    BrowserBridge.shared.setSession(Self.browserSession, open: false)
    if LinkFeature.enabled {
      terminatingRemote = true
      LinkHost.shared.stop()
      RemoteCaptureService.shared.clear()
    }
  }
  /// Quitting the app (also system logout) first saves a running recording; `recordingDelivered` then answers.
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard [.recording, .finishing].contains(recording.state) || deliveringRecording else { return parkBeforeQuitting() }
    quitsAfterRecording = true
    recording.stop()
    return .terminateLater
  }
  func recordingDelivered() {
    guard quitsAfterRecording else { return }
    quitsAfterRecording = false
    replyToQuit(parkBeforeQuitting() == .terminateNow)
  }
  /// The open note is parked as unfinished.
  private func parkBeforeQuitting() -> NSApplication.TerminateReply {
    let saves = waitingQuickSaves.values
    waitingQuickSaves = [:]
    for save in saves { save() }
    guard let composer, let root = session else { return .terminateNow }
    composer.snapshotFields()
    if composer.hasUnsavedWork?() ?? true {
      do {
        try persist(composer.draft, root: root)
        try parkDraftInUnsaved()
      } catch {
        let back = ask(
          L("app.draftNoteCannotSaved"),
          error.localizedDescription + "\n\n" + L("app.afterQuittingOnlyAutomatic"),
          buttons: [L("app.backNote"), L("app.quitAnyway")])
        if back == 0 {
          composer.reveal()
          return .terminateCancel
        }
        return .terminateNow
      }
    }
    try? fm.removeItem(at: recoveryRoot)
    try? fm.removeItem(at: root)
    return .terminateNow
  }
}
