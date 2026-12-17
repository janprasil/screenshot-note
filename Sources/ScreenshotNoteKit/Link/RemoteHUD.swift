import AppKit
import ScreenshotNoteLink

/// Settings for remote screenshots from an iPhone.
enum RemoteSettings {
  static let confirmKey = "remoteConfirmEachShot", soundKey = "remoteShutterSound"
  /// Tests swap in their own suite: the test host shares the app's bundle id and its defaults.
  static var defaults = UserDefaults.standard
  /// The Mac asks before each iPhone screenshot; off by default.
  static var confirmEach: Bool {
    get { defaults.bool(forKey: confirmKey) }
    set { defaults.set(newValue, forKey: confirmKey) }
  }
  /// Shutter sound after an iPhone screenshot; on by default.
  static var shutterSound: Bool {
    get { defaults.object(forKey: soundKey) as? Bool ?? true }
    set { defaults.set(newValue, forKey: soundKey) }
  }
}

/// Indicator in the top right corner: each iPhone screenshot and the permission question.
final class RemoteHUD: NSObject {
  static let shared = RemoteHUD()
  static let width: CGFloat = 360
  /// How long the screenshot card stays visible.
  static let shotVisible: TimeInterval = 4
  /// "Allow for 10 min".
  static let allowWindow: TimeInterval = 600
  private var panel: NSPanel?
  private var hideTimer: Timer?
  private var question: (answer: (Bool) -> Void, device: UUID, timer: Timer)?
  /// Until when the iPhone may capture without asking.
  /// Monotonic time; changing the system clock does not extend the permission.
  private(set) var allowedUntil: [UUID: TimeInterval] = [:]
  var now: () -> TimeInterval = { RemoteCaptureService.uptime() }
  /// Test: the card is not drawn on screen.
  var presents = true
  private(set) var isShowing = false

  // MARK: Confirmation

  /// Ask: confirmation is on and the iPhone has no temporary permission.
  func needsConfirmation(_ device: UUID) -> Bool {
    RemoteSettings.confirmEach && !(allowedUntil[device].map { $0 > now() } ?? false)
  }

  /// Without confirmation, or allowed for a while: yes right away. Otherwise a card with the question; no answer means no.
  func confirm(device: UUID, name: String, within: TimeInterval, answer: @escaping (Bool) -> Void) {
    guard RemoteSettings.confirmEach else {
      answer(true)
      return
    }
    if let until = allowedUntil[device], until > now() {
      answer(true)
      return
    }
    // A second question at once would hide the first; it is declined.
    guard question == nil else {
      answer(false)
      return
    }
    let timer = Self.timer(within) { [weak self] in self?.answerQuestion(false) }
    question = (answer, device, timer)
    showQuestion(name)
  }

  private func answerQuestion(_ ok: Bool, allowFor: TimeInterval? = nil) {
    guard let q = question else { return }
    q.timer.invalidate()
    question = nil
    if let allowFor { allowedUntil[q.device] = now() + allowFor }
    hide()
    q.answer(ok)
  }
  @objc private func decline() { answerQuestion(false) }
  @objc private func allow() { answerQuestion(true) }
  @objc private func allowForWhile() { answerQuestion(true, allowFor: Self.allowWindow) }

  /// A removed iPhone also loses its temporary permission.
  func forget(_ device: UUID) { allowedUntil[device] = nil }

  // MARK: Screenshot

  /// Card after a screenshot; sound per settings.
  func shot(name: String, index: Int, session: String?) {
    if RemoteSettings.shutterSound { CaptureSound.playAlways() }
    // The question has priority; the screenshot card would hide it.
    guard question == nil else { return }
    let detail = [LF("link.remote.shotSeries", index), session].compactMap { $0 }.filter { !$0.isEmpty }.joined(
      separator: " · ")
    let card = DesignSurface(
      frame: NSRect(x: 0, y: 0, width: Self.width, height: 64), fill: AppPalette.paper, radius: 14)
    card.border = AppPalette.stroke
    let icon = NSImageView(frame: NSRect(x: 14, y: 20, width: 24, height: 24))
    icon.image = NSImage(systemSymbolName: "iphone", accessibilityDescription: nil)
    icon.contentTintColor = AppPalette.accent
    card.addSubview(icon)
    card.addSubview(
      designLabel(
        LF("link.remote.tookScreenshot", name), NSRect(x: 50, y: 33, width: 296, height: 18), weight: .semibold))
    card.addSubview(
      designLabel(detail, NSRect(x: 50, y: 13, width: 296, height: 16), size: 12, color: AppPalette.secondary))
    present(card, interactive: false)
    receivingFrom = nil
    progressBar = nil
    showingShot = true
    hideTimer?.invalidate()
    hideTimer = Self.timer(Self.shotVisible) { [weak self] in self?.hide() }
  }

  /// Short card: the iPhone loaded screen previews. Does not cover a screenshot or a question.
  func preview(name: String) {
    guard question == nil, !showingShot, receivingFrom == nil else { return }
    let card = DesignSurface(
      frame: NSRect(x: 0, y: 0, width: Self.width, height: 64), fill: AppPalette.paper, radius: 14)
    card.border = AppPalette.stroke
    let icon = NSImageView(frame: NSRect(x: 14, y: 20, width: 24, height: 24))
    icon.image = NSImage(systemSymbolName: "eye", accessibilityDescription: nil)
    icon.contentTintColor = AppPalette.accent
    card.addSubview(icon)
    card.addSubview(
      designLabel(
        LF("link.remote.loadedScreenPreview", name), NSRect(x: 50, y: 33, width: 296, height: 18), weight: .semibold))
    card.addSubview(
      designLabel(
        L("link.remote.smallDisplayPreviewsChoosing"), NSRect(x: 50, y: 13, width: 296, height: 16), size: 12,
        color: AppPalette.secondary))
    present(card, interactive: false)
    hideTimer?.invalidate()
    hideTimer = Self.timer(Self.shotVisible) { [weak self] in self?.hide() }
  }

  // MARK: Batch from Photos

  /// How long the batch result stays visible; longer with a notice.
  static let resultVisible: TimeInterval = 5, noticeVisible: TimeInterval = 9
  private var lastProgress: TimeInterval = 0
  private var progressBar: NSProgressIndicator?
  private var receivingFrom: UUID?
  /// The screenshot card is visible; receive progress does not replace it.
  private var showingShot = false
  /// The receive card disappears without another message, so an interrupted transfer does not leave it hanging.
  static let receiveIdle: TimeInterval = 15

  /// Receive card with progress; redrawn at most four times a second.
  func receiving(device: UUID, name: String, received: Int64, total: Int64, items: Int, session: String?) {
    guard question == nil, !showingShot else { return }
    let fraction = total > 0 ? Double(received) / Double(total) : 1
    guard now() - lastProgress >= 0.25 || received >= total || receivingFrom == nil else { return }
    lastProgress = now()
    hideTimer?.invalidate()
    hideTimer = Self.timer(Self.receiveIdle) { [weak self] in self?.hide() }
    if receivingFrom == device, let bar = progressBar, isShowing {
      bar.doubleValue = fraction
      return
    }
    receivingFrom = device
    let card = DesignSurface(
      frame: NSRect(x: 0, y: 0, width: Self.width, height: 78), fill: AppPalette.paper, radius: 14)
    card.border = AppPalette.stroke
    let icon = NSImageView(frame: NSRect(x: 14, y: 40, width: 24, height: 24))
    icon.image = NSImage(systemSymbolName: "square.and.arrow.down.on.square", accessibilityDescription: nil)
    icon.contentTintColor = AppPalette.accent
    card.addSubview(icon)
    card.addSubview(
      designLabel(LF("link.remote.receiving", name), NSRect(x: 50, y: 50, width: 296, height: 18), weight: .semibold))
    let detail = [LF("link.remote.items", items), session].compactMap { $0 }.filter { !$0.isEmpty }.joined(
      separator: " · ")
    card.addSubview(
      designLabel(detail, NSRect(x: 50, y: 31, width: 296, height: 16), size: 12, color: AppPalette.secondary))
    let bar = NSProgressIndicator(frame: NSRect(x: 50, y: 12, width: 282, height: 12))
    bar.isIndeterminate = false
    bar.minValue = 0
    bar.maxValue = 1
    bar.doubleValue = fraction
    bar.style = .bar
    card.addSubview(bar)
    progressBar = bar
    present(card, interactive: false)
  }

  /// Batch result: how many items wait for review and what happened on the way.
  func delivered(device: UUID, name: String, result: BatchResult, session: String?) {
    if receivingFrom == device {
      receivingFrom = nil
      progressBar = nil
    }
    guard question == nil else { return }
    showingShot = false
    let lines = Self.lines(result)
    let title: String
    if result.failure != nil {
      title = LF("link.remote.couldntReceiveBatch", name)
    } else if result.delivered == 0 {
      title = LF("link.remote.nothingNewCame", name)
    } else {
      title = LF("link.remote.itemsReadyReview", name, result.delivered)
    }
    let detail = result.failure == nil ? session : nil
    let height = CGFloat(56 + (detail == nil ? 0 : 18) + lines.count * 18)
    let card = DesignSurface(
      frame: NSRect(x: 0, y: 0, width: Self.width, height: height), fill: AppPalette.paper, radius: 14)
    card.border = AppPalette.stroke
    let icon = NSImageView(frame: NSRect(x: 14, y: height - 42, width: 24, height: 24))
    icon.image = NSImage(
      systemSymbolName: result.failure == nil ? "checkmark.circle" : "exclamationmark.triangle",
      accessibilityDescription: nil)
    icon.contentTintColor = result.failure == nil ? AppPalette.accent : .systemOrange
    card.addSubview(icon)
    var y = height - 36
    card.addSubview(designLabel(title, NSRect(x: 50, y: y, width: 296, height: 18), weight: .semibold))
    if let detail, !detail.isEmpty {
      y -= 18
      card.addSubview(
        designLabel(detail, NSRect(x: 50, y: y, width: 296, height: 16), size: 12, color: AppPalette.secondary))
    }
    for line in lines {
      y -= 18
      card.addSubview(
        designLabel(line, NSRect(x: 50, y: y, width: 296, height: 16), size: 12, color: AppPalette.secondary))
    }
    present(card, interactive: false)
    hideTimer?.invalidate()
    hideTimer = Self.timer(lines.isEmpty ? Self.resultVisible : Self.noticeVisible) { [weak self] in self?.hide() }
  }

  /// Notices and the error reason for the batch card.
  static func lines(_ result: BatchResult) -> [String] {
    if let failure = result.failure {
      switch failure {
      case .diskFull: return [L("link.remote.macRunningOutSpace")]
      case .checksumMismatch: return [L("link.remote.transferDamagedIphoneSend")]
      case .unknownSession, .noAccess: return [L("link.remote.targetSessionIsntAvailable")]
      case .internalError: return [L("link.remote.itemsCouldntConverted")]
      }
    }
    return result.notices.map { notice in
      switch notice {
      case .sessionWasTrashed: return L("link.remote.sessionTrashItemsWait")
      case .folderMissing: return L("link.remote.folderNoLongerExists")
      case .subfolderMissing: return L("link.remote.subfolderNoLongerExists")
      case .duplicatesSkipped: return LF("link.remote.skippedItemsAlreadySession", result.skippedDuplicates)
      case .itemsMissingOnPhone: return L("link.remote.someSelectedItemsNo")
      }
    }
  }

  /// Disappears before a screenshot so it is not in the image; any question is answered by then.
  func hideForCapture() {
    guard question == nil else { return }
    hide()
  }

  private func showQuestion(_ name: String) {
    hideTimer?.invalidate()
    showingShot = false
    receivingFrom = nil
    progressBar = nil
    let card = DesignSurface(
      frame: NSRect(x: 0, y: 0, width: Self.width, height: 110), fill: AppPalette.paper, radius: 14)
    card.border = AppPalette.stroke
    card.addSubview(
      designLabel(
        LF("link.remote.wantsCaptureScreen", name), NSRect(x: 14, y: 80, width: 332, height: 18), weight: .semibold))
    card.addSubview(
      designLabel(
        L("link.remote.confirmingRemoteShots"), NSRect(x: 14, y: 60, width: 332, height: 16), size: 12,
        color: AppPalette.secondary))
    card.addSubview(
      styledButton(
        L("link.decline"), role: .quiet, frame: NSRect(x: 14, y: 12, width: 96, height: 32), target: self,
        action: #selector(decline)))
    card.addSubview(
      styledButton(
        L("link.remote.allow10Min"), frame: NSRect(x: 114, y: 12, width: 142, height: 32), target: self,
        action: #selector(allowForWhile)))
    let allow = styledButton(
      L("link.remote.allow"), role: .primary, frame: NSRect(x: 260, y: 12, width: 86, height: 32), target: self,
      action: #selector(allow))
    allow.keyEquivalent = "\r"
    card.addSubview(allow)
    present(card, interactive: true)
  }

  private func present(_ card: NSView, interactive: Bool) {
    isShowing = true
    guard presents else { return }
    let p = panel ?? makePanel()
    // Size first: a new content view takes the panel's current size, which belongs to the previous card.
    let size = card.frame.size
    let screen = NSScreen.screens.first ?? NSScreen.main
    let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
    p.setFrame(
      NSRect(x: area.maxX - size.width - 14, y: area.maxY - size.height - 14, width: size.width, height: size.height),
      display: false)
    p.contentView = card
    p.ignoresMouseEvents = !interactive
    p.orderFrontRegardless()
    card.setAccessibilityElement(true)
    NSAccessibility.post(element: card, notification: .layoutChanged)
  }

  private func makePanel() -> NSPanel {
    let p = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 64), styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: true)
    p.level = .statusBar
    p.isOpaque = false
    p.backgroundColor = .clear
    p.hasShadow = true
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    p.hidesOnDeactivate = false
    p.isReleasedWhenClosed = false
    p.becomesKeyOnlyIfNeeded = true
    // The indicator must not end up in a screenshot.
    p.sharingType = .none
    panel = p
    return p
  }

  private func hide() {
    hideTimer?.invalidate()
    hideTimer = nil
    isShowing = false
    receivingFrom = nil
    progressBar = nil
    showingShot = false
    panel?.orderOut(nil)
  }
  /// The timer runs even with an open menu or a modal window.
  private static func timer(_ interval: TimeInterval, _ fire: @escaping () -> Void) -> Timer {
    let t = Timer(timeInterval: interval, repeats: false) { _ in fire() }
    RunLoop.main.add(t, forMode: .common)
    return t
  }

  /// State for tests: question open, and whether the card is visible.
  var isAsking: Bool { question != nil }
  var isVisible: Bool { isShowing }
  /// Panel and card sizes for tests; both must match the card that was drawn last.
  var sizesForTest: (panel: NSSize, card: NSSize)? {
    panel.flatMap { p in p.contentView.map { (p.frame.size, $0.frame.size) } }
  }
  func answerForTest(_ ok: Bool, allowFor: TimeInterval? = nil) { answerQuestion(ok, allowFor: allowFor) }
}
