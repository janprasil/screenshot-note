import AppKit
import CoreImage
import ScreenshotNoteLink

/// QR kód s ostrými moduly v zadané velikosti bodů.
func linkQRImage(_ text: String, side: CGFloat) -> NSImage? {
  guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
  filter.setValue(Data(text.utf8), forKey: "inputMessage")
  filter.setValue("M", forKey: "inputCorrectionLevel")
  guard let code = filter.outputImage, code.extent.width > 0 else { return nil }
  // Celočíselné zvětšení bez vyhlazení, ať čtečka vidí ostré hrany.
  let scale = max(1, floor(side * 2 / code.extent.width))
  let scaled = code.samplingNearest().transformed(by: CGAffineTransform(scaleX: scale, y: scale))
  guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
  return NSImage(cgImage: cg, size: NSSize(width: side, height: side))
}

/// Řádky seznamu odshora.
private final class LinkDeviceRows: NSView { override var isFlipped: Bool { true } }

/// Okno iPhonů: seznam spárovaných, nebo párování (QR pozvánka a ověřovací kód); vždy se stavem oprávnění Místní síť.
/// Bez spárovaného iPhonu se otevře rovnou párování.
final class LinkPairingWindow: NSObject, NSWindowDelegate {
  static let localNetworkSettings = URL(
    string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!
  private(set) var window: NSWindow?
  private let session: LinkPairingSession
  private var content = NSView()
  private var network = NSView()
  private var title = NSTextField(), subtitle = NSTextField()
  /// Tlačítko zpět na seznam pod párováním; jen když nějaký iPhone spárovaný je.
  private var back: NSButton?
  /// Seznam, nebo párování.
  private var pairing = false
  private var countdown: NSTextField?
  private var timer: Timer?
  private var activation: NSObjectProtocol?
  private var devicesObserver: NSObjectProtocol?
  /// Pevný seznam pro export designu.
  private var previewDevices: [LinkDeviceStatus]?
  private var previewDenied = false
  /// Stav sítě, který banner právě ukazuje.
  private var shownDenied = false
  /// Při párování platí stav relace, jinak stav hostu.
  private var localNetworkDenied: Bool {
    previewDevices != nil ? previewDenied : pairing ? session.localNetworkDenied : session.host.localNetworkDenied
  }
  private var devices: [LinkDeviceStatus] { previewDevices ?? session.host.deviceStatuses }

  init(host: LinkHost = LinkHost.shared) { session = LinkPairingSession(host: host) }

  /// `preview` ukáže pevný stav bez párování (export designu).
  func show(preview: (state: LinkPairingState, denied: Bool, devices: [LinkDeviceStatus])? = nil) {
    if let window, window.isVisible, preview == nil {
      presentAppWindow(window)
      return
    }
    let w = ScreenshotPanel(
      contentRect: NSRect(x: 0, y: 0, width: 560, height: 560), styleMask: [.titled, .closable, .nonactivatingPanel],
      backing: .buffered, defer: false)
    w.title = L("iPhony")
    w.isReleasedWhenClosed = false
    w.delegate = self
    // Párovací kód se nesmí dostat do záznamu ani sdílení obrazovky.
    w.sharingType = .none
    let view = installDesignRoot(w, headerHeight: 96)
    title = designLabel("", NSRect(x: 28, y: 498, width: 440, height: 31), size: 24, weight: .semibold)
    view.addSubview(title)
    subtitle = designLabel("", NSRect(x: 28, y: 474, width: 440, height: 20), size: 12, color: AppPalette.secondary)
    view.addSubview(subtitle)
    content = NSView(frame: NSRect(x: 0, y: 150, width: 560, height: 314))
    view.addSubview(content)
    network = NSView(frame: NSRect(x: 0, y: 62, width: 560, height: 80))
    view.addSubview(network)
    view.addSubview(
      designLabel(
        L("Spojení jen v místní síti, šifrované."), NSRect(x: 28, y: 22, width: 330, height: 20), size: 11,
        color: AppPalette.secondary))
    let back = styledButton(
      L("Spárované iPhony"), symbol: "chevron.left", role: .quiet, frame: NSRect(x: 362, y: 16, width: 170, height: 32),
      target: self, action: #selector(showList))
    view.addSubview(back)
    self.back = back
    window = w
    session.onChange = { [weak self] in self?.render() }
    if let preview {
      previewDevices = preview.devices
      previewDenied = preview.denied
      pairing = preview.state != .idle
      session.preview(preview.state, localNetworkDenied: preview.denied)
      render()
      presentAppWindow(w)
      return
    }
    pairing = false
    if devices.isEmpty { startPairing() }
    devicesObserver = NotificationCenter.default.addObserver(forName: .linkDevicesChanged, object: nil, queue: .main) {
      [weak self] _ in self?.devicesChanged()
    }
    // Po návratu z Nastavení systému zkusí listener znovu.
    activation = NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      self?.retryListenerIfDenied()
    }
    timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      guard let self else { return }
      session.tick()
      updateCountdown()
      // Seznam nemá pozorovatele sítě; banner obnoví při změně stavu hostu.
      if localNetworkDenied != shownDenied { renderNetwork() }
    }
    render()
    presentAppWindow(w)
  }

  /// Panel nemusí appku aktivovat; i návrat do něj zkusí listener znovu.
  func windowDidBecomeKey(_ notification: Notification) {
    retryListenerIfDenied()
  }

  func windowWillClose(_ notification: Notification) {
    timer?.invalidate()
    timer = nil
    if let activation {
      NotificationCenter.default.removeObserver(activation)
      self.activation = nil
    }
    if let devicesObserver {
      NotificationCenter.default.removeObserver(devicesObserver)
      self.devicesObserver = nil
    }
    session.onChange = nil
    session.close()
    window = nil
  }

  private func retryListenerIfDenied() {
    guard localNetworkDenied else { return }
    session.host.restartListener()
    renderNetwork()
  }

  // MARK: Režimy

  private func startPairing() {
    pairing = true
    session.start()
    render()
  }

  /// Zpět na seznam; rozběhnutá pozvánka končí.
  @objc private func showList() {
    guard previewDevices == nil else { return }
    session.close()
    if devices.isEmpty {
      startPairing()
      return
    }
    pairing = false
    render()
  }

  /// Po odebrání posledního iPhonu zbývá jen párování.
  private func devicesChanged() {
    if !pairing && devices.isEmpty {
      startPairing()
      return
    }
    render()
  }

  // MARK: Vykreslení

  private func render() {
    content.subviews.forEach { $0.removeFromSuperview() }
    countdown = nil
    title.stringValue = pairing ? L("Spárovat iPhone") : L("iPhony")
    subtitle.stringValue =
      pairing ? L("Spojení s appkou Screenshot Note pro iPhone.") : L("iPhony spárované s tímto Macem.")
    back?.isHidden = !pairing || devices.isEmpty
    defer { renderNetwork() }
    guard pairing else {
      renderDevices()
      return
    }
    switch session.state {
    case .idle: break
    case .invite(let invite): renderInvite(invite)
    case .confirm(let r): renderConfirm(r, busy: false)
    case .confirming(let r): renderConfirm(r, busy: true)
    case .paired(let name):
      renderResult(
        symbol: "checkmark.circle.fill", tint: AppPalette.success, title: LF("„%@“ je spárovaný.", name),
        detail: L("iPhone se k Macu připojí sám, když jsou poblíž."), button: L("Hotovo"), action: #selector(showList))
    case .ended(let reason):
      let (symbol, title, detail): (String, String, String)
      switch reason {
      case .expired:
        (symbol, title, detail) = ("clock", L("Kód vypršel"), L("Vytvoř nový kód a naskenuj ho iPhonem do 5 minut."))
      case .declined:
        (symbol, title, detail) = (
          "xmark.circle", L("Párování odmítnuto"),
          L("iPhone se nespároval. Pokud to byl tvůj iPhone, zkus to znovu s novým kódem.")
        )
      case .interrupted:
        (symbol, title, detail) = (
          "exclamationmark.triangle", L("Párování se přerušilo"),
          L("iPhone se odpojil dřív, než párování skončilo. Zkus to znovu s novým kódem.")
        )
      case .unavailable:
        (symbol, title, detail) = (
          "wifi.exclamationmark", L("Mac teď nepřijímá spojení"),
          L("Spojení pro iPhone se nepodařilo spustit. Zkus to znovu s novým kódem.")
        )
      case .saveFailed:
        (symbol, title, detail) = (
          "key", L("Klíč se nepodařilo uložit"),
          L("Klíčenka spárování neuložila, iPhone spárovaný není. Zkus to znovu s novým kódem.")
        )
      }
      renderResult(
        symbol: symbol, tint: AppPalette.accent, title: title, detail: detail, button: L("Nový kód"),
        action: #selector(newCode))
    }
  }

  /// Spárované iPhony s posledním spojením, odebráním a přidáním dalšího.
  private func renderDevices() {
    let devices = self.devices
    let box = DesignSurface(frame: NSRect(x: 28, y: 150, width: 504, height: 132), fill: AppPalette.paper, radius: 10)
    box.border = AppPalette.stroke
    content.addSubview(box)
    // Nastavení vzdálených snímků platí pro všechny iPhony.
    for (i, (title, detail, on, action)) in [
      (
        L("Potvrzovat každý vzdálený snímek"),
        L("Před snímkem z iPhonu se na Macu zeptám. Do povolení iPhone neuvidí ani náhledy displejů."),
        RemoteSettings.confirmEach, #selector(toggleConfirm(_:))
      ),
      (
        L("Zvuk závěrky"), L("Indikátor v rohu obrazovky se ukáže vždy."), RemoteSettings.shutterSound,
        #selector(toggleSound(_:))
      ),
    ].enumerated() {
      let y: CGFloat = i == 0 ? 100 : 56
      content.addSubview(designLabel(title, NSRect(x: 28, y: y + 18, width: 420, height: 18), weight: .medium))
      content.addSubview(
        designLabel(detail, NSRect(x: 28, y: y, width: 420, height: 16), size: 11, color: AppPalette.secondary))
      let toggle = NSSwitch(frame: NSRect(x: 484, y: y + 4, width: 48, height: 28))
      toggle.state = on ? .on : .off
      toggle.target = self
      toggle.action = action
      toggle.setAccessibilityLabel(title)
      content.addSubview(toggle)
    }
    content.addSubview(
      styledButton(
        L("Přidat iPhone"), symbol: "plus", role: .primary, frame: NSRect(x: 28, y: 12, width: 170, height: 34),
        target: self, action: #selector(addPhone)))
    let rowHeight: CGFloat = 42
    let scroll = NSScrollView(frame: NSRect(x: 1, y: 1, width: 502, height: 130))
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = devices.count > 3
    scroll.autohidesScrollers = true
    let doc = LinkDeviceRows(
      frame: NSRect(x: 0, y: 0, width: 502, height: max(130, rowHeight * CGFloat(devices.count))))
    for (i, d) in devices.enumerated() {
      let y = rowHeight * CGFloat(i)
      let name = designLabel(d.name, NSRect(x: 13, y: y + 11, width: 220, height: 20), size: 13, weight: .medium)
      doc.addSubview(name)
      let (text, color) = detail(d)
      doc.addSubview(designLabel(text, NSRect(x: 240, y: y + 11, width: 166, height: 20), size: 12, color: color))
      let remove = styledButton(
        L("Odebrat"), role: .quiet, frame: NSRect(x: 410, y: y + 5, width: 84, height: 32), target: self,
        action: #selector(removeDevice(_:)))
      remove.identifier = NSUserInterfaceItemIdentifier(d.id.uuidString)
      remove.setAccessibilityLabel(LF("Odebrat „%@“", d.name))
      doc.addSubview(remove)
      if i < devices.count - 1 {
        let line = NSBox(frame: NSRect(x: 13, y: y + rowHeight - 1, width: 476, height: 1))
        line.boxType = .separator
        doc.addSubview(line)
      }
    }
    scroll.documentView = doc
    box.addSubview(scroll)
  }

  /// Stav vpravo od jména: nesouhlas verzí, spojení teď, nebo kdy naposledy.
  private func detail(_ d: LinkDeviceStatus) -> (String, NSColor) {
    // Živé spojení platí víc než starší nesouhlas verzí.
    if d.connected { return (L("připojený teď"), AppPalette.success) }
    switch d.outdated {
    case .macApp?: return (L("Aktualizuj appku na Macu"), .systemOrange)
    case .phoneApp?: return (L("Aktualizuj appku na iPhonu"), .systemOrange)
    case .unknown?: return (L("Aktualizuj obě appky"), .systemOrange)
    case nil: break
    }
    guard let seen = d.lastSeen else { return (LF("spárovaný %@", Self.day(d.pairedAt)), AppPalette.secondary) }
    return (
      LF(
        "naposledy %@",
        Calendar.current.isDateInToday(seen)
          ? seen.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(Self.locale)) : Self.day(seen)),
      AppPalette.secondary
    )
  }

  /// Data v jazyce appky, ne systému.
  private static var locale: Locale { Locale(identifier: AppLanguage.current) }
  private static func day(_ date: Date) -> String { date.formatted(Date.FormatStyle().day().month().locale(locale)) }

  private func renderInvite(_ invite: PairingInvite) {
    let frame = DesignSurface(frame: NSRect(x: 28, y: 40, width: 232, height: 232), fill: .white, radius: 12)
    frame.border = AppPalette.stroke
    content.addSubview(frame)
    let qr = NSImageView(frame: NSRect(x: 12, y: 12, width: 208, height: 208))
    qr.imageScaling = .scaleNone
    qr.image = linkQRImage(invite.url.absoluteString, side: 208)
    qr.setAccessibilityLabel(L("QR kód pro spárování"))
    frame.addSubview(qr)
    content.addSubview(
      designLabel(
        L("Naskenuj kód iPhonem"), NSRect(x: 284, y: 236, width: 248, height: 24), size: 16, weight: .semibold))
    content.addSubview(
      wrapping(
        L("V appce Screenshot Note na iPhonu zvol Přidat Mac a naskenuj tento kód."),
        NSRect(x: 284, y: 166, width: 248, height: 62), size: 13))
    content.addSubview(
      wrapping(
        L("Kód platí 5 minut a jen pro jedno spárování."), NSRect(x: 284, y: 124, width: 248, height: 34), size: 11,
        color: AppPalette.secondary))
    let left = designLabel(
      "", NSRect(x: 284, y: 94, width: 248, height: 20), size: 12, weight: .medium, color: AppPalette.accent)
    content.addSubview(left)
    countdown = left
    updateCountdown()
    // iPhone mohl kód načíst, ale Mac nenašel; nový kód jde vytvořit hned.
    content.addSubview(
      styledButton(
        L("Nový kód"), symbol: "arrow.clockwise", role: .quiet, frame: NSRect(x: 280, y: 40, width: 130, height: 32),
        target: self, action: #selector(newCode)))
  }

  private func renderConfirm(_ r: LinkPairingRequest, busy: Bool) {
    let card = DesignSurface(frame: NSRect(x: 28, y: 30, width: 504, height: 254), fill: AppPalette.paper, radius: 12)
    card.border = AppPalette.stroke
    content.addSubview(card)
    card.addSubview(
      designLabel(
        LF("Spárovat „%@“?", r.phoneName), NSRect(x: 20, y: 206, width: 464, height: 28), size: 20, weight: .semibold))
    card.addSubview(
      wrapping(
        L(
          "Zkontroluj, že iPhone ukazuje stejný kód. Spáruj jen svůj iPhone: spárovaný iPhone se k tomuto Macu připojí bez dalšího potvrzení."
        ), NSRect(x: 20, y: 140, width: 464, height: 58), size: 13, color: AppPalette.secondary))
    let code = designLabel("", NSRect(x: 20, y: 84, width: 464, height: 44))
    code.attributedStringValue = NSAttributedString(
      string: r.code,
      attributes: [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 32, weight: .semibold), .foregroundColor: AppPalette.accent,
        .kern: 4,
      ])
    code.setAccessibilityLabel(LF("Ověřovací kód %@", r.code))
    card.addSubview(code)
    if busy {
      card.addSubview(
        designLabel(
          L("Potvrď stejný kód i na iPhonu, pak se párování dokončí."), NSRect(x: 20, y: 26, width: 464, height: 20),
          size: 12, color: AppPalette.secondary))
    } else {
      card.addSubview(
        styledButton(
          L("Odmítnout"), frame: NSRect(x: 226, y: 18, width: 120, height: 34), target: self, action: #selector(decline)
        ))
      let confirm = styledButton(
        L("Potvrdit"), role: .primary, frame: NSRect(x: 356, y: 18, width: 128, height: 34), target: self,
        action: #selector(confirm))
      card.addSubview(confirm)
    }
  }

  private func renderResult(
    symbol: String, tint: NSColor, title: String, detail: String, button: String, action: Selector
  ) {
    let icon = NSImageView(frame: NSRect(x: 28, y: 230, width: 36, height: 36))
    icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(
      .init(pointSize: 30, weight: .regular))
    icon.contentTintColor = tint
    content.addSubview(icon)
    content.addSubview(designLabel(title, NSRect(x: 76, y: 236, width: 456, height: 26), size: 18, weight: .semibold))
    content.addSubview(
      wrapping(detail, NSRect(x: 76, y: 176, width: 456, height: 52), size: 13, color: AppPalette.secondary))
    content.addSubview(
      styledButton(
        button, role: .primary, frame: NSRect(x: 76, y: 126, width: 150, height: 34), target: self, action: action))
  }

  /// Vysvětlení oprávnění Místní síť; po zamítnutí s cestou do Nastavení systému.
  private func renderNetwork() {
    network.subviews.forEach { $0.removeFromSuperview() }
    // Oprávnění Místní síť má macOS až od verze 15.
    guard #available(macOS 15, *) else { return }
    // Mimo párování sleduje stav přímo host.
    let denied = localNetworkDenied
    shownDenied = denied
    let box = DesignSurface(
      frame: NSRect(x: 28, y: 0, width: 504, height: 80),
      fill: denied ? NSColor.systemOrange.withAlphaComponent(0.12) : AppPalette.paper, radius: 10)
    box.border = denied ? NSColor.systemOrange.withAlphaComponent(0.5) : AppPalette.stroke
    network.addSubview(box)
    let icon = NSImageView(frame: NSRect(x: 14, y: denied ? 47 : 37, width: 20, height: 20))
    icon.image = NSImage(
      systemSymbolName: denied ? "exclamationmark.triangle.fill" : "network", accessibilityDescription: nil)
    icon.contentTintColor = denied ? .systemOrange : AppPalette.accent
    box.addSubview(icon)
    if denied {
      box.addSubview(
        designLabel(
          L("Přístup k místní síti je zamítnutý"), NSRect(x: 44, y: 48, width: 280, height: 18), size: 13,
          weight: .semibold))
      box.addSubview(
        wrapping(
          L("Povol Screenshot Note v Nastavení systému › Soukromí a zabezpečení › Místní síť."),
          NSRect(x: 44, y: 12, width: 280, height: 32), size: 11, color: AppPalette.secondary))
      box.addSubview(
        styledButton(
          L("Otevřít Nastavení…"), frame: NSRect(x: 336, y: 23, width: 154, height: 34), target: self,
          action: #selector(openNetworkSettings)))
    } else {
      box.addSubview(
        wrapping(
          L("Při prvním párování se macOS zeptá na přístup k místní síti. Povol ho, jinak iPhone tenhle Mac nenajde."),
          NSRect(x: 44, y: 20, width: 446, height: 36), size: 12, color: AppPalette.secondary))
    }
  }

  private func wrapping(_ text: String, _ frame: NSRect, size: CGFloat, color: NSColor = .labelColor) -> NSTextField {
    let f = NSTextField(wrappingLabelWithString: text)
    f.frame = frame
    f.font = .systemFont(ofSize: size)
    f.textColor = color
    return f
  }

  private func updateCountdown() {
    guard let countdown, case .invite(let invite) = session.state else { return }
    let left = max(0, Int(invite.expiresAt.timeIntervalSinceNow.rounded(.up)))
    countdown.stringValue = LF("Platí ještě %@", String(format: "%d:%02d", left / 60, left % 60))
  }

  // MARK: Akce

  @objc private func confirm() { session.confirm() }
  @objc private func decline() { session.decline() }
  @objc private func newCode() { session.newInvite() }
  @objc private func addPhone() { startPairing() }
  @objc private func toggleConfirm(_ sender: NSSwitch) { RemoteSettings.confirmEach = sender.state == .on }
  @objc private func toggleSound(_ sender: NSSwitch) { RemoteSettings.shutterSound = sender.state == .on }
  @objc private func openNetworkSettings() { NSWorkspace.shared.open(Self.localNetworkSettings) }

  @objc private func removeDevice(_ sender: NSButton) {
    guard previewDevices == nil, let raw = sender.identifier?.rawValue, let id = UUID(uuidString: raw), let window,
      let device = session.host.deviceStatuses.first(where: { $0.id == id })
    else { return }
    let alert = NSAlert()
    alert.messageText = LF("Odebrat „%@“?", device.name)
    alert.informativeText = L("iPhone se hned odpojí. Pro další spojení s tímto Macem ho bude potřeba znovu spárovat.")
    alert.addButton(withTitle: L("Odebrat"))
    alert.addButton(withTitle: L("Zrušit"))
    alert.beginSheetModal(for: window) { [weak self] response in
      guard response == .alertFirstButtonReturn, let self, let window = self.window else { return }
      // Odebraný iPhone přijde i o dočasné povolení snímků.
      RemoteHUD.shared.forget(id)
      if self.session.host.revoke(id) { return }
      let failed = NSAlert()
      failed.messageText = L("Klíč se nepodařilo odebrat z Klíčenky")
      failed.informativeText = L(
        "iPhone je odpojený, ale po restartu appky se může znovu připojit. Zkus ho odebrat znovu.")
      failed.beginSheetModal(for: window)
    }
  }
}
