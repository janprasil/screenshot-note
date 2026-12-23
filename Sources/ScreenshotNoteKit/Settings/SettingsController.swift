import AppKit
import Carbon
import ServiceManagement

final class SettingsController: NSObject {
  var window: NSWindow!
  let login = NSSwitch()
  let browserBridge = NSSwitch()
  let automaticUpdates = NSSwitch()
  let captureSound = NSSwitch()
  let releaseCandidates = NSButton(checkboxWithTitle: L("settings.includeReleaseCandidates"), target: nil, action: nil)
  var hotkeys: Hotkeys
  var showGuide: (() -> Void)?
  let topicSettings = TopicSettings()
  /// The iPhone row and the pairing window only in builds with the flag.
  private lazy var linkPairing = LinkPairingWindow()
  private let phoneDetail = designLabel(
    "", NSRect(x: 78, y: 0, width: 330, height: 20), size: 11, color: AppPalette.secondary)
  init(hotkeys: Hotkeys) {
    self.hotkeys = hotkeys
    super.init()
    if LinkFeature.enabled {
      NotificationCenter.default.addObserver(forName: .linkDevicesChanged, object: nil, queue: .main) { [weak self] _ in
        self?.updatePhoneDetail()
      }
    }
  }
  func show() {
    if let w = window {
      automaticUpdates.state = Updates.shared.automaticChecks ? .on : .off
      updatePhoneDetail()
      presentAppWindow(w)
      return
    }
    // The updates row only in builds with a feed; the other rows move up.
    let updates = Updates.shared.isRunning
    let lower: CGFloat = (updates ? 82 : 0) + 82
    // The context and iPhone rows are under the hotkeys; the rows above them move up.
    let phone = LinkFeature.enabled
    let extra = lower + (phone ? 164 : 82)
    window = ScreenshotPanel(
      contentRect: NSRect(x: 0, y: 0, width: 660, height: 512 + extra),
      styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
    window.title = L("settings.settings")
    window.isReleasedWhenClosed = false
    let view = installDesignRoot(window, headerHeight: 112)
    if let icon = NSImage(contentsOfFile: Bundle.main.path(forResource: "AppIcon", ofType: "icns") ?? "") {
      let logo = NSImageView(frame: NSRect(x: 28, y: 428 + extra, width: 46, height: 46))
      logo.image = icon
      view.addSubview(logo)
    }
    view.addSubview(
      designLabel("Screenshot Note", NSRect(x: 88, y: 448 + extra, width: 500, height: 31), size: 24, weight: .semibold)
    )
    view.addSubview(
      designLabel(
        L("settings.settings") + " · "
          + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "4.1"),
        NSRect(x: 88, y: 424 + extra, width: 500, height: 22), size: 12, color: AppPalette.secondary))
    var rows: [(symbol: String, title: String, detail: String, y: CGFloat)] = [
      ("folder", L("common.folders"), L("settings.foldersHowNotesSaved"), 334 + extra),
      ("keyboard", L("common.keyboardShortcuts"), L("settings.quickAccessScreenCapture"), 252 + extra),
      ("doc.text.magnifyingglass", L("common.context"), L("settings.context.whatNotesCanHave"), 252 + lower),
      ("power", L("common.launchLogin"), L("common.keepMenuIconShortcuts"), 170 + lower),
      ("globe", L("common.browserConnection"), L("settings.chromeExtensionAttachesPage"), 88 + lower),
      ("speaker.wave.2", L("settings.captureSound"), L("settings.playsSystemSoundAfter"), 6 + lower),
    ]
    if phone { rows.append(("iphone", L("settings.iphone"), "", 334 + lower)) }
    if updates {
      rows.append(
        ("arrow.triangle.2.circlepath", L("settings.updates"), L("settings.checkNewVersionsAutomatically"), 88))
    }
    for (symbol, title, detail, y) in rows {
      let badge = DesignSurface(
        frame: NSRect(x: 28, y: y + 4, width: 38, height: 38), fill: AppPalette.accent.withAlphaComponent(0.1),
        radius: 11)
      view.addSubview(badge)
      let image = NSImageView(frame: NSRect(x: 9, y: 9, width: 20, height: 20))
      image.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
      image.contentTintColor = AppPalette.accent
      badge.addSubview(image)
      view.addSubview(designLabel(title, NSRect(x: 78, y: y + 24, width: 325, height: 23), size: 14, weight: .medium))
      if symbol == "iphone" {
        phoneDetail.frame.origin.y = y + 2
        view.addSubview(phoneDetail)
        updatePhoneDetail()
      } else {
        view.addSubview(
          designLabel(detail, NSRect(x: 78, y: y + 2, width: 330, height: 20), size: 11, color: AppPalette.secondary))
      }
    }
    if phone {
      view.addSubview(
        styledButton(
          L("settings.manageIphonesEllipsis"), frame: NSRect(x: 446, y: 342 + lower, width: 186, height: 34),
          target: self,
          action: #selector(showPhones)))
    }
    view.addSubview(
      styledButton(
        L("folders.settings.contextSettingsEllipsis"),
        frame: NSRect(x: 446, y: 260 + lower, width: 186, height: 34), target: self,
        action: #selector(editGlobalContext)))
    let topics = styledButton(
      L("common.manageEllipsis"), frame: NSRect(x: 486, y: 342 + extra, width: 146, height: 34), target: self,
      action: #selector(showTopics))
    view.addSubview(topics)
    let shortcuts = styledButton(
      L("settings.changeKeyboardShortcutsEllipsis"), frame: NSRect(x: 410, y: 260 + extra, width: 222, height: 34),
      target: self,
      action: #selector(showShortcuts))
    view.addSubview(shortcuts)
    for y in [CGFloat(318), 236].map({ $0 + extra })
      + ([CGFloat(154), 72] + (updates ? [-10] : []) + [236] + (phone ? [318] : [])).map({ $0 + lower })
    { view.addSubview(DesignDivider(NSRect(x: 78, y: y, width: 554, height: 1))) }
    login.frame = NSRect(x: 584, y: 184 + lower, width: 48, height: 28)
    login.target = self
    login.action = #selector(toggleLogin)
    login.state = SMAppService.mainApp.status == .enabled ? .on : .off
    view.addSubview(login)
    browserBridge.frame = NSRect(x: 584, y: 102 + lower, width: 48, height: 28)
    browserBridge.target = self
    browserBridge.action = #selector(toggleBrowserBridge)
    browserBridge.state = NativeHostRegistration.isEnabled ? .on : .off
    view.addSubview(browserBridge)
    captureSound.frame = NSRect(x: 584, y: 20 + lower, width: 48, height: 28)
    captureSound.target = self
    captureSound.action = #selector(toggleCaptureSound)
    captureSound.state = CaptureSound.enabled ? .on : .off
    captureSound.setAccessibilityLabel(L("settings.captureSound"))
    view.addSubview(captureSound)
    if updates {
      automaticUpdates.frame = NSRect(x: 584, y: 102, width: 48, height: 28)
      automaticUpdates.target = self
      automaticUpdates.action = #selector(toggleAutomaticUpdates)
      automaticUpdates.state = Updates.shared.automaticChecks ? .on : .off
      view.addSubview(automaticUpdates)
      releaseCandidates.frame = NSRect(x: 76, y: 62, width: 330, height: 20)
      releaseCandidates.target = self
      releaseCandidates.action = #selector(toggleReleaseCandidates)
      releaseCandidates.state = Updates.shared.releaseCandidates ? .on : .off
      view.addSubview(releaseCandidates)
    }
    view.addSubview(
      designLabel(
        L("settings.closingWindowKeepsApp"), NSRect(x: 28, y: 24, width: 300, height: 22), size: 11,
        color: AppPalette.secondary))
    view.addSubview(
      styledButton(
        L("settings.guideEllipsis"), symbol: "sparkles", role: .quiet,
        frame: NSRect(x: 342, y: 20, width: 140, height: 32),
        target: self, action: #selector(openGuide)))
    let about = styledButton(
      L("common.about"), symbol: "info.circle", role: .quiet, frame: NSRect(x: 492, y: 20, width: 140, height: 32),
      target: self, action: #selector(showAbout))
    view.addSubview(about)
    presentAppWindow(window)
  }
  @objc func openGuide() { showGuide?() }
  @objc func showPhones() { linkPairing.show() }
  private func updatePhoneDetail() {
    guard LinkFeature.enabled else { return }
    // The design export must not create a real Mac ID.
    let count = isExportingDesign ? 1 : LinkHost.shared.pairedDevices.count
    phoneDetail.stringValue = LF("settings.connectionScreenshotNoteIphone", count)
  }
  @objc func showAbout() { AboutController.shared.show() }
  @objc func toggleBrowserBridge() {
    do {
      let browsers = try NativeHostRegistration.setEnabled(browserBridge.state == .on)
      if browserBridge.state == .on && browsers == 0 {
        showError(
          L(
            "common.chromeEdgeBraveArc"
          ))
      }
    } catch { showError(error.localizedDescription) }
    browserBridge.state = NativeHostRegistration.isEnabled ? .on : .off
  }
  @objc func toggleCaptureSound() { CaptureSound.enabled = captureSound.state == .on }
  @objc func toggleAutomaticUpdates() {
    Updates.shared.automaticChecks = automaticUpdates.state == .on
    automaticUpdates.state = Updates.shared.automaticChecks ? .on : .off
  }
  @objc func toggleReleaseCandidates() { Updates.shared.releaseCandidates = releaseCandidates.state == .on }
  @objc func showShortcuts() {
    let dialog = ShortcutSettings(hotkeys: hotkeys)
    dialog.show()
  }
  @objc func showTopics() { topicSettings.show() }
  @objc func toggleLogin() {
    do {
      if login.state == .on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
      if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    } catch { showError(error.localizedDescription) }
    login.state = SMAppService.mainApp.status == .enabled ? .on : .off
  }
}
