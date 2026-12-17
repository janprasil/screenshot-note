import AppKit
import BridgeWire
import Carbon
import CoreGraphics
import ScreenshotNoteLink

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
  var folderEntry: NSMenuItem?
  var parkedEntry: NSMenuItem?
  var pausedEntry: NSMenuItem?
  // Složky se zmizelým místním adresářem; skryté, dokud žádná nechybí.
  var missingEntry: NSMenuItem?
  /// Neuložené relace z „hned uložit“; skryté, dokud žádná není.
  var unsavedEntry: NSMenuItem?
  var updateEntry: NSMenuItem?
  let cloudSettings = CloudSettings()
  var item: NSStatusItem!
  var statusMenu: NSMenu?
  let hotkeys = Hotkeys()
  var settings: SettingsController!
  var composer: Composer? { didSet { syncBrowserSession() } }
  var capturing = false { didSet { syncBrowserSession() } }
  var browsingSavedSessions = false
  var session: URL?
  /// Appka končí: vzdálené série se odkládají bez oken.
  var terminatingRemote = false
  /// Název cílové relace po sériích pro indikátor.
  var remoteTitles: [UUID: String] = [:]
  /// Knihovna pro iPhone bez otevřené relace; iPhone se ptá po pár sekundách a čtení všech relací je drahé.
  var remoteLibraryCache: (snapshot: LibrarySnapshot, at: Date, composer: ObjectIdentifier?)?
  /// Od kdy je relace v okně otevřená; stálé datum, aby se knihovna bez změny neměnila.
  var remoteOpenSince: (id: String, date: Date)?
  private var folderTimer: Timer?
  private var nextFolderRefresh = Date.distantPast
  let recording = RecordingController()
  var stopEntry: NSMenuItem?
  var recordEntry: NSMenuItem?
  /// Okno prohlížeče v popředí při startu záznamu; kontext se po stopu žádá od něj.
  var recordingBrowser: [String: Any]?
  /// Požadavek akce Zkratek pro video (složka, texty, hned uložit).
  var recordingRequest: CaptureRequest?
  /// Hotové video čeká na kontext a doručení do konceptu; snímek ani nový záznam zatím ne.
  var deliveringRecording = false { didSet { syncBrowserSession() } }
  /// Snímek nebo záznam právě začíná: relace se otevře dřív, než vznikne okno, snímání nebo stav záznamu.
  var browserSessionStarting = false { didSet { syncBrowserSession() } }
  var browserSessionEnd: DispatchWorkItem?
  /// Snímek, výběr relace nebo záznam právě běží; nová akce by se tiše nespustila.
  /// Zrušení probíhajícího výběru oblasti zvenku (zastavená zkratka); jen do výběru, pak už je snímek pořízený.
  var cancelPendingCapture: (() -> Void)?
  var isBusy: Bool { capturing || browsingSavedSessions || recording.state != .idle || deliveringRecording }
  func applicationDidFinishLaunching(_ notification: Notification) {
    // Průvodce se rozhoduje před zafixováním staré složky, ta by jinak vypadala jako stávající instalace.
    let automated = CommandLine.arguments.dropFirst().contains(where: { $0.hasPrefix("--") })
    let showGuide =
      CommandLine.arguments.contains("--onboarding") || (!automated && !isExportingDesign && Onboarding.pending())
    // Stará složka se fixuje i při spuštění z automatizace (--capture), jinak by první snímek odešel do nové výchozí.
    if !isExportingDesign && !CommandLine.arguments.contains(where: { $0.hasSuffix("-test") }) {
      pinLegacyDestination()
      if !showGuide { Topics.prepareLocalDirectories() }
    }
    sessionIsOpen = { [weak self] in self.map { $0.composer != nil || $0.capturing } ?? false }
    installEditingMenu()
    CloudFolders.shared.activate(CloudLibrary.shared.connection)
    CloudLibrary.shared.onEditConflict = { id, fields in CloudFolders.shared.keepLocalEdit(id, fields) }
    CloudLibrary.shared.onTagsRejected = { CloudFolders.shared.tagsRejected($0, $1) }
    // 401 při synchronizaci složek přepne Mac do stavu nového párování.
    CloudFolders.shared.onUnauthorized = { token in CloudLibrary.shared.markRevoked(token: token) }
    // Fronta neodešle nic do složky, kterou tento Mac přestal synchronizovat.
    CloudLibrary.shared.isStopped = { folder, session in CloudFolders.shared.isStopped(folder: folder, session: session)
    }
    // 403 device_forbidden: hned ověřit stav zařízení, odebraný Mac přejde do stavu odpojeno.
    let verify: (String) -> Void = { [weak self] token in
      DispatchQueue.main.async {
        if CloudLibrary.shared.verifySoon(token: token) { self?.nextFolderRefresh = .distantPast }
      }
    }
    CloudFolders.shared.onDeviceForbidden = verify
    CloudLibrary.shared.onDeviceForbidden = verify
    SessionIndex.onWriteFailure = { message in DispatchQueue.main.async { showError(message) } }
    // Záloha konceptu z minulého běhu (pád, vynucené ukončení) se vrátí jako rozpracovaná poznámka.
    do {
      if try restoreRecoveredDraft() {
        DispatchQueue.main.async {
          showError(L("Neuložená poznámka z minulého spuštění byla obnovena. Otevřeš ji v menu Otevřít relaci."))
        }
      }
    } catch { NSLog("Draft recovery failed: %@", error.localizedDescription) }
    TrashNotifier.shared.install()
    // Osobní tarif nebo úložiště: dialog s odkazem na plán, nejvýš jednou denně.
    // Týmová složka: hláška se jménem týmu, každá nejvýš jednou za hodinu.
    var teamQuotaShown: [String: Date] = [:]
    CloudLibrary.shared.onQuotaFailure = { failure in
      DispatchQueue.main.async { [weak self] in
        if failure.team {
          if let shown = teamQuotaShown[failure.message], Date().timeIntervalSince(shown) < 3600 { return }
          teamQuotaShown[failure.message] = Date()
          showError(failure.message)
          return
        }
        // Jen záznam; dialog ukáže takt obnovy, když se nesnímá ani needituje.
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
    NotificationCenter.default.addObserver(forName: .cloudConnectionActivated, object: nil, queue: .main) {
      [weak self] _ in
      // Až po dokončení refreshConnection (connecting už je false).
      DispatchQueue.main.async {
        self?.nextFolderRefresh = .distantPast
        self?.refreshCloudFolders()
      }
    }
    refreshCloudFolders()
    // Starší místní poznámky jednou přijdou o skryté značky.
    // Nová instalace žádné starší značky nemá; čtení výchozí složky v ~/Documents by hned spustilo dotaz na přístup.
    if !showGuide {
      for topic in Topics.local where topic.savesLocally {
        migrateLegacyMarkers(in: topic.destination)
        migrateImageLinks(in: topic.destination)
      }
    }
    NativeHostRegistration.applyStoredSetting()
    // Listener pro iPhony jen v buildech s flagem; běží jen se spárovaným zařízením nebo otevřeným párováním.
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
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(external(_:)), name: captureNotification, object: nil)
    settings.showGuide = { [weak self] in self?.onboarding.show(at: .welcome) }
    // Průvodce prvním spuštěním (ne v testech a automatických bězích s přepínači); --onboarding ho vynutí.
    if showGuide { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.onboarding.show() } }
    if CommandLine.arguments.contains("--preview-test") {
      previewTest()
    } else if CommandLine.arguments.contains("--capture") {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
        self.capture(full: CommandLine.arguments.contains("--fullscreen"))
      }
    }
    captureLinksReady()
  }
  @objc func external(_ notification: Notification) { capture(full: notification.object as? String == "full") }
  lazy var onboarding: Onboarding = {
    let guide = Onboarding(hotkeys: hotkeys)
    guide.manageFolders = { [weak self] in self?.settings.topicSettings.show() }
    guide.onFinish = { [weak self] capture in
      guard let self else { return }
      // Dialogy složek čekaly na konec průvodce; s prvním snímkem počkají na zavření poznámky.
      if capture {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.capture(full: false) }
      } else {
        self.nextFolderRefresh = .distantPast
        self.refreshCloudFolders()
      }
    }
    return guide
  }()
  /// Dialogy synchronizace složek se neukazují přes jiné modální okno ani během průvodce.
  /// Upozornění na pozastavenou synchronizaci nepřeruší snímání, editaci ani záznam.
  var canNotifySyncBlock: Bool {
    dialogsAllowed && composer == nil && !capturing && !deliveringRecording && recording.state == .idle
  }
  // Výběr synchronizace v okně Cloudové knihovny nahrazuje dialogy složek po párování.
  var dialogsAllowed: Bool { NSApp.modalWindow == nil && !onboarding.isVisible && !cloudSettings.choosingSync }
  func refreshCloudFolders() {
    // Pětisekundový takt; nečeká na stahování složek, odložení drží dialog jednou denně.
    if canNotifySyncBlock { SyncBlockNotice.shared.present() }
    CloudFolders.shared.activate(CloudLibrary.shared.connection)
    guard Date() >= nextFolderRefresh, !CloudFolders.shared.syncing else { return }
    nextFolderRefresh = Date().addingTimeInterval(60)
    Task { @MainActor in
      let library = CloudLibrary.shared
      // Aktivní připojení se občas ověří; odvolané nebo vypršelé přejde do stavu nového párování.
      if library.connection?.ownerID != nil, !library.needsRepair { try? await library.refreshConnection() }
      if library.needsRepair { return }
      // Běžící průchod může ještě čekat na AI název; stahování počká na jeho konec.
      if library.syncing || library.pendingCount > 0 { await library.sync() }
      // Plné stažení pokryje i složky změněné nahráním; další uložení je nestahuje znovu.
      _ = library.takeChangedFolders()
      await FolderTransfers.shared.resume()
      // Po chybě složky počkají na Retry-After nebo rostoucí odstup.
      if Date() >= CloudFolders.shared.retryAt { await CloudFolders.shared.refresh(library.connection) }
      await TemplateDefaults.shared.refresh()
      if self.dialogsAllowed { await FolderDialogs.resolveHeld() }
      if self.dialogsAllowed { await FolderDialogs.confirmDeletes() }
      if self.composer == nil, self.dialogsAllowed { await FolderDialogs.resolveMissing() }
      if self.composer == nil, self.dialogsAllowed { FolderDialogs.resolveDeleted() }
      if self.composer == nil, self.dialogsAllowed, CloudFolders.shared.lastError == nil {
        await FolderDialogs.offerRepair()
      }
      if self.composer == nil, self.dialogsAllowed, CloudFolders.shared.lastError == nil {
        await FolderDialogs.mapUnmapped()
      }
      // Po každém připojení Macu nabídne nahrání lokálních složek; bez tarifu počká, až bude aktivní.
      if self.composer == nil, self.dialogsAllowed, CloudFolders.shared.lastError == nil, !FolderTransfers.shared.busy,
        CloudFolders.shared.canMoveToCloud, let c = CloudLibrary.shared.connection, let owner = c.ownerID,
        !Topics.local.isEmpty
      {
        let key = FolderDialogs.transferOfferKey(c, owner: owner)
        if !UserDefaults.standard.bool(forKey: key) {
          let local = Topics.local
          let answer = FolderListDialog().run(
            title: L("Synchronizovat lokální složky s cloudem?"),
            message: L(
              "Vybrané složky se nahrají do cloudu a budou dostupné na webu i dalších zařízeních. U shodných názvů vybereš sloučení nebo přejmenování. Místní soubory zůstanou zachované."
            ),
            folders: local, checkboxes: true, buttons: [L("Synchronizovat"), L("Teď ne")])
          UserDefaults.standard.set(true, forKey: key)
          let chosen = zip(local, answer.checked).filter { $0.1 }.map(\.0)
          if answer.choice == 0, !chosen.isEmpty { await FolderDialogs.move(chosen, confirm: false) }
        }
      }
    }
  }
  func applicationWillTerminate(_ notification: Notification) {
    // Bridge po ukončení appky pošle offline hello taky; tohle ukončí relaci hned.
    BrowserBridge.shared.setSession(Self.browserSession, open: false)
    if LinkFeature.enabled {
      terminatingRemote = true
      LinkHost.shared.stop()
      RemoteCaptureService.shared.clear()
    }
  }
  /// Ukončení aplikace (i odhlášení systému) odloží otevřenou poznámku jako rozpracovanou.
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard let composer, let root = session else { return .terminateNow }
    composer.snapshotFields()
    if composer.hasUnsavedWork?() ?? true {
      do { try persist(composer.draft, root: root) } catch {
        let back = ask(
          L("Rozpracovanou poznámku nejde uložit."),
          error.localizedDescription + "\n\n" + L("Po ukončení zůstane jen automatická záloha posledního snímku."),
          buttons: [L("Zpět k poznámce"), L("Přesto ukončit")])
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
