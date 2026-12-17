import AppKit
import QuartzCore

final class CloudSettings: NSObject, NSWindowDelegate {
  private enum Phase: Equatable { case disconnected, pending, connected, expired }
  private(set) var window: NSWindow?
  private var subtitle: NSTextField!
  private let hero = NSImageView()
  private var heroTitle: NSTextField!
  private var heroDetail: NSTextField!
  private let codeBox = DesignSurface(frame: .zero, fill: AppPalette.raised, radius: 10)
  private let code = NSTextField(labelWithString: "")
  private let statusIcon = NSImageView()
  private let spinner = NSProgressIndicator()
  private let status = NSTextField(wrappingLabelWithString: "")
  private var footnote: NSTextField!
  private let warningIcon = NSImageView()
  private var warning: NSTextField!
  private var connectButton: AppButton!
  private var forget: AppButton!
  private var retry: AppButton!
  private var browser: AppButton!
  private var cancel: AppButton!
  private var held: AppButton!
  private var parked: AppButton!
  private var plan: AppButton!
  /// Důvod pozastavené synchronizace; náhled designu ho podstrčí.
  var syncBlock: () -> SyncBlock? = { SyncBlockNotice.shared.current() }
  private var timer: Timer?
  private var lastPhase: Phase?
  // Výběr synchronizace po prvním připojení je krok tohoto okna, ne samostatný dialog.
  private struct SyncSetup {
    var loading = true
    var local: [Topic] = []
    var unmapped: [Topic] = []
    var root: URL?
    var error: String?
    var checked = Set<String>()
    var id = UUID()
    var applying = false
  }
  private var setup: SyncSetup?
  private let setupView = NSView()
  private var setupBoxes: [NSButton] = []
  private var setupApply: AppButton!
  private var setupLater: AppButton!
  private var setupRoot: AppButton?
  /// Okno právě nabízí výběr synchronizace; dialogy složek zatím počkají.
  var choosingSync: Bool { setup != nil && window?.isVisible == true }
  private let suppliedLibrary: CloudLibrary?
  private lazy var library = suppliedLibrary ?? CloudLibrary.shared
  init(library: CloudLibrary? = nil) {
    suppliedLibrary = library
    super.init()
  }

  func show() {
    if let window {
      refresh()
      startPolling()
      presentAppWindow(window)
      return
    }
    let panel = ScreenshotPanel(
      contentRect: NSRect(x: 0, y: 0, width: 580, height: 380), styleMask: [.nonactivatingPanel], backing: .buffered,
      defer: false)
    panel.isReleasedWhenClosed = false
    panel.delegate = self
    window = panel
    let view = installDesignRoot(panel, headerHeight: 92)
    view.addSubview(
      designLabel(L("Cloudová knihovna"), NSRect(x: 26, y: 322, width: 510, height: 32), size: 23, weight: .semibold))
    subtitle = designLabel("", NSRect(x: 26, y: 292, width: 528, height: 24), size: 12, color: AppPalette.secondary)
    view.addSubview(subtitle)
    // Texty hero, poznámka i stav sdílejí sloupec x84; ikona hero je v okraji.
    hero.frame = NSRect(x: 26, y: 214, width: 44, height: 44)
    hero.imageScaling = .scaleProportionallyUpOrDown
    hero.wantsLayer = true
    view.addSubview(hero)
    heroTitle = designLabel("", NSRect(x: 84, y: 236, width: 470, height: 24), size: 17, weight: .semibold)
    view.addSubview(heroTitle)
    heroDetail = designLabel("", NSRect(x: 84, y: 214, width: 470, height: 20), size: 13, color: AppPalette.secondary)
    view.addSubview(heroDetail)
    footnote = designLabel("", NSRect(x: 84, y: 192, width: 470, height: 16), size: 11, color: .tertiaryLabelColor)
    view.addSubview(footnote)
    codeBox.frame = NSRect(x: 26, y: 140, width: 528, height: 54)
    view.addSubview(codeBox)
    code.frame = NSRect(x: 0, y: 12, width: 528, height: 30)
    code.alignment = .center
    code.isSelectable = true
    code.font = .monospacedSystemFont(ofSize: 24, weight: .semibold)
    codeBox.addSubview(code)
    view.addSubview(statusIcon)
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isDisplayedWhenStopped = false
    view.addSubview(spinner)
    status.font = .systemFont(ofSize: 12)
    view.addSubview(status)
    warningIcon.frame = NSRect(x: 26, y: 110, width: 16, height: 16)
    view.addSubview(warningIcon)
    warning = designLabel(
      L("Potvrzuj jen párování, které jsi právě spustil na tomto Macu."), NSRect(x: 50, y: 108, width: 504, height: 20),
      size: 13, weight: .medium, color: .systemOrange)
    view.addSubview(warning)
    view.addSubview(DesignDivider(NSRect(x: 26, y: 68, width: 528, height: 1)))
    connectButton = styledButton(
      L("Připojit Mac"), role: .primary, frame: .zero, target: self, action: #selector(connect))
    forget = styledButton(L("Odpojit Mac"), role: .quiet, frame: .zero, target: self, action: #selector(disconnect))
    retry = styledButton(L("Nahrát teď"), role: .primary, frame: .zero, target: self, action: #selector(sync))
    browser = styledButton(L("Otevřít web"), frame: .zero, target: self, action: #selector(openBrowser))
    cancel = styledButton(
      L("Zrušit párování"), role: .quiet, frame: .zero, target: self, action: #selector(cancelPending))
    held = styledButton(
      L("Zmizelé relace…"), role: .primary, frame: .zero, target: self, action: #selector(resolveHeld))
    parked = styledButton(L("Odložené…"), role: .primary, frame: .zero, target: self, action: #selector(resolveParked))
    plan = styledButton("", role: .primary, frame: .zero, target: self, action: #selector(openPlan))
    for b in [connectButton!, forget!, retry!, browser!, cancel!, held!, parked!, plan!] { view.addSubview(b) }
    setupView.frame = NSRect(x: 0, y: 69, width: 580, height: 219)
    setupView.isHidden = true
    view.addSubview(setupView)
    setupApply = styledButton(
      L("Synchronizovat"), role: .primary, frame: NSRect(x: 364, y: 20, width: 190, height: 32), target: self,
      action: #selector(applySetup))
    setupApply.keyEquivalent = "\r"
    setupLater = styledButton(
      L("Teď ne"), role: .quiet, frame: NSRect(x: 26, y: 20, width: 128, height: 32), target: self,
      action: #selector(skipSetup))
    setupLater.keyEquivalent = "\u{1b}"
    for b in [setupApply!, setupLater!] {
      b.isHidden = true
      view.addSubview(b)
    }
    library.didChange = { [weak self] in self?.refresh() }
    refresh()
    startPolling()
    presentAppWindow(panel)
  }
  private func startPolling() {
    timer?.invalidate()
    // Sekundový takt: potvrzení z prohlížeče se projeví hned, server interval hlídá refreshConnection.
    timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self, self.window?.isVisible == true else { return }
        if self.library.connection?.ownerID == nil {
          do { try await self.library.refreshConnection() } catch {
            self.library.lastError =
              (error as? CloudFailure)?.message ?? L("Připojení nelze ověřit. Zkus to později znovu.")
          }
        }
        self.refresh()
      }
    }
  }
  private func symbol(_ name: String, _ color: NSColor, _ size: CGFloat) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
      .withSymbolConfiguration(
        NSImage.SymbolConfiguration(pointSize: size, weight: .regular).applying(.init(hierarchicalColor: color)))
  }
  private func refresh() {
    guard connectButton != nil else { return }
    let c = library.connection
    let busy = library.syncing || library.connecting
    let phase: Phase =
      c == nil ? .disconnected : c?.ownerID == nil ? .pending : library.needsRepair ? .expired : .connected
    let parkedCount = library.parkedItems.count
    // Odvolání má vlastní fázi; tady jen tarif a úložiště připojeného Macu.
    let block = phase == .connected ? syncBlock().flatMap { $0 == .revoked ? nil : $0 } : nil
    let teams = SyncBlockNotice.shared.hasTeamFolders()
    switch phase {
    case .disconnected:
      subtitle.stringValue = L("Zálohuj poznámky do cloudu a měj je i na webu.")
      hero.image = symbol("icloud", AppPalette.accent, 34)
      heroTitle.stringValue = L("Mac zatím není připojený")
      heroDetail.stringValue = L("Poznámky se ukládají jen na tomto Macu.")
      footnote.stringValue = L("Lokální poznámky fungují i bez účtu.")
    case .pending:
      subtitle.stringValue = L("Dokonči připojení ve webovém prohlížeči.")
      hero.image = symbol("link.circle.fill", AppPalette.accent, 34)
      heroTitle.stringValue = L("Čekám na potvrzení")
      heroDetail.stringValue = L("Na webu zkontroluj, že se kód shoduje.")
      footnote.stringValue = ""
    case .expired:
      subtitle.stringValue = L("Poznámky ve frontě počkají, dokud Mac znovu nepřipojíš.")
      hero.image = symbol("exclamationmark.icloud.fill", .systemOrange, 34)
      heroTitle.stringValue = L("Připojení vypršelo nebo bylo odvoláno")
      heroDetail.stringValue = library.signedInEmail ?? ""
      footnote.stringValue = L("Připojit znovu zachová cloudové složky i frontu tohoto Macu.")
    case .connected:
      subtitle.stringValue = L("Poznámky se automaticky nahrávají do cloudu.")
      hero.image = symbol("checkmark.circle.fill", .systemGreen, 34)
      heroTitle.stringValue = L("Mac je připojený")
      heroDetail.stringValue = library.signedInEmail ?? ""
      footnote.stringValue = L("Odpojení odebere přístup jen z tohoto Macu. Zařízení můžeš odvolat na webu.")
    }
    if let block {
      // Týmové nahrávání běží dál, jen když žádný tým nečeká na tarif nebo místo.
      subtitle.stringValue =
        !teams
        ? L("Synchronizace s cloudem je pozastavená.")
        : library.teamBlocked
          ? L("Nahrávání do osobních složek je pozastavené.")
          : L("Nahrávání do osobních složek je pozastavené, týmové složky se nahrávají dál.")
      hero.image = symbol("exclamationmark.icloud.fill", .systemOrange, 34)
      heroTitle.stringValue = block.title
      footnote.stringValue =
        SyncBlockNotice.shared.offersLocalOnly(block)
        ? L("Odpojením zůstanou cloudové složky na Macu jako lokální, nic se nesmaže.") : ""
    }
    codeBox.isHidden = phase != .pending
    let raw = phase == .pending ? c?.comparisonCode ?? "" : ""
    code.stringValue = raw.count == 8 ? raw.prefix(4) + "–" + raw.suffix(4) : raw
    warning.isHidden = phase != .pending
    warningIcon.isHidden = phase != .pending
    warningIcon.image = symbol("exclamationmark.triangle.fill", .systemOrange, 13)
    // Při párování je pod kódem varování a stav na stejné hraně; jinak stav ve sloupci textů.
    // Ikona je svisle na středu prvního řádku stavu.
    statusIcon.frame =
      phase == .pending ? NSRect(x: 26, y: 83, width: 15, height: 15) : NSRect(x: 84, y: 144, width: 15, height: 15)
    spinner.frame = statusIcon.frame.insetBy(dx: -0.5, dy: -0.5)
    status.frame =
      phase == .pending ? NSRect(x: 50, y: 78, width: 504, height: 20) : NSRect(x: 106, y: 84, width: 448, height: 76)
    // Při pozastavení je tlačítko tarifu pod textem stavu; lišta dole zůstává pro ostatní akce.
    if block != nil {
      statusIcon.frame.origin.y = 169
      status.frame = NSRect(x: 106, y: 118, width: 448, height: 66)
    }

    var text: String
    var icon: String
    var tint: NSColor
    var working = false
    if let block {
      text = block.message + (library.pendingCount > 0 ? "\n" + LF("Čeká na nahrání: %ld", library.pendingCount) : "")
      icon = "exclamationmark.triangle.fill"
      tint = .systemOrange
    } else if let error = library.lastError {
      text = error
      icon = "exclamationmark.triangle.fill"
      tint = .systemOrange
    } else if phase == .pending {
      text = L("Čekám na potvrzení v prohlížeči…")
      icon = ""
      tint = AppPalette.secondary
      working = true
    } else if library.connecting {
      text = L("Ověřuji připojení…")
      icon = ""
      tint = AppPalette.secondary
      working = true
    } else if phase == .connected && library.syncing {
      text = L("Nahrávám poznámky…")
      icon = ""
      tint = AppPalette.secondary
      working = true
    } else if phase == .connected && (CloudFolders.shared.syncing || FolderTransfers.shared.busy) {
      text = L("Synchronizuji složky…")
      icon = ""
      tint = AppPalette.secondary
      working = true
    } else if (phase == .connected || phase == .expired) && library.pendingCount > 0 {
      text = LF("Čeká na nahrání: %ld", library.pendingCount)
      icon = "clock"
      tint = AppPalette.secondary
    } else if phase == .connected {
      text = L("Vše je nahrané v cloudu.")
      icon = "checkmark.icloud"
      tint = .systemGreen
    } else {
      text = ""
      icon = ""
      tint = AppPalette.secondary
    }
    if parkedCount > 0 {
      text += (text.isEmpty ? "" : "\n") + LF("Odložené položky: %ld. Vyřeš je tlačítkem Odložené…", parkedCount)
      if icon.isEmpty || tint == .systemGreen {
        icon = "exclamationmark.triangle.fill"
        tint = .systemOrange
      }
    }
    if let error = SessionIndex.shared.writeError { text += (text.isEmpty ? "" : "\n") + error }
    if library.legacyPendingCount > 0 {
      text +=
        (text.isEmpty ? "" : "\n")
        + L("Starší nebo nečitelné položky fronty zůstávají lokálně; automaticky se neodesílají.")
    }
    if let error = CloudFolders.shared.lastError { text += (text.isEmpty ? "" : "\n") + error }
    for notice in CloudFolders.shared.notices { text += (text.isEmpty ? "" : "\n") + notice }
    status.stringValue = text
    status.textColor =
      tint == .systemGreen || tint == AppPalette.secondary
      ? AppPalette.secondary : tint == .systemOrange ? .systemOrange : AppPalette.text
    statusIcon.image = icon.isEmpty ? nil : symbol(icon, tint, 13)
    statusIcon.isHidden = text.isEmpty || working
    if working && !text.isEmpty { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }

    let right = NSRect(x: 364, y: 20, width: 190, height: 32)
    let middle = NSRect(x: 164, y: 20, width: 190, height: 32)
    let left = NSRect(x: 26, y: 20, width: 128, height: 32)
    connectButton.isHidden = phase != .disconnected && phase != .expired
    connectButton.frame = right
    connectButton.title = phase == .expired ? L("Připojit znovu") : L("Připojit Mac")
    connectButton.isEnabled = !busy && (phase == .expired || Date() >= library.retryAt)
    cancel.isHidden = phase != .pending
    cancel.frame = left
    cancel.isEnabled = !busy
    forget.isHidden = phase != .connected && phase != .expired
    forget.frame = left
    forget.isEnabled = !busy
    // Týmové úlohy a plné úložiště jde zkusit znovu i při pozastavení.
    let canRetry = phase == .connected && library.pendingCount > 0 && (block == nil || block == .storageFull || teams)
    // Ruční pokus při pozastavení nečeká na 15minutový odstup po chybě tarifu.
    retry.isHidden = !canRetry
    retry.frame = right
    retry.isEnabled = !busy && (Date() >= library.retryAt || block != nil)
    browser.role = phase == .pending ? .primary : .secondary
    browser.needsDisplay = true
    browser.isEnabled = !busy
    // Volná místa vpravo a uprostřed dostanou podle priority: zmizelé relace, odložené položky, web.
    held.isHidden = true
    parked.isHidden = true
    browser.isHidden = true
    plan.isHidden = block == nil
    plan.frame = NSRect(x: 106, y: 80, width: 220, height: 30)
    if let block { plan.title = block.primary }
    var slots: [NSRect] = []
    if phase == .connected {
      slots = canRetry ? [middle] : [right, middle]
    } else if phase == .pending {
      slots = [right]
    } else {
      slots = [middle]
    }
    var extras: [AppButton] = []
    // Při pozastavení má přednost Odložené… (Uložit lokálně funguje bez cloudu).
    if block != nil && parkedCount > 0 { extras.append(parked) }
    if phase == .connected && !CloudFolders.shared.heldFolders.isEmpty { extras.append(held) }
    if block == nil && parkedCount > 0 { extras.append(parked) }
    if phase == .connected || phase == .pending { extras.append(browser) }
    for (button, frame) in zip(extras, slots) {
      button.isHidden = false
      button.frame = frame
    }

    if lastPhase == .pending && phase == .connected {
      celebrate()
      beginSetup()
    }
    lastPhase = phase
    renderSetup(phase)
  }

  // MARK: Výběr synchronizace

  /// Po spárování: okno se ukáže na aktuální ploše a nabídne nahrání složek a adresář cloudových složek.
  private func beginSetup() {
    guard !isExportingDesign, let c = library.connection, let owner = c.ownerID else { return }
    let current = SyncSetup()
    setup = current
    // Okno se po návratu z prohlížeče ukáže na aktuální ploše; chování plochy nastaví presentAppWindow.
    if let window {
      presentAppWindow(window)
      window.makeKeyAndOrderFront(nil)
    }
    Task { @MainActor in
      // Rozběhnuté načítání katalogu se nejdřív dokončí, jinak by výběr vycházel ze starých složek.
      for _ in 0..<300 where CloudFolders.shared.syncing { try? await Task.sleep(nanoseconds: 100_000_000) }
      // Bez dokončeného katalogu zůstanou dosavadní dialogy složek.
      if CloudFolders.shared.syncing {
        if setup?.id == current.id {
          setup = nil
          refresh()
        }
        return
      }
      await CloudFolders.shared.refresh(library.connection)
      // Výsledek patří jen tomuto výběru a párování; chyba katalogu nechá výběr na pozdější dialogy.
      guard setup?.id == current.id else { return }
      guard library.connection?.id == c.id, library.connection?.ownerID == owner else {
        setup = nil
        refresh()
        return
      }
      if CloudFolders.shared.lastError != nil {
        setup = nil
        refresh()
        return
      }
      let offered = UserDefaults.standard.bool(forKey: FolderDialogs.transferOfferKey(c, owner: owner))
      // Dřívější cloudové složky jdou přes znovupropojení, ne jako nové nahrání.
      let repairing = Set(CloudFolders.shared.repairCandidates.map(\.id))
      let local =
        !offered && CloudFolders.shared.canMoveToCloud ? Topics.local.filter { !repairing.contains($0.id) } : []
      // S nastavenou nadřazenou složkou se podsložky vytvoří bez dotazu jako dřív.
      // Stejná kontrola jako mapUnmapped, aby po kroku nevyskočil starý dialog.
      let root = FolderDialogs.cloudRoot.flatMap { url in
        fm.fileExists(atPath: url.path)
          && (try? Topics.validateParent(
            url, among: CloudFolders.shared.allTopics.filter { !$0.folder.isEmpty } + Topics.local)) != nil
          ? url : nil
      }
      let unmapped = root == nil ? FolderDialogs.unmappedFolders() : []
      presentSyncSetup(local: local, unmapped: unmapped)
    }
  }
  /// Zobrazí krok výběru; prázdný výběr okno vrátí do běžného stavu.
  func presentSyncSetup(local: [Topic], unmapped: [Topic]) {
    guard !local.isEmpty || !unmapped.isEmpty else {
      setup = nil
      refresh()
      return
    }
    setup = SyncSetup(
      loading: false, local: local, unmapped: unmapped, checked: Set(local.map(\.id)), id: setup?.id ?? UUID())
    buildSetup()
    refresh()
  }
  private func buildSetup() {
    setupView.subviews.forEach { $0.removeFromSuperview() }
    setupBoxes = []
    setupRoot = nil
    guard let setup, !setup.loading else { return }
    let width: CGFloat = 528
    let top: CGFloat = setupView.bounds.height - 12
    let row: CGFloat = 44
    // Karta adresáře je dole nad dělící čarou, seznam složek vyplní zbytek.
    var mappingY: CGFloat = 14
    if !setup.local.isEmpty {
      setupView.addSubview(
        designLabel(
          L("Nahrát lokální složky do cloudu"), NSRect(x: 26, y: top - 20, width: width, height: 20), size: 13,
          weight: .semibold))
      let listTop = top - 28
      let listBottom = setup.unmapped.isEmpty ? 14 : 88 as CGFloat
      let rows = CGFloat(setup.local.count) * row
      // Seznam ukazuje jen celé řádky; další složky se posouvají.
      let listHeight = min(rows, max(row, floor((listTop - listBottom - 2) / row) * row)) + 2
      let card = DesignSurface(
        frame: NSRect(x: 26, y: listTop - listHeight, width: width, height: listHeight), fill: AppPalette.paper,
        radius: 10)
      card.border = AppPalette.stroke
      card.wantsLayer = true
      card.layer?.cornerRadius = 10
      card.layer?.masksToBounds = true
      setupView.addSubview(card)
      let document = NSView(frame: NSRect(x: 0, y: 0, width: width - 2, height: rows))
      for (i, topic) in setup.local.enumerated() {
        let y = rows - CGFloat(i + 1) * row
        // Zaškrtávátko pokrývá celý řádek, aby šlo přepnout kliknutím na název.
        let box = NSButton(checkboxWithTitle: "", target: self, action: #selector(setupChanged(_:)))
        box.state = setup.checked.contains(topic.id) ? .on : .off
        box.tag = i
        box.frame = NSRect(x: 12, y: y, width: width - 26, height: row)
        box.setAccessibilityLabel(topic.displayName)
        setupBoxes.append(box)
        let badge = DesignSurface(
          frame: NSRect(x: 40, y: y + 8, width: 28, height: 28), fill: AppPalette.accent.withAlphaComponent(0.1),
          radius: 8)
        document.addSubview(badge)
        let icon = NSImageView(frame: NSRect(x: 6, y: 6, width: 16, height: 16))
        icon.image = NSImage(systemSymbolName: topic.storageSymbol, accessibilityDescription: topic.storageKind)
        icon.contentTintColor = AppPalette.accent
        badge.addSubview(icon)
        document.addSubview(
          designLabel(topic.name, NSRect(x: 80, y: y + 22, width: width - 100, height: 18), size: 13, weight: .medium))
        document.addSubview(
          designLabel(
            (topic.folder as NSString).abbreviatingWithTildeInPath,
            NSRect(x: 80, y: y + 5, width: width - 100, height: 16), size: 11, color: AppPalette.secondary))
        if i < setup.local.count - 1 {
          document.addSubview(DesignDivider(NSRect(x: 80, y: y, width: width - 96, height: 1)))
        }
        document.addSubview(box)
      }
      let scroll = NSScrollView(frame: NSRect(x: 1, y: 1, width: width - 2, height: listHeight - 2))
      scroll.drawsBackground = false
      scroll.hasVerticalScroller = rows + 2 > listHeight
      scroll.autohidesScrollers = true
      scroll.scrollerStyle = .overlay
      scroll.documentView = document
      document.scroll(NSPoint(x: 0, y: max(0, rows - listHeight + 2)))
      card.addSubview(scroll)
    } else {
      let text = NSTextField(
        wrappingLabelWithString: L(
          "Každá cloudová složka se na tomto Macu ukládá do vlastního adresáře. Vyber nadřazenou složku, podsložky se v ní vytvoří samy."
        ))
      text.font = .systemFont(ofSize: 13)
      text.textColor = AppPalette.secondary
      text.frame = NSRect(x: 26, y: top - 40, width: width, height: 40)
      setupView.addSubview(text)
      mappingY = top - 40 - 16 - 64
    }
    if !setup.unmapped.isEmpty {
      let box = DesignSurface(
        frame: NSRect(x: 26, y: mappingY, width: width, height: 64), fill: AppPalette.paper, radius: 10)
      box.border = AppPalette.stroke
      setupView.addSubview(box)
      let badge = DesignSurface(
        frame: NSRect(x: 14, y: 18, width: 28, height: 28), fill: AppPalette.accent.withAlphaComponent(0.1), radius: 8)
      box.addSubview(badge)
      let icon = NSImageView(frame: NSRect(x: 6, y: 6, width: 16, height: 16))
      icon.image = NSImage(systemSymbolName: "icloud", accessibilityDescription: nil)
      icon.contentTintColor = AppPalette.accent
      badge.addSubview(icon)
      let names = setup.unmapped.map(\.displayName).joined(separator: ", ")
      let heading = designLabel(
        LF("Cloudové složky z účtu (%ld) uložit do", setup.unmapped.count),
        NSRect(x: 54, y: 34, width: 300, height: 18), size: 13, weight: .medium)
      heading.toolTip = names
      heading.setAccessibilityLabel(LF("Cloudové složky z účtu (%ld) uložit do", setup.unmapped.count) + ": " + names)
      box.addSubview(heading)
      let path = setup.root.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? L("Složka zatím není vybraná.")
      let detail = designLabel(
        path, NSRect(x: 54, y: 14, width: 300, height: 16), size: 11,
        color: setup.root == nil ? .tertiaryLabelColor : AppPalette.secondary)
      detail.lineBreakMode = .byTruncatingMiddle
      box.addSubview(detail)
      let choose = styledButton(
        setup.root == nil ? L("Vybrat složku…") : L("Změnit…"),
        frame: NSRect(x: width - 14 - 150, y: 15, width: 150, height: 32), target: self, action: #selector(chooseRoot))
      box.addSubview(choose)
      setupRoot = choose
    }
  }
  private func renderSetup(_ phase: Phase) {
    if setup != nil && phase != .connected { setup = nil }
    let active = setup != nil
    setupView.isHidden = !active
    setupApply.isHidden = !active
    setupLater.isHidden = !active
    guard let setup else {
      for v: NSView in [hero, heroTitle, heroDetail, footnote, status] { v.isHidden = false }
      return
    }
    subtitle.stringValue = L("Mac je připojený. Vyber, co se má synchronizovat.")
    for v: NSView in [
      hero, heroTitle, heroDetail, footnote, codeBox, warning, warningIcon, statusIcon, connectButton, forget, retry,
      browser, cancel, held, parked, plan,
    ] { v.isHidden = true }
    if setup.loading {
      status.isHidden = false
      status.stringValue = L("Načítám cloudové složky…")
      status.textColor = AppPalette.secondary
      status.frame = NSRect(x: 106, y: 184, width: 448, height: 20)
      spinner.frame = NSRect(x: 84, y: 186, width: 16, height: 16)
      spinner.startAnimation(nil)
    } else if let error = setup.error {
      status.isHidden = false
      status.stringValue = error
      status.textColor = .systemOrange
      status.frame = NSRect(x: 164, y: 20, width: 190, height: 32)
      spinner.stopAnimation(nil)
    } else {
      status.isHidden = true
      spinner.stopAnimation(nil)
    }
    // Během uplatnění výběru se volby nemění.
    // Teď ne jde i během úvodního načítání; zakázané je jen při uplatnění výběru.
    setupLater.isEnabled = !setup.applying
    setupRoot?.isEnabled = !setup.loading
    for box in setupBoxes { box.isEnabled = !setup.loading }
    let local = !setup.checked.isEmpty
    // Stačí jeden směr; cloudové složky bez vybrané složky se odloží do nastavení.
    setupApply.isEnabled = !setup.loading && (local || setup.root != nil)
  }
  @objc private func setupChanged(_ sender: NSButton) {
    guard let local = setup?.local, local.indices.contains(sender.tag) else { return }
    let topic = local[sender.tag]
    if sender.state == .on { setup?.checked.insert(topic.id) } else { setup?.checked.remove(topic.id) }
    refresh()
  }
  @objc private func chooseRoot() {
    guard let window else { return }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.prompt = L("Vybrat")
    panel.message = L(
      "V této složce se vytvoří podsložky pojmenované podle cloudových složek. Nové cloudové složky se sem uloží samy; změníš to ve Složkách v menu ⋯."
    )
    panel.beginSheetModal(for: window) { [weak self] response in
      guard let self, response == .OK, let url = panel.url, self.setup != nil else { return }
      self.setup?.root = url
      self.setup?.error = nil
      self.buildSetup()
      self.refresh()
    }
  }
  @MainActor private func finishSetup(answered: Bool) {
    guard let setup else { return }
    if let c = library.connection, let owner = c.ownerID, !setup.local.isEmpty {
      UserDefaults.standard.set(true, forKey: FolderDialogs.transferOfferKey(c, owner: owner))
    }
    if !answered || setup.root == nil { FolderDialogs.dismissMapping(setup.unmapped) }
    self.setup = nil
    refresh()
  }
  @objc private func skipSetup() {
    MainActor.assumeIsolated {
      if setup?.loading == true {
        setup = nil
        refresh()
      } else {
        finishSetup(answered: false)
      }
    }
  }
  @objc private func applySetup() {
    guard let current = setup, !current.loading else { return }
    // Složka změněná mezitím v nastavení se nenahraje ze staré cesty.
    let live = Dictionary(Topics.local.map { ($0.id, $0.folder) }, uniquingKeysWith: { a, _ in a })
    let chosen = current.local.filter { current.checked.contains($0.id) && live[$0.id] == $0.folder }
    // Výběr platí jen pro párování, ve kterém vznikl.
    guard let pairing = library.connection, pairing.ownerID != nil else { return }
    let samePairing = { [weak self] in
      self?.library.connection?.id == pairing.id && self?.library.connection?.ownerID == pairing.ownerID
    }
    setup?.loading = true
    setup?.applying = true
    refresh()
    // Odpověď se uloží po namapování, aby ji zavření okna během stahování neztratilo.
    let answer = {
      if !current.local.isEmpty {
        UserDefaults.standard.set(true, forKey: FolderDialogs.transferOfferKey(pairing, owner: pairing.ownerID!))
      }
    }
    Task { @MainActor in
      let folders = CloudFolders.shared
      if let root = current.root {
        // Složky mezitím namapované jinde se nepřepisují.
        let eligible = Set(FolderDialogs.unmappedFolders(folders).compactMap(\.cloudFolderID))
        let unmapped = current.unmapped.filter { $0.cloudFolderID.map(eligible.contains) ?? false }
        do {
          if !unmapped.isEmpty { try FolderDialogs.assign(unmapped, root: root, folders: folders) }
          FolderDialogs.cloudRoot = root
        } catch {
          // Okno zavřené během uplatnění chybu jinak nezobrazí.
          if setup == nil {
            showError(error.localizedDescription)
            return
          }
          setup?.loading = false
          setup?.applying = false
          setup?.error = error.localizedDescription
          refresh()
          return
        }
        answer()
        NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
        await folders.refresh(library.connection)
      }
      answer()
      finishSetup(answered: true)
      if !chosen.isEmpty, samePairing() { await FolderDialogs.move(chosen, confirm: false, pairing: pairing.id) }
    }
  }
  private func celebrate() {
    guard !isExportingDesign, let layer = window?.contentView?.layer, let heroLayer = hero.layer else { return }
    let pop = CAKeyframeAnimation(keyPath: "transform.scale")
    pop.values = [0.4, 1.25, 0.95, 1]
    pop.keyTimes = [0, 0.45, 0.75, 1]
    pop.duration = 0.55
    heroLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
    heroLayer.position = CGPoint(x: hero.frame.midX, y: hero.frame.midY)
    heroLayer.add(pop, forKey: "pop")
    let emitter = CAEmitterLayer()
    emitter.emitterPosition = CGPoint(x: layer.bounds.midX, y: layer.bounds.maxY + 10)
    emitter.emitterShape = .line
    emitter.emitterSize = CGSize(width: layer.bounds.width, height: 1)
    let colors: [NSColor] = [.systemGreen, .systemYellow, .systemPink, .systemBlue, .systemOrange, AppPalette.accent]
    emitter.emitterCells = colors.map { color in
      let cell = CAEmitterCell()
      cell.birthRate = 9
      cell.lifetime = 4
      cell.velocity = 160
      cell.velocityRange = 60
      cell.emissionLongitude = -.pi / 2
      cell.emissionRange = .pi / 5
      cell.spin = 3
      cell.spinRange = 5
      cell.yAcceleration = -180
      cell.scale = 0.6
      cell.scaleRange = 0.3
      cell.color = color.cgColor
      cell.contents = confettiPiece()
      return cell
    }
    layer.addSublayer(emitter)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { emitter.birthRate = 0 }
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { emitter.removeFromSuperlayer() }
  }
  private func confettiPiece() -> CGImage? {
    let size = CGSize(width: 12, height: 7)
    guard
      let ctx = CGContext(
        data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fill(CGRect(origin: .zero, size: size))
    return ctx.makeImage()
  }
  @objc private func connect() {
    window?.makeFirstResponder(nil)
    Task { @MainActor in
      do {
        // Nové párování po odvolání: staré pověření zmizí, složky a fronta zůstávají.
        if library.needsRepair { try library.forgetConnection() }
        try await library.startPairing(endpoint: library.endpoint, name: Host.current().localizedName ?? "Mac")
        openBrowser()
      } catch {
        library.lastError = (error as? CloudFailure)?.message ?? L("Připojení se nezdařilo. Zkus to později znovu.")
      }
      refresh()
    }
  }
  @objc private func openBrowser() {
    guard let c = library.connection, let endpoint = CloudEndpoint(c.endpoint) else { return }
    let url = c.ownerID == nil ? CloudLibrary.browserURL(c) : endpoint.path("/library")
    if let url { NSWorkspace.shared.open(url) }
  }
  @objc private func openPlan() { if let url = SyncBlockNotice.planURL(library) { NSWorkspace.shared.open(url) } }
  @objc private func disconnect() { _ = disconnectMac() }
  /// Odpojí Mac a cloudové složky převede na lokální; volá i dialog Používat jen lokálně. Vrací chybu.
  @discardableResult func disconnectMac() -> String? {
    let previous = library.connection
    do {
      try library.forgetConnection()
      TemplateDefaults.shared.forgetAccount()
      // Cloudové složky po odhlášení zůstávají jako lokální, nic se nemaže.
      if let owner = previous?.ownerID, let origin = previous?.endpoint {
        rememberMoved(try CloudFolders.shared.convertToLocal(owner: owner, origin: origin))
      }
    } catch {
      library.lastError = error.localizedDescription
      refresh()
      return error.localizedDescription
    }
    refresh()
    return nil
  }
  @objc private func cancelPending() {
    Task { @MainActor in
      do { try await library.cancelPairing() } catch {
        library.lastError =
          (error as? CloudFailure)?.message
          ?? L("Párování nelze zrušit. Můžeš zapomenout místní připojení; nedokončené párování vyprší.")
      }
      refresh()
    }
  }
  @objc private func resolveParked() {
    Task { @MainActor in
      FolderDialogs.resolveParked(library: library)
      refresh()
    }
  }
  @objc private func resolveHeld() {
    Task { @MainActor in
      await FolderDialogs.resolveHeld(manual: true)
      refresh()
    }
  }
  @objc private func sync() {
    library.retryNow()
    Task { @MainActor in await library.sync() }
  }
  func windowWillClose(_ notification: Notification) {
    // Zavření okna během výběru znamená Teď ne; jen načítání se nepočítá jako odpověď.
    if let setup {
      if setup.loading { self.setup = nil } else { MainActor.assumeIsolated { finishSetup(answered: false) } }
    }
    timer?.invalidate()
    timer = nil
    spinner.stopAnimation(nil)
  }
}
