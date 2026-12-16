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
  private var recordingBrowser: [String: Any]?
  /// Požadavek akce Zkratek pro video (složka, texty, hned uložit).
  private var recordingRequest: CaptureRequest?
  /// Hotové video čeká na kontext a doručení do konceptu; snímek ani nový záznam zatím ne.
  private var deliveringRecording = false { didSet { syncBrowserSession() } }
  /// Snímek nebo záznam právě začíná: relace se otevře dřív, než vznikne okno, snímání nebo stav záznamu.
  private var browserSessionStarting = false { didSet { syncBrowserSession() } }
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
    if LinkFeature.enabled && !CommandLine.arguments.contains(where: { $0.hasSuffix("-test") }) {
      let remote = RemoteCaptureService.shared
      remote.isBusy = { [weak self] in self?.isBusy ?? true }
      remote.onCapturing = { [weak self] in
        self?.capturing = $0
        if $0 { RemoteHUD.shared.hideForCapture() }
      }
      let phoneName = { (device: UUID) -> String in
        LinkHost.shared.deviceStatuses.first { $0.id == device }?.name ?? "iPhone"
      }
      remote.needsConfirmation = { RemoteHUD.shared.needsConfirmation($0) }
      remote.isAsking = { RemoteHUD.shared.isAsking }
      remote.confirm = { device, within, answer in
        RemoteHUD.shared.confirm(device: device, name: phoneName(device), within: within, answer: answer)
      }
      remote.previewTaken = { device in RemoteHUD.shared.preview(name: phoneName(device)) }
      remote.shotTaken = { [weak self] device, series, index, target in
        RemoteHUD.shared.shot(
          name: phoneName(device), index: index, session: self?.remoteSessionTitle(target, series: series))
      }
      remote.library = { [weak self] in self?.remoteLibrary() ?? LibrarySnapshot(sessions: [], folders: []) }
      remote.acceptsTarget = { [weak self] in self?.remoteAccepts($0) ?? false }
      remote.deliver = { [weak self] in self?.deliverRemote($0) }
      remote.batches.resolve = { [weak self] in self?.remoteDecision($0) ?? .reject(.internalError) }
      remote.batches.onProgress = { [weak self] device, header, received, total in
        RemoteHUD.shared.receiving(
          device: device, name: phoneName(device), received: received, total: total, items: header.items.count,
          session: self?.remoteSessionTitle(header.target, series: header.batchID))
      }
      remote.batches.onResult = { [weak self] device, header, result in
        RemoteHUD.shared.delivered(
          device: device, name: phoneName(device), result: result,
          session: self?.remoteSessionTitle(header.target, series: header.batchID))
      }
      // Dávka z Fotek jde ke kontrole stejně jako série; volné okno ji hned ukáže.
      remote.batches.deliver = { [weak self] batch in
        guard let self else { return false }
        return self.deliverRemote(
          RemoteCaptureService.Handover(
            device: batch.device, series: batch.batchID, target: batch.target, files: batch.files,
            directory: batch.directory, open: true, keys: batch.keys, notes: batch.notes, fileKeys: batch.fileKeys),
          quiet: true)
      }
      remote.attach(to: LinkHost.shared)
      LinkHost.shared.start()
    }
    Updates.shared.start()
    settings = SettingsController(hotkeys: hotkeys)
    item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "Screenshot Note")
    let menu = NSMenu()
    menu.delegate = self
    for (title, symbol, action) in [
      (L("Vyfotit oblast"), "viewfinder", #selector(area)),
      (L("Vyfotit celou obrazovku"), "display", #selector(full)),
      (L("Otevřít relaci"), "square.and.pencil", #selector(resume)),
      (L("Otevřít složku screenshotů"), "folder", #selector(openFolder)),
      (L("Cloudová knihovna…"), "icloud", #selector(openCloudSettings)),
      (L("Nastavení…"), "gearshape", #selector(preferences)),
      (L("O aplikaci Screenshot Note…"), "info.circle", #selector(aboutApp)),
      (L("Ukončit"), "power", #selector(quit)),
    ] {
      if symbol == "gearshape" { menu.addItem(.separator()) }
      let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
      entry.target = self
      let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(
        NSImage.SymbolConfiguration(pointSize: 16, weight: .regular))
      icon?.size = NSSize(width: 18, height: 18)
      icon?.isTemplate = true
      entry.image = icon
      if symbol == "folder" { folderEntry = entry }
      if symbol == "square.and.pencil" { addRecordingItems(to: menu) }
      menu.addItem(entry)
      if symbol == "info.circle", Updates.shared.isRunning {
        let update = NSMenuItem(
          title: L("Zkontrolovat aktualizace…"), action: #selector(Updates.checkForUpdates(_:)), keyEquivalent: "")
        update.target = Updates.shared
        let mark = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)?
          .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .regular))
        mark?.size = NSSize(width: 18, height: 18)
        mark?.isTemplate = true
        update.image = mark
        updateEntry = update
        menu.addItem(update)
      }
      if symbol == "icloud" {
        // Odložené položky fronty jsou vidět i bez otevřeného okna cloudu.
        let parked = NSMenuItem(
          title: L("Odložené cloudové položky…"), action: #selector(openParked), keyEquivalent: "")
        parked.target = self
        let mark = NSImage(systemSymbolName: "exclamationmark.icloud", accessibilityDescription: nil)?
          .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .regular))
        mark?.size = NSSize(width: 18, height: 18)
        mark?.isTemplate = true
        parked.image = mark
        parkedEntry = parked
        menu.addItem(parked)
        // Pozastavená synchronizace s důvodem; klik ukáže dialog s řešením.
        let paused = NSMenuItem(title: "", action: #selector(openSyncBlock), keyEquivalent: "")
        paused.target = self
        let pausedIcon = NSImage(systemSymbolName: "exclamationmark.icloud.fill", accessibilityDescription: nil)?
          .withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 16, weight: .regular).applying(
              .init(hierarchicalColor: .systemOrange)))
        pausedIcon?.size = NSSize(width: 18, height: 18)
        paused.image = pausedIcon
        paused.isHidden = true
        pausedEntry = paused
        menu.addItem(paused)
        let missing = NSMenuItem(title: L("Chybí adresář složky…"), action: #selector(openMissing), keyEquivalent: "")
        missing.target = self
        let warning = NSImage(systemSymbolName: "folder.badge.questionmark", accessibilityDescription: nil)?
          .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .regular))
        warning?.size = NSSize(width: 18, height: 18)
        warning?.isTemplate = true
        missing.image = warning
        missing.isHidden = true
        missingEntry = missing
        menu.addItem(missing)
        let unsaved = NSMenuItem(title: L("Neuložené relace…"), action: #selector(openUnsaved), keyEquivalent: "")
        unsaved.target = self
        let tray = NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: nil)?
          .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .regular))
        tray?.size = NSSize(width: 18, height: 18)
        tray?.isTemplate = true
        unsaved.image = tray
        unsaved.isHidden = true
        unsavedEntry = unsaved
        menu.addItem(unsaved)
      }
    }
    // Staging a lokální build mají nahoře v menu řádek s prostředím, ať je poznat od produkce.
    if let label = AppEnvironment.current.label {
      let environment = NSMenuItem(title: label.uppercased(), action: nil, keyEquivalent: "")
      environment.isEnabled = false
      menu.insertItem(.separator(), at: 0)
      menu.insertItem(environment, at: 0)
    }
    updateFolderMenu()
    item.menu = menu
    statusMenu = menu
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
  @objc func area() { capture(full: false) }
  @objc func full() { capture(full: true) }
  /// Menu bar: Zastavit záznam (jen během záznamu) a Nahrát video, které otevře nastavení záznamu.
  func addRecordingItems(to menu: NSMenu) {
    func icon(_ symbol: String) -> NSImage? {
      let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(
        NSImage.SymbolConfiguration(pointSize: 16, weight: .regular))
      image?.size = NSSize(width: 18, height: 18)
      image?.isTemplate = true
      return image
    }
    let stop = NSMenuItem(title: L("Zastavit záznam"), action: #selector(stopRecording), keyEquivalent: "")
    stop.target = self
    stop.image = icon("stop.circle")
    stop.isHidden = true
    menu.insertItem(stop, at: 0)
    stopEntry = stop
    let entry = NSMenuItem(title: L("Nahrát video…"), action: #selector(recordFromMenu), keyEquivalent: "")
    entry.target = self
    entry.image = icon("record.circle")
    menu.addItem(entry)
    recordEntry = entry
  }
  @objc func recordFromMenu() { startRecording() }
  @objc func stopRecording() { recording.stop() }
  /// Zkratka záznamu: otevře nastavení záznamu; během nastavení, odpočtu nebo záznamu ho zastaví.
  func toggleRecording() { if recording.state != .idle { recording.stop() } else { startRecording() } }
  /// immediate přeskočí nastavení záznamu a použije zapamatovanou volbu (akce Zkratek).
  func startRecording(
    request: CaptureRequest? = nil, maxDuration: TimeInterval? = nil, immediate: Bool = false,
    started: ((RecordingController.StartOutcome) -> Void)? = nil
  ) {
    guard !capturing, !browsingSavedSessions, recording.state == .idle, !deliveringRecording else { return }
    // „Hned uložit“ ověří zvolenou složku hned jako snímek; při doručení znovu (mohla mezitím zmizet).
    if request?.saveNow == true {
      do { _ = try quickTopic(request) } catch {
        started?(.failed)
        notifyLater(L("Uložení se nepodařilo: ") + error.localizedDescription)
        return
      }
    }
    if request?.saveNow != true { composer?.collapseCompact() }
    recordingBrowser = browserCaptureTarget()
    recordingRequest = request
    // Rozšíření v režimu „jen během relace“ začne nahrávat se začátkem záznamu; konec řeší updateRecordingState a recordingFinished.
    browserSessionStarting = true
    recording.start(
      output: fm.temporaryDirectory.appendingPathComponent("ScreenshotNote-\(UUID().uuidString).mp4"),
      maxDuration: maxDuration, immediate: immediate, started: started)
  }
  /// ID relace pro rozšíření; appka má jen jeden rozpracovaný koncept.
  static let browserSession = "draft"
  /// Relace pro režim rozšíření „jen během relace“: otevřené okno poznámky, snímání nebo záznam do ní.
  /// Uložení, zahození i odložení okno zavře a relaci ukončí.
  /// Konec se posílá se zpožděním: předání mezi stavy (snímek → okno, záznam → doručení) relaci nesmí přerušit,
  /// jinak by rozšíření smazalo, co nahrálo.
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
  private var browserSessionEnd: DispatchWorkItem?
  func updateRecordingState() {
    let active = recording.state != .idle
    // Stav záznamu relaci drží dál sám.
    if active { browserSessionStarting = false } else { syncBrowserSession() }
    // Esc zastaví výběr, odpočet i záznam, i když je v popředí jiná aplikace.
    hotkeys.setEscape(recording.state.stopsOnEscape)
    composer?.setRecordingState(recording.state)
    stopEntry?.isHidden = !active
    recordEntry?.isEnabled = !active
    if recording.state == .recording {
      let seconds = Int(recording.elapsed)
      stopEntry?.title = LF("Zastavit záznam (%@)", videoDuration(seconds * 1000))
    } else {
      stopEntry?.title = L("Zastavit záznam")
    }
    let symbol = recording.state == .recording ? "record.circle.fill" : active ? "timer" : "camera.viewfinder"
    // Během záznamu barevná ikona (červený kruh, bílá tečka): tint šablony menu bar na tmavém pozadí ignoruje.
    if recording.state == .recording,
      let image = NSImage(systemSymbolName: symbol, accessibilityDescription: L("Zastavit záznam"))?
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
    // Během nastavení, odpočtu a záznamu klik na ikonu rovnou zastaví (bez menu, ze kterého by šlo fotit).
    if let statusMenu {
      item.menu = active ? nil : statusMenu
      item.button?.target = active ? self : nil
      item.button?.action = active ? #selector(stopRecording) : nil
      item.button?.toolTip = active ? L("Zastavit záznam") : nil
    }
  }
  /// Hotový záznam: poster jako obrázek položky, video a snímky vedle něj, kontext prohlížeče za celou dobu.
  func recordingFinished(_ result: Result<RecordingResult, Error>?) {
    // I záznam, který vůbec nezačal (chybí oprávnění), relaci ukončí; doručení ji drží přes deliveringRecording.
    defer { browserSessionStarting = false }
    guard let result else {
      composer?.expandCompact()
      return
    }
    let recorded: RecordingResult
    switch result {
    case .failure(let error):
      composer?.expandCompact()
      showError(error.localizedDescription)
      return
    case .success(let value): recorded = value
    }
    // Záznam čeká v dočasné složce; do konceptu se přesune až při doručení, kdy se cíl ověří znovu.
    let holding = fm.temporaryDirectory.appendingPathComponent(
      "ScreenshotNote-recording-" + UUID().uuidString, isDirectory: true)
    let poster = holding.appendingPathComponent(UUID().uuidString + ".png")
    do {
      try fm.createDirectory(at: holding, withIntermediateDirectories: true)
      try storeRecording(recorded, poster: poster)
    } catch {
      try? fm.removeItem(at: recorded.video)
      try? fm.removeItem(at: holding)
      composer?.expandCompact()
      showError(error.localizedDescription)
      return
    }
    let request = recordingRequest
    recordingRequest = nil
    let quick = request?.saveNow == true
    var stored = quick ? nil : try? readDraft(draftRoot)
    if !quick, composer == nil, var draft = stored {
      applyRequestedTopic(request?.folderID, to: &draft)
      stored = draft
    }
    // Bez uloženého konceptu (i u „hned uložit“) vznikne nová relace, tu složka z akce určí také.
    let topic =
      quick
      ? try? quickTopic(request)
      : composer?.draft.topic ?? stored?.topic ?? (composer == nil ? requestedTopic(request) : nil)
    let folder = topic.flatMap { saved in Topics.all.first { $0.id == saved.id } }
    let window = recorded.durationMs + (recording.countdownSeconds + 5) * 1000
    let browser = recordingBrowser
    recordingBrowser = nil
    let context = PendingCaptureContext.start(topic: folder, windowMs: window, target: { browser })
    deliveringRecording = true
    let deliver = { (files: CaptureContextFiles?) in
      self.deliveringRecording = false
      let saveNow = quick
      // „Hned uložit“ pracuje přímo v holding (video tam už leží); úspěch nebo odložení ji odklidí samo.
      defer { if !saveNow { try? fm.removeItem(at: holding) } }
      do {
        let active = saveNow ? nil : self.composer
        var draft: Draft
        let root: URL
        if let active {
          active.snapshotFields()
          if let topic = self.requestedTopic(request) { active.useRequestedTopic(topic) }
          draft = active.draft
          root = active.root
        }
        // Zmizelá zvolená složka nezmění cíl potichu: relace skončí mezi neuloženými.
        else if saveNow {
          root = holding
          draft = Draft(images: [], comment: "", topic: try? self.quickTopic(request))
        } else {
          let copy = try self.workingCopy()
          draft = copy.0
          root = copy.1
          self.applyRequestedTopic(request?.folderID, to: &draft)
        }
        // Kontext se sbíral podle pravidel složky „folder“; jiný cíl (zahozený koncept, změna složky) ho nedostane.
        let attached =
          draft.topic?.id == folder?.id ? files.map { (try? $0.write(besides: poster)) != nil } ?? false : false
        let target = root.appendingPathComponent(poster.lastPathComponent)
        if target != poster {
          do {
            for (source, side) in zip(
              [poster] + contextSidecars(poster) + videoSidecars(poster),
              [target] + contextSidecars(target) + videoSidecars(target)) where fm.fileExists(atPath: source.path)
            { try fm.moveItem(at: source, to: side) }
          } catch {
            removeAnnotatedImage(target)
            if active == nil { try? fm.removeItem(at: root) }
            throw error
          }
        }
        if let active {
          guard self.appendToComposer(active, target, root: root, attached: attached, request: request) else {
            active.expandCompact()
            return
          }
          active.expandCompact()
          active.window.makeKeyAndOrderFront(nil)
        } else {
          self.deliverCapture(
            target.lastPathComponent, draft: draft, root: root, attached: attached, request: request, quick: saveNow)
        }
      } catch {
        if !saveNow { self.composer?.expandCompact() }
        showError((saveNow ? L("Uložení se nepodařilo: ") : "") + error.localizedDescription)
      }
    }
    if let context { context.wait(upTo: 1, deliver) } else { deliver(nil) }
  }
  @objc func openCloudSettings() { cloudSettings.show() }
  @objc func openSyncBlock() { SyncBlockNotice.shared.present(force: true) }
  @objc func openParked() { Task { @MainActor in FolderDialogs.resolveParked() } }
  @objc func openMissing() { Task { @MainActor in await FolderDialogs.resolveMissing(manual: true) } }
  @objc func preferences() { settings.show() }
  @objc func aboutApp() { AboutController.shared.show() }
  func menuNeedsUpdate(_ menu: NSMenu) {
    guard menu === item?.menu else { return }
    updateFolderMenu()
    parkedEntry?.isHidden = CloudLibrary.shared.parkedItems.isEmpty
    let block = SyncBlockNotice.shared.current()
    pausedEntry?.isHidden = block == nil
    if let block { pausedEntry?.title = LF("Synchronizace pozastavena: %@", block.reason) }
    let missing = FolderDialogs.missingFolders()
    missingEntry?.isHidden = missing.isEmpty
    missingEntry?.title =
      missing.count == 1 ? LF("Místní adresář složky %@ chybí.", missing[0].displayName) : L("Chybí adresář složky…")
    let unsaved = unsavedQuickSessions().count
    unsavedEntry?.isHidden = unsaved == 0
    unsavedEntry?.title = LF("Neuložené relace (%d)…", unsaved)
    updateEntry?.title = Updates.shared.updateWaiting ? L("Nainstalovat aktualizaci…") : L("Zkontrolovat aktualizace…")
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
        let alert = NSAlert()
        alert.messageText = L("Rozpracovanou poznámku nejde uložit.")
        alert.informativeText =
          error.localizedDescription + "\n\n" + L("Po ukončení zůstane jen automatická záloha posledního snímku.")
        alert.addButton(withTitle: L("Zpět k poznámce"))
        alert.addButton(withTitle: L("Přesto ukončit"))
        if alert.runModal() == .alertFirstButtonReturn {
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
  /// Po každém snímku se koncept zálohuje mimo dočasný adresář; po pádu se při spuštění obnoví.
  func autosave(_ draft: Draft, root: URL) {
    do { try persist(draft, root: root, to: recoveryRoot) } catch {
      // Poškozená předchozí záloha se nahradí novou.
      try? fm.removeItem(at: recoveryRoot)
      do { try persist(draft, root: root, to: recoveryRoot) } catch {
        NSLog("Draft autosave failed: %@", error.localizedDescription)
      }
    }
  }
  /// Záloha z minulého běhu se přesune do rozpracované poznámky; vrací true, když něco obnovila.
  @discardableResult func restoreRecoveredDraft(from recovery: URL = recoveryRoot, to storage: URL = draftRoot) throws
    -> Bool
  {
    let backup = recovery.appendingPathComponent("draft.json")
    guard fm.fileExists(atPath: backup.path) else { return false }
    // Novější uložený koncept má přednost; starší záloha by ho přepsala.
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
  func updateFolderMenu() {
    guard let entry = folderEntry else { return }
    let configurations = Topics.all.filter(\.savesLocally)
    if configurations.count <= 1 {
      guard let configuration = configurations.first else {
        entry.submenu = nil
        entry.action = nil
        entry.representedObject = nil
        return
      }
      entry.submenu = nil
      entry.action = #selector(openFolder)
      entry.target = self
      entry.representedObject = configuration.folder
    } else {
      let submenu = NSMenu(title: L("Konfigurace"))
      submenu.autoenablesItems = false
      for configuration in configurations {
        // Týmová složka má tým v názvu; podtitul říká, kde se ukládá.
        let child = NSMenuItem(
          title: configuration.cloudTeam == true ? configuration.name : configuration.displayName,
          action: #selector(openConfigurationFolder(_:)), keyEquivalent: "")
        child.target = self
        child.representedObject = configuration.folder
        child.toolTip = configuration.storageKind + "\n" + configuration.folder
        if #available(macOS 14.4, *) { child.subtitle = configuration.storageKind }
        child.image = NSImage(
          systemSymbolName: configuration.storageSymbol, accessibilityDescription: configuration.storageKind)
        child.image?.isTemplate = true
        submenu.addItem(child)
      }
      entry.action = nil
      entry.representedObject = nil
      entry.submenu = submenu
    }
  }
  @objc func openFolder() { if let path = folderEntry?.representedObject as? String { openFolderShowingError(path) } }
  @objc func openConfigurationFolder(_ sender: NSMenuItem) {
    guard let path = sender.representedObject as? String else { return }
    openFolderShowingError(path)
  }
  func openFolderShowingError(_ path: String) {
    do { try openFolderPath(path) } catch { showError(error.localizedDescription) }
  }
  func openFolderPath(_ path: String) throws {
    let folder = URL(fileURLWithPath: path, isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    if !NSWorkspace.shared.open(folder) {
      throw NSError(
        domain: "ScreenshotNote", code: 47,
        userInfo: [NSLocalizedDescriptionKey: L("Složku se nepodařilo otevřít: ") + path])
    }
  }

  @objc func quit() {
    if composer != nil || capturing || recording.state != .idle || deliveringRecording {
      showError(L("Nejprve ulož nebo zavři rozpracované okno."))
      return
    }
    NSApp.terminate(nil)
  }
  func workingCopy() throws -> (Draft, URL) {
    var draft = try readDraft(draftRoot)
    // Rozpracovaná relace navázaná na smazanou nebo přesunutou uloženou relaci.
    switch resolveDraftTarget(draft) {
    case .current(let resolved):
      if resolved.previous != draft.previous || resolved.topic != draft.topic {
        draft = resolved
        try stage(draft, root: draftRoot)
      }
    case .stale(let title):
      NSApp.activate(ignoringOtherApps: true)
      let alert = NSAlert()
      alert.messageText = LF(
        "Rozpracovaná relace „%@“ už neexistuje (byla smazána). Co s rozpracovanými změnami?", title)
      alert.addButton(withTitle: L("Uložit jako novou relaci"))
      alert.addButton(withTitle: L("Zahodit"))
      draft = try applyStaleChoice(draft, keep: alert.runModal() == .alertFirstButtonReturn, root: draftRoot)
    }
    // Složka týmu, ke kterému už přístup není, se vymění za výchozí.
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
    saved.sort { $0.1.modified > $1.1.modified }
    var rows = [SessionChoice(title: L("Nová relace"), detail: L("Vytvořit novou poznámku."))]
    rows += saved.map { configuration, session in
      let assets = URL(fileURLWithPath: session.target.path).deletingLastPathComponent().appendingPathComponent(
        "assets")
      return SessionChoice(
        title: session.title,
        detail: configuration.displayName + " · " + session.display
          + (session.comment.isEmpty ? "" : " · " + session.comment),
        images: session.images.map { assets.appendingPathComponent($0) })
    }
    guard let index = SessionChoiceDialog().run(title: L("Vybrat relaci"), choices: rows) else { return nil }
    if index == 0 { return Draft(images: [], comment: "", topic: Topics.initialTopic) }
    return try workingDraft(from: saved[index - 1].1, topic: saved[index - 1].0, root: root)
  }

  /// Snímek nebo záznam do otevřeného okna poznámky: přidání a uložení konceptu, odmítnutý soubor zmizí.
  /// Okna vrací volající podle toho, jak je před focením nebo záznamem schoval (Dock, nebo kompaktní okno).
  func appendToComposer(_ active: Composer, _ file: URL, root: URL, attached: Bool, request: CaptureRequest?) -> Bool {
    guard active.appendCapturedImage(file.lastPathComponent, context: attached, request: request) else {
      removeAnnotatedImage(file)
      return false
    }
    active.snapshotFields()
    autosave(active.draft, root: root)
    return true
  }
  /// Doručení snímku nebo záznamu bez otevřeného okna poznámky: „hned uložit“ uloží novou relaci, jinak se otevře koncept.
  /// Cílová složka rychlého uložení se ověří až tady, u snímku i záznamu stejně. false = snímek se nepřidal nebo relace zůstala mezi neuloženými.
  @discardableResult func deliverCapture(
    _ name: String, draft before: Draft, root: URL, attached: Bool, request: CaptureRequest?, quick: Bool
  ) -> Bool {
    var draft = before
    do {
      try draft.appendShot(name, root: root, context: attached, request: request)
    }  // Hláška až po dokončení: akce Zkratek nesmí čekat na modální alert.
    catch {
      removeAnnotatedImage(root.appendingPathComponent(name))
      if session == root { session = nil }
      try? fm.removeItem(at: root)
      notifyLater(error.localizedDescription)
      return false
    }
    guard quick else {
      autosave(draft, root: root)
      present(draft, root: root, baseline: before)
      return true
    }
    // Zmizelá zvolená složka nezmění cíl potichu: relace skončí mezi neuloženými.
    do {
      _ = try quickTopic(request)
      try saveNewSession(draft, root: root)
      try? fm.removeItem(at: root)
      return true
    } catch {
      keepUnsavedQuickSession(draft, root: root, error: error)
      return false
    }
  }
  /// Složka z akce Zkratek platí jen pro novou prázdnou relaci; rozpracovaná si svou ponechá.
  func applyRequestedTopic(_ id: String?, to draft: inout Draft) {
    guard let id, draft.images.isEmpty, draft.comment.isEmpty, (draft.title ?? "").isEmpty, draft.previous == nil,
      let chosen = Topics.all.first(where: { $0.id == id }), !Topics.hasNoLocalDirectory(chosen)
    else { return }
    draft.topic = chosen
  }
  /// request (akce Zkratek): složka jen pro novou prázdnou relaci, nadpis a poznámka, případně samostatná relace uložená hned.
  func capture(
    full: Bool, fromComposer: Bool = false, request: CaptureRequest? = nil,
    completion: ((CaptureOutcome) -> Void)? = nil
  ) {
    // Každá větev níže končí právě jedním finish, akce Zkratek na něj čeká.
    let quick = request?.saveNow == true
    // Otevřené okno poznámky se schová i při „Hned uložit“; ta relaci nemění, okno se vrátí, jak bylo.
    let open = composer
    // Vrací jen snímek, který okno schoval (ne odmítnutý souběžný).
    var departed = false
    func finish(_ outcome: CaptureOutcome) {
      if quick && departed { open?.returnFromDock(expand: false) }
      completion?(outcome)
    }
    // „Hned uložit“ jde mimo otevřený koncept, ten zůstane beze změny.
    let active = quick ? nil : composer
    let fromOpenComposer = fromComposer || active != nil
    // Zrušení nebo chyba: okno se vrátí ve stavu před focením (sbalené zůstane sbalené).
    func restoreComposer() { if fromOpenComposer { active?.returnFromDock(expand: false) } }
    // Během záznamu (i jeho dokončení) se snímek nepořizuje, oba by doručily vlastní koncept.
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
          "Povol Screenshot Note v Nastavení systému → Soukromí a zabezpečení → Záznam obrazovky a spusť snímání znovu."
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
        // Prázdné okno (nová relace) převezme složku z akce stejně jako nový koncept.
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
      // Celá obrazovka vždy z displeje, na kterém je kurzor.
      let display = full ? DisplayCaptureTarget.current() : nil
      // Výřez vybírá appka sama (RegionSelector), aby znala jeho polohu pro mapu elementů.
      let process = ScreenCapture.process(arguments: display?.arguments ?? [], file: file)
      var region: CGRect?
      // Kontext z prohlížeče v popředí se žádá souběžně se snímkem; bez rozšíření je nil hned.
      var browser: BrowserWindow?
      let folder = draft.topic.flatMap { saved in Topics.all.first { $0.id == saved.id } }
      // Začátek relace jde rozšíření před žádostí o kontext; dál ji drží capturing.
      browserSessionStarting = true
      let context = PendingCaptureContext.start(
        topic: folder,
        target: {
          browser = browserCaptureWindow()
          return browser?.target
        })
      // Mapa elementů u celé obrazovky i výřezu, jen když ji politika složky zapíná.
      let window = context != nil && folder?.effectiveContextPolicy?.includeElements == true ? browser?.bounds : nil
      let probe = window.flatMap { bounds in browser.flatMap { WebAreaProbe(pid: $0.pid, window: bounds) } }
      capturing = true
      browserSessionStarting = false
      // Okno poznámky odletí k Docku samo; s otevřeným editorem se jen schová s ostatními.
      let docking = open.flatMap { ($0.window.isVisible || $0.isReturningFromDock) && !$0.childEditorOpen ? $0 : nil }
      hiddenWindows = NSApp.orderedWindows.filter { $0.isVisible && $0 !== docking?.window && !($0 is DockProxyWindow) }
      // orderedWindows může plovoucí panel vynechat; s otevřeným editorem se okno poznámky schová výslovně (pod editor).
      if docking == nil, let note = open?.window, note.isVisible, !hiddenWindows.contains(note) {
        hiddenWindows.append(note)
      }
      // Editor otevřený během návratu z Docku: návrat se zruší a okno se vrátí s ostatními.
      if docking == nil, let open, open.isReturningFromDock {
        open.cancelDockReturn()
        hiddenWindows.append(open.window)
      }
      for window in hiddenWindows { window.orderOut(nil) }
      // Dokončení po screencapture i po výřezu ze zmrazené obrazovky; status je kód screencapture.
      let handle: (Int32) -> Void = { status in
        DispatchQueue.main.async {
          guard fm.fileExists(atPath: file.path) else {
            self.capturing = false
            if active == nil { try? fm.removeItem(at: root) }
            restoreWindows()
            restoreComposer()
            // Výběr oblasti už skončil (Escape řeší selektor), chybějící soubor je selhání.
            finish(.failed)
            if full && status != 0 {
              showError(L("Screenshot se nepodařilo pořídit. Zkontroluj oprávnění pro záznam obrazovky."))
            }
            return
          }
          CaptureSound.play()
          // Na kontext se po snímku čeká nejvýš 1 s, pak se pokračuje bez něj.
          let deliver = { (files: CaptureContextFiles?) in
            self.capturing = false
            let geometry =
              files == nil || window == nil
              ? nil
              : display.map { $0.geometry(image: file, window: window, webAreas: probe?.result ?? []) }
                ?? region.flatMap {
                  CaptureGeometry.region($0, image: file, window: window, webAreas: probe?.result ?? [])
                }
            // V kontextu zůstanou jen elementy viditelné ve snímku (u výřezu jen z vybrané části).
            let attached =
              files.map { (try? $0.restrictingElements(to: geometry).attaching(geometry).write(besides: file)) != nil }
              ?? false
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
              guard self.appendToComposer(active, file, root: root, attached: attached, request: request) else {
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
              guard
                self.deliverCapture(
                  file.lastPathComponent, draft: draft, root: root, attached: attached, request: request, quick: quick)
              else {
                finish(.failed)
                return
              }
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
      // Bez displeje selektor nevytvoří panel a nikdy nezavolá dokončení.
      else if NSScreen.screens.isEmpty {
        capturing = false
        restoreWindows()
        restoreComposer()
        if active == nil { try? fm.removeItem(at: root) }
        finish(.failed)
      } else {
        var selection: RegionSelection?
        var cancelled = false
        // Esc mezi skrytím oken a překryvem výběru zruší snímek, nedostane ho aplikace pod ním. Kliky blokovat nejde, překryv by stránce vzal hover.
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
        // Obrazovka se zmrazí před překryvem výběru, jinak stránka pod ním ztratí hover. Okna appky musí zmizet dřív.
        let select = {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard !cancelled else { return }
            FrozenScreens.capture(screens) { frozen in
              guard !cancelled else { return }
              // Esc od teď řeší překryv výběru sám.
              self.hotkeys.setEscape(false)
              selection = RegionSelector.choose(on: screens, minimum: 4, frozen: frozen) { rect in
                self.cancelPendingCapture = nil
                // Escape: stejné chování jako zrušený screencapture -i (soubor nevznikne).
                guard let rect else {
                  self.capturing = false
                  restoreWindows()
                  restoreComposer()
                  if active == nil { try? fm.removeItem(at: root) }
                  finish(.cancelled)
                  return
                }
                // Celé body jako výřez ze zmrazeného snímku, aby element mapa seděla na pixel.
                let whole = rect.integral
                region = quartzRect(whole)
                if let frozen {
                  // Nepovedený zápis nesmí nechat částečný PNG, který by se bral jako snímek.
                  if frozen.crop(whole, to: file) {
                    handle(0)
                    return
                  }
                  // Nepovedený výřez ze zmrazení: sejmout živě jako dřív.
                  try? fm.removeItem(at: file)
                }
                // Bez zmrazení (snímek displeje selhal) se výřez sejme až teď, jako dřív.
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
    // Zrušit se ptá jen tehdy, když se obsah liší od stavu, ze kterého okno vzniklo.
    let pristine = draftSignature(baseline ?? draft, root: root)
    view.hasUnsavedWork = { [weak view] in view.map { draftSignature($0.draft, root: root) != pristine } ?? false }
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
      // Zmizelý adresář složky se při uložení nevytvoří potichu; nejdřív dotaz.
      if result == 2, draft.previous == nil, let topic = draft.topic, FolderDialogs.isMissing(topic) {
        guard let fixed = MainActor.assumeIsolated({ FolderDialogs.askMissing(topic, capture: true) }) else {
          view.window.makeKeyAndOrderFront(nil)
          return
        }
        draft.topic = fixed
        view.draft.topic = fixed
      }
      // Koncept může nést starou kopii; adresář mezitím vybraný v Konfiguraci se převezme.
      if result == 2, draft.previous == nil, let topic = draft.topic, Topics.hasNoLocalDirectory(topic),
        let live = Topics.all.first(where: { $0.id == topic.id }), !live.folder.isEmpty
      {
        draft.topic?.folder = live.folder
        view.draft.topic?.folder = live.folder
      }
      // Cloudová složka bez adresáře se neukládá potichu jen do cloudu; nejdřív výběr složky.
      if result == 2, draft.previous == nil, let topic = draft.topic, Topics.hasNoLocalDirectory(topic) {
        guard let fixed = MainActor.assumeIsolated({ FolderDialogs.askUnmapped(topic) }), !fixed.folder.isEmpty else {
          view.window.makeKeyAndOrderFront(nil)
          return
        }
        draft.topic = fixed
        view.draft.topic = fixed
      }
      let upload = result == 2 && draft.topic?.savesToCloud == true
      let cloudFolder = draft.topic?.cloudFolderID != nil
      // Cloudová složka se zapisuje jen přes stahování, i při doplnění uložené relace.
      let cloudOnly = upload && (cloudFolder || (draft.topic?.savesLocally == false && draft.previous == nil))
      do {
        if upload { try CloudLibrary.shared.requireAccount() }
        // Zahodit maže i odložený koncept, jinak by ho další snímek znovu otevřel.
        if result == 3 {
          discardParkedDraft()
          // Zahozené položky z Fotek půjde poslat znovu.
          if let keys = draft.remoteKeys, !keys.isEmpty { RemoteCaptureService.shared.batches.release(keys) }
        } else if result != 0 {
          try self.persist(draft, root: root)
          // Uložený koncept je novější než záloha; ta by ho po pádu přepsala.
          try? fm.removeItem(at: recoveryRoot)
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
          L("Uložení se nepodařilo: ") + error.localizedDescription
            + L("\nOkno zůstává otevřené, můžeš to zkusit znovu."))
        view.window.makeKeyAndOrderFront(nil)
        return
      }
      Topics.rememberLast(draft.topic)
      if upload {
        do {
          if !cloudOnly { try CloudLibrary.shared.enqueue(draft, root: root, sessionID: cloudSessionID(draft)) }
          // Po uložení se stahuje jen složka snímku, ne všechny.
          let folder = draft.topic?.cloudFolderID
          Task { @MainActor in
            await CloudLibrary.shared.sync()
            await CloudFolders.shared.refresh(
              CloudLibrary.shared.connection,
              folders: folder.flatMap { f in CloudLibrary.shared.takeChangedFolders().map { $0.union([f]) } })
          }
        } catch {
          showError(
            L("Poznámka je uložená lokálně. Cloudovou kopii se nepodařilo připravit.") + " "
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
  /// Doplní uloženou relaci cloudové složky (snímky nebo jen text); okno i vzdálené snímky stejnou cestou.
  func appendToCloudSession(_ stored: Draft, previous: PreviousSessionTarget, topic: Topic, root: URL) throws {
    // Relace z dočasné složky: základ ze serveru z doby stažení, ne z indexu (složka na Macu není).
    if let remote = stored.remote, let id = previous.session.flatMap({ UUID(uuidString: $0) }) {
      // Koncept z jiného účtu nebo serveru (odložený, obnovený po pádu) se do aktivního účtu nepošle.
      guard let c = CloudLibrary.shared.connection, topic.cloudOrigin == c.endpoint,
        CloudFolders.shared.topics.contains(where: {
          $0.cloudFolderID == topic.cloudFolderID && $0.cloudOwnerID == topic.cloudOwnerID
            && $0.cloudOrigin == c.endpoint
        })
      else { throw CloudFailure.invalid }
      guard remote.mayChange else {
        throw CloudFailure(
          L("Do cizí relace v týmové složce smí snímky přidat jen autor nebo správce. Ulož je jako novou relaci."))
      }
      if stored.images.count == remote.shas.count {
        try CloudLibrary.shared.enqueueEdit(
          stored, root: root, sessionID: id, base: remote.shas, original: remote.original, revision: remote.revision,
          draftBase: stored.cloudBase)
      } else {
        var current = stored
        if let folder = CloudFolders.shared.topics.first(where: { $0.cloudFolderID == topic.cloudFolderID }) {
          current.topic?.markdownTemplate = folder.markdownTemplate
          current.topic?.commentTemplate = folder.commentTemplate
          current.topic?.imageTemplate = folder.imageTemplate
        }
        try CloudLibrary.shared.enqueue(
          current, root: root, sessionID: id, base: remote.shas, revision: remote.revision, original: remote.original)
      }
      return
    }
    guard let (id, shas) = CloudFolders.shared.serverImages(for: previous, topic: topic) else {
      throw CloudFailure(
        L("Relaci zatím nejde doplnit, protože její cloudová kopie není stažená. Zkus to po synchronizaci."))
    }
    // Cizí relace v týmové složce: text zůstane jen v místním souboru, snímky přidat nejde.
    if !CloudFolders.shared.mayChange(id, topic: topic) {
      guard stored.images.count == shas.count else {
        throw CloudFailure(
          L("Do cizí relace v týmové složce smí snímky přidat jen autor nebo správce. Ulož je jako novou relaci."))
      }
      CloudFolders.shared.keepLocalEdit(id, CloudLibrary.editFields(stored))
      CloudFolders.shared.notify(L("Úprava cizí relace v týmové složce zůstala jen v místním souboru."))
    } else if stored.images.count == shas.count {
      // Bez nových snímků jde jen o úpravu textu (PATCH s revizí).
      guard let (original, revision) = CloudFolders.shared.editBase(id, topic: topic) else {
        throw CloudFailure(
          L("Relaci zatím nejde doplnit, protože její cloudová kopie není stažená. Zkus to po synchronizaci."))
      }
      try CloudLibrary.shared.enqueueEdit(
        stored, root: root, sessionID: id, base: shas, original: original, revision: revision,
        draftBase: stored.cloudBase)
    } else {
      // Doplnění posílá aktuální šablonu složky, server ji zapíše z manifestu.
      var current = stored
      if let folder = CloudFolders.shared.topics.first(where: { $0.cloudFolderID == topic.cloudFolderID }) {
        current.topic?.markdownTemplate = folder.markdownTemplate
        current.topic?.commentTemplate = folder.commentTemplate
        current.topic?.imageTemplate = folder.imageTemplate
      }
      // Revize a texty stažené verze chrání úpravy z webu před přepsáním.
      let downloaded = CloudFolders.shared.editBase(id, topic: topic)
      try CloudLibrary.shared.enqueue(
        current, root: root, sessionID: id, base: shas, revision: downloaded?.1, original: downloaded?.0)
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
      (L("Ukázkový screenshot") as NSString).draw(
        at: NSPoint(x: 80, y: 300),
        withAttributes: [.font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.labelColor])
      image.unlockFocus()
      let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
      try rep.representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("preview.png"))
      present(
        Draft(images: ["preview.png"], comment: L("Poznámka k zachycenému obsahu."), title: L("Ukázková poznámka")),
        root: root)
    } catch { showError(error.localizedDescription) }
  }
}
