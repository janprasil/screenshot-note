import AppKit
import CoreGraphics

extension AppDelegate {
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
      let keep = ask(
        LF("Rozpracovaná relace „%@“ už neexistuje (byla smazána). Co s rozpracovanými změnami?", title),
        buttons: [L("Uložit jako novou relaci"), L("Zahodit")])
      draft = try applyStaleChoice(draft, keep: keep == 0, root: draftRoot)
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
