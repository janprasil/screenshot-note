import AppKit
import CoreImage
import ScreenshotNoteLink

/// QR code with sharp modules at the given size in points.
func linkQRImage(_ text: String, side: CGFloat) -> NSImage? {
  guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
  filter.setValue(Data(text.utf8), forKey: "inputMessage")
  filter.setValue("M", forKey: "inputCorrectionLevel")
  guard let code = filter.outputImage, code.extent.width > 0 else { return nil }
  // Integer scaling without smoothing, so the reader sees sharp edges.
  let scale = max(1, floor(side * 2 / code.extent.width))
  let scaled = code.samplingNearest().transformed(by: CGAffineTransform(scaleX: scale, y: scale))
  guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
  return NSImage(cgImage: cg, size: NSSize(width: side, height: side))
}

/// List rows from the top.
private final class LinkDeviceRows: NSView { override var isFlipped: Bool { true } }

/// iPhones window: the list of paired ones, or pairing (QR invite and verification code); always with the Local Network permission state.
/// Without a paired iPhone it opens straight into pairing.
final class LinkPairingWindow: NSObject, NSWindowDelegate {
  static let localNetworkSettings = URL(
    string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!
  private(set) var window: NSWindow?
  private let session: LinkPairingSession
  private var content = NSView()
  private var network = NSView()
  private var title = NSTextField(), subtitle = NSTextField()
  /// Button back to the list below pairing; only when some iPhone is paired.
  private var back: NSButton?
  /// List or pairing.
  private var pairing = false
  private var countdown: NSTextField?
  private var timer: Timer?
  private var activation: NSObjectProtocol?
  private var devicesObserver: NSObjectProtocol?
  /// Fixed list for the design export.
  private var previewDevices: [LinkDeviceStatus]?
  private var previewDenied = false
  /// Network state the banner shows now.
  private var shownDenied = false
  /// During pairing the session state applies, otherwise the host state.
  private var localNetworkDenied: Bool {
    previewDevices != nil ? previewDenied : pairing ? session.localNetworkDenied : session.host.localNetworkDenied
  }
  private var devices: [LinkDeviceStatus] { previewDevices ?? session.host.deviceStatuses }

  init(host: LinkHost = LinkHost.shared) { session = LinkPairingSession(host: host) }

  /// `preview` shows a fixed state without pairing (design export).
  func show(preview: (state: LinkPairingState, denied: Bool, devices: [LinkDeviceStatus])? = nil) {
    if let window, window.isVisible, preview == nil {
      presentAppWindow(window)
      return
    }
    let w = ScreenshotPanel(
      contentRect: NSRect(x: 0, y: 0, width: 560, height: 560), styleMask: [.titled, .closable, .nonactivatingPanel],
      backing: .buffered, defer: false)
    w.title = L("link.pairing.iphones")
    w.isReleasedWhenClosed = false
    w.delegate = self
    // The pairing code must not get into a recording or screen sharing.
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
        L("link.pairing.localNetworkOnlyEncrypted"), NSRect(x: 28, y: 22, width: 330, height: 20), size: 11,
        color: AppPalette.secondary))
    let back = styledButton(
      L("link.pairing.pairedIphones"), symbol: "chevron.left", role: .quiet,
      frame: NSRect(x: 362, y: 16, width: 170, height: 32),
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
    // Retries the listener after returning from System Settings.
    activation = NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      self?.retryListenerIfDenied()
    }
    timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      guard let self else { return }
      session.tick()
      updateCountdown()
      // The list has no network observer; refreshes the banner when the host state changes.
      if localNetworkDenied != shownDenied { renderNetwork() }
    }
    render()
    presentAppWindow(w)
  }

  /// The panel need not activate the app; returning to it also retries the listener.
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

  // MARK: Modes

  private func startPairing() {
    pairing = true
    session.start()
    render()
  }

  /// Back to the list; a running invite ends.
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

  /// After the last iPhone is removed, only pairing is left.
  private func devicesChanged() {
    if !pairing && devices.isEmpty {
      startPairing()
      return
    }
    render()
  }

  // MARK: Rendering

  private func render() {
    content.subviews.forEach { $0.removeFromSuperview() }
    countdown = nil
    title.stringValue = pairing ? L("link.pairing.pairIphone") : L("link.pairing.iphones")
    subtitle.stringValue =
      pairing ? L("link.pairing.connectionScreenshotNoteIphone") : L("link.pairing.iphonesPairedMac")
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
        symbol: "checkmark.circle.fill", tint: AppPalette.success, title: LF("link.pairing.devicePaired", name),
        detail: L("link.pairing.iphoneConnectsMacOwn"), button: L("common.done"), action: #selector(showList))
    case .ended(let reason):
      let (symbol, title, detail): (String, String, String)
      switch reason {
      case .expired:
        (symbol, title, detail) = ("clock", L("link.pairing.codeExpired"), L("link.pairing.createNewCodeScan"))
      case .declined:
        (symbol, title, detail) = (
          "xmark.circle", L("link.pairing.pairingDeclined"),
          L("link.pairing.iphoneNotPairedYours")
        )
      case .interrupted:
        (symbol, title, detail) = (
          "exclamationmark.triangle", L("link.pairing.pairingInterrupted"),
          L("link.pairing.iphoneDisconnectedBeforePairing")
        )
      case .unavailable:
        (symbol, title, detail) = (
          "wifi.exclamationmark", L("link.pairing.macIsntAcceptingConnections"),
          L("link.pairing.iphoneConnectionCouldntStart")
        )
      case .saveFailed:
        (symbol, title, detail) = (
          "key", L("link.pairing.couldntSaveKey"),
          L("link.pairing.keychainDidntSavePairing")
        )
      }
      renderResult(
        symbol: symbol, tint: AppPalette.accent, title: title, detail: detail, button: L("link.pairing.newCode"),
        action: #selector(newCode))
    }
  }

  /// Paired iPhones with the last connection, removal and adding another.
  private func renderDevices() {
    let devices = self.devices
    let box = DesignSurface(frame: NSRect(x: 28, y: 150, width: 504, height: 132), fill: AppPalette.paper, radius: 10)
    box.border = AppPalette.stroke
    content.addSubview(box)
    // Remote screenshot settings apply to all iPhones.
    for (i, (title, detail, on, action)) in [
      (
        L("link.pairing.confirmEveryRemoteShot"),
        L("link.pairing.askMacBeforeEach"),
        RemoteSettings.confirmEach, #selector(toggleConfirm(_:))
      ),
      (
        L("link.pairing.shutterSound"), L("link.pairing.indicatorScreenCornerAlways"), RemoteSettings.shutterSound,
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
        L("link.pairing.addIphone"), symbol: "plus", role: .primary,
        frame: NSRect(x: 28, y: 12, width: 170, height: 34),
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
        L("link.pairing.remove"), role: .quiet, frame: NSRect(x: 410, y: y + 5, width: 84, height: 32), target: self,
        action: #selector(removeDevice(_:)))
      remove.identifier = NSUserInterfaceItemIdentifier(d.id.uuidString)
      remove.setAccessibilityLabel(LF("link.pairing.removeNamed", d.name))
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

  /// State right of the name: version mismatch, connected now, or when last seen.
  private func detail(_ d: LinkDeviceStatus) -> (String, NSColor) {
    // A live connection counts more than an older version mismatch.
    if d.connected { return (L("link.pairing.connectedNow"), AppPalette.success) }
    switch d.outdated {
    case .macApp?: return (L("link.pairing.updateMacApp"), .systemOrange)
    case .phoneApp?: return (L("link.pairing.updateIphoneApp"), .systemOrange)
    case .unknown?: return (L("link.pairing.updateBothApps"), .systemOrange)
    case nil: break
    }
    guard let seen = d.lastSeen else {
      return (LF("link.pairing.pairedOn", Self.day(d.pairedAt)), AppPalette.secondary)
    }
    return (
      LF(
        "link.pairing.lastSeen",
        Calendar.current.isDateInToday(seen)
          ? seen.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(Self.locale)) : Self.day(seen)),
      AppPalette.secondary
    )
  }

  /// Dates in the app language, not the system one.
  private static var locale: Locale { Locale(identifier: AppLanguage.current) }
  private static func day(_ date: Date) -> String { date.formatted(Date.FormatStyle().day().month().locale(locale)) }

  private func renderInvite(_ invite: PairingInvite) {
    let frame = DesignSurface(frame: NSRect(x: 28, y: 40, width: 232, height: 232), fill: .white, radius: 12)
    frame.border = AppPalette.stroke
    content.addSubview(frame)
    let qr = NSImageView(frame: NSRect(x: 12, y: 12, width: 208, height: 208))
    qr.imageScaling = .scaleNone
    qr.image = linkQRImage(invite.url.absoluteString, side: 208)
    qr.setAccessibilityLabel(L("link.pairing.pairingQrCode"))
    frame.addSubview(qr)
    content.addSubview(
      designLabel(
        L("link.pairing.scanCodeIphone"), NSRect(x: 284, y: 236, width: 248, height: 24), size: 16, weight: .semibold))
    content.addSubview(
      wrapping(
        L("link.pairing.screenshotNoteIphoneChoose"),
        NSRect(x: 284, y: 166, width: 248, height: 62), size: 13))
    content.addSubview(
      wrapping(
        L("link.pairing.codeValid5Minutes"), NSRect(x: 284, y: 124, width: 248, height: 34), size: 11,
        color: AppPalette.secondary))
    let left = designLabel(
      "", NSRect(x: 284, y: 94, width: 248, height: 20), size: 12, weight: .medium, color: AppPalette.accent)
    content.addSubview(left)
    countdown = left
    updateCountdown()
    // The iPhone may have read the code but the Mac did not find it; a new code can be created right away.
    content.addSubview(
      styledButton(
        L("link.pairing.newCode"), symbol: "arrow.clockwise", role: .quiet,
        frame: NSRect(x: 280, y: 40, width: 130, height: 32),
        target: self, action: #selector(newCode)))
  }

  private func renderConfirm(_ r: LinkPairingRequest, busy: Bool) {
    let card = DesignSurface(frame: NSRect(x: 28, y: 30, width: 504, height: 254), fill: AppPalette.paper, radius: 12)
    card.border = AppPalette.stroke
    content.addSubview(card)
    card.addSubview(
      designLabel(
        LF("link.pairing.pair", r.phoneName), NSRect(x: 20, y: 206, width: 464, height: 28), size: 20, weight: .semibold
      ))
    card.addSubview(
      wrapping(
        L(
          "link.pairing.checkIphoneShowsSame"
        ), NSRect(x: 20, y: 140, width: 464, height: 58), size: 13, color: AppPalette.secondary))
    let code = designLabel("", NSRect(x: 20, y: 84, width: 464, height: 44))
    code.attributedStringValue = NSAttributedString(
      string: r.code,
      attributes: [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 32, weight: .semibold), .foregroundColor: AppPalette.accent,
        .kern: 4,
      ])
    code.setAccessibilityLabel(LF("link.pairing.verificationCode", r.code))
    card.addSubview(code)
    if busy {
      card.addSubview(
        designLabel(
          L("link.pairing.confirmSameCodeIphone"), NSRect(x: 20, y: 26, width: 464, height: 20),
          size: 12, color: AppPalette.secondary))
    } else {
      card.addSubview(
        styledButton(
          L("link.decline"), frame: NSRect(x: 226, y: 18, width: 120, height: 34), target: self,
          action: #selector(decline)
        ))
      let confirm = styledButton(
        L("link.pairing.confirm"), role: .primary, frame: NSRect(x: 356, y: 18, width: 128, height: 34), target: self,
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

  /// Explains the Local Network permission; after denial with the way to System Settings.
  private func renderNetwork() {
    network.subviews.forEach { $0.removeFromSuperview() }
    // macOS has the Local Network permission only since version 15.
    guard #available(macOS 15, *) else { return }
    // Outside pairing the host tracks the state itself.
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
          L("link.pairing.localNetworkAccessDenied"), NSRect(x: 44, y: 48, width: 280, height: 18), size: 13,
          weight: .semibold))
      box.addSubview(
        wrapping(
          L("link.pairing.allowScreenshotNoteSystem"),
          NSRect(x: 44, y: 12, width: 280, height: 32), size: 11, color: AppPalette.secondary))
      box.addSubview(
        styledButton(
          L("common.openSettingsEllipsis"), frame: NSRect(x: 336, y: 23, width: 154, height: 34), target: self,
          action: #selector(openNetworkSettings)))
    } else {
      box.addSubview(
        wrapping(
          L("link.pairing.whenPairFirstTime"),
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
    countdown.stringValue = LF("link.pairing.valid", String(format: "%d:%02d", left / 60, left % 60))
  }

  // MARK: Actions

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
    alert.messageText = LF("link.pairing.removeNamedQuestion", device.name)
    alert.informativeText = L("link.pairing.iphoneDisconnectsRightAway")
    alert.addButton(withTitle: L("link.pairing.remove"))
    alert.addButton(withTitle: L("common.cancel"))
    alert.beginSheetModal(for: window) { [weak self] response in
      guard response == .alertFirstButtonReturn, let self, let window = self.window else { return }
      // A removed iPhone also loses its temporary screenshot permission.
      RemoteHUD.shared.forget(id)
      if self.session.host.revoke(id) { return }
      let failed = NSAlert()
      failed.messageText = L("link.pairing.couldntRemoveKeyKeychain")
      failed.informativeText = L(
        "link.pairing.iphoneDisconnectedButMay")
      failed.beginSheetModal(for: window)
    }
  }
}
