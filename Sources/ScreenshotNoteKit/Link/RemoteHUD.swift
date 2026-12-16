import AppKit
import ScreenshotNoteLink

/// Nastavení vzdálených snímků z iPhonu.
enum RemoteSettings {
  static let confirmKey = "remoteConfirmEachShot", soundKey = "remoteShutterSound"
  /// Před každým snímkem z iPhonu se Mac zeptá; výchozí vypnuto.
  static var confirmEach: Bool {
    get { UserDefaults.standard.bool(forKey: confirmKey) }
    set { UserDefaults.standard.set(newValue, forKey: confirmKey) }
  }
  /// Zvuk závěrky po snímku z iPhonu; výchozí zapnuto.
  static var shutterSound: Bool {
    get { UserDefaults.standard.object(forKey: soundKey) as? Bool ?? true }
    set { UserDefaults.standard.set(newValue, forKey: soundKey) }
  }
}

/// Indikátor v pravém horním rohu: každý snímek z iPhonu a dotaz na povolení.
final class RemoteHUD: NSObject {
  static let shared = RemoteHUD()
  static let width: CGFloat = 360
  /// Jak dlouho zůstane karta snímku vidět.
  static let shotVisible: TimeInterval = 4
  /// „Povolit na 10 min“.
  static let allowWindow: TimeInterval = 600
  private var panel: NSPanel?
  private var hideTimer: Timer?
  private var question: (answer: (Bool) -> Void, device: UUID, timer: Timer)?
  /// Do kdy iPhone smí fotit bez dotazu.
  /// Monotónní čas; změna hodin systému povolení neprodlouží.
  private(set) var allowedUntil: [UUID: TimeInterval] = [:]
  var now: () -> TimeInterval = { RemoteCaptureService.uptime() }
  /// Test: karta se na obrazovku nekreslí.
  var presents = true
  private(set) var isShowing = false

  // MARK: Potvrzení

  /// Ptát se: zapnuté potvrzování a iPhone nemá dočasné povolení.
  func needsConfirmation(_ device: UUID) -> Bool {
    RemoteSettings.confirmEach && !(allowedUntil[device].map { $0 > now() } ?? false)
  }

  /// Bez potvrzování, nebo povoleno na čas: rovnou ano. Jinak karta s dotazem; bez odpovědi ne.
  func confirm(device: UUID, name: String, within: TimeInterval, answer: @escaping (Bool) -> Void) {
    guard RemoteSettings.confirmEach else {
      answer(true)
      return
    }
    if let until = allowedUntil[device], until > now() {
      answer(true)
      return
    }
    // Druhý dotaz naráz by předchozí zakryl; odmítne se.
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

  /// Odebraný iPhone přijde i o dočasné povolení.
  func forget(_ device: UUID) { allowedUntil[device] = nil }

  // MARK: Snímek

  /// Karta po snímku; zvuk podle nastavení.
  func shot(name: String, index: Int, session: String?) {
    if RemoteSettings.shutterSound { CaptureSound.playAlways() }
    // Dotaz má přednost; karta snímku by ho zakryla.
    guard question == nil else { return }
    let detail = [LF("%ld. snímek v sérii", index), session].compactMap { $0 }.filter { !$0.isEmpty }.joined(
      separator: " · ")
    let card = DesignSurface(
      frame: NSRect(x: 0, y: 0, width: Self.width, height: 64), fill: AppPalette.paper, radius: 14)
    card.border = AppPalette.stroke
    let icon = NSImageView(frame: NSRect(x: 14, y: 20, width: 24, height: 24))
    icon.image = NSImage(systemSymbolName: "iphone", accessibilityDescription: nil)
    icon.contentTintColor = AppPalette.accent
    card.addSubview(icon)
    card.addSubview(
      designLabel(LF("%@ vyfotil obrazovku", name), NSRect(x: 50, y: 33, width: 296, height: 18), weight: .semibold))
    card.addSubview(
      designLabel(detail, NSRect(x: 50, y: 13, width: 296, height: 16), size: 12, color: AppPalette.secondary))
    present(card, interactive: false)
    receivingFrom = nil
    progressBar = nil
    showingShot = true
    hideTimer?.invalidate()
    hideTimer = Self.timer(Self.shotVisible) { [weak self] in self?.hide() }
  }

  /// Krátká karta: iPhone si načetl náhledy obrazovky. Snímek ani dotaz nepřekryje.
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
        LF("%@ si načetl náhled obrazovky", name), NSRect(x: 50, y: 33, width: 296, height: 18), weight: .semibold))
    card.addSubview(
      designLabel(
        L("Malý náhled displejů pro výběr na iPhonu"), NSRect(x: 50, y: 13, width: 296, height: 16), size: 12,
        color: AppPalette.secondary))
    present(card, interactive: false)
    hideTimer?.invalidate()
    hideTimer = Self.timer(Self.shotVisible) { [weak self] in self?.hide() }
  }

  // MARK: Dávka z Fotek

  /// Jak dlouho zůstane vidět výsledek dávky; s upozorněním déle.
  static let resultVisible: TimeInterval = 5, noticeVisible: TimeInterval = 9
  private var lastProgress: TimeInterval = 0
  private var progressBar: NSProgressIndicator?
  private var receivingFrom: UUID?
  /// Karta snímku je vidět; průběh příjmu ji nepřebije.
  private var showingShot = false
  /// Karta příjmu bez další zprávy zmizí; přerušený přenos ji tak nenechá viset.
  static let receiveIdle: TimeInterval = 15

  /// Karta příjmu s průběhem; překresluje se nejvýš čtyřikrát za sekundu.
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
      designLabel(LF("Přijímám z %@", name), NSRect(x: 50, y: 50, width: 296, height: 18), weight: .semibold))
    let detail = [LF("Položky: %ld", items), session].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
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

  /// Výsledek dávky: kolik položek čeká na kontrolu a co se cestou stalo.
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
      title = LF("Dávku z %@ se nepodařilo přijmout", name)
    } else if result.delivered == 0 {
      title = LF("Z %@ nepřišlo nic nového", name)
    } else {
      title = LF("Z %@ přišly položky ke kontrole: %ld", name, result.delivered)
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

  /// Upozornění a důvod chyby pro kartu dávky.
  static func lines(_ result: BatchResult) -> [String] {
    if let failure = result.failure {
      switch failure {
      case .diskFull: return [L("Na Macu dochází místo. iPhone to zkusí znovu.")]
      case .checksumMismatch: return [L("Přenos se poškodil. iPhone dávku pošle znovu.")]
      case .unknownSession, .noAccess: return [L("Cílová relace není dostupná. Vyber na iPhonu jinou.")]
      case .internalError: return [L("Položky se nepodařilo převést.")]
      }
    }
    return result.notices.map { notice in
      switch notice {
      case .sessionWasTrashed: return L("Relace je v Koši, položky čekají v nové se stejným názvem.")
      case .folderMissing: return L("Složka už neexistuje, položky čekají ve výchozí složce.")
      case .subfolderMissing: return L("Podsložka už neexistuje, položky čekají v kořeni složky.")
      case .duplicatesSkipped: return LF("Přeskočené položky, které už v relaci jsou: %ld", result.skippedDuplicates)
      case .itemsMissingOnPhone: return L("Některé vybrané položky už v iPhonu nejsou.")
      }
    }
  }

  /// Před snímkem zmizí, aby nebyl na obrázku; dotaz tou dobou už je zodpovězený.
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
        LF("%@ chce vyfotit tuhle obrazovku", name), NSRect(x: 14, y: 80, width: 332, height: 18), weight: .semibold))
    card.addSubview(
      designLabel(
        L("Zapnuté potvrzování vzdálených snímků."), NSRect(x: 14, y: 60, width: 332, height: 16), size: 12,
        color: AppPalette.secondary))
    card.addSubview(
      styledButton(
        L("Odmítnout"), role: .quiet, frame: NSRect(x: 14, y: 12, width: 96, height: 32), target: self,
        action: #selector(decline)))
    card.addSubview(
      styledButton(
        L("Povolit na 10 min"), frame: NSRect(x: 114, y: 12, width: 142, height: 32), target: self,
        action: #selector(allowForWhile)))
    let allow = styledButton(
      L("Povolit"), role: .primary, frame: NSRect(x: 260, y: 12, width: 86, height: 32), target: self,
      action: #selector(allow))
    allow.keyEquivalent = "\r"
    card.addSubview(allow)
    present(card, interactive: true)
  }

  private func present(_ card: NSView, interactive: Bool) {
    isShowing = true
    guard presents else { return }
    let p = panel ?? makePanel()
    p.contentView = card
    p.ignoresMouseEvents = !interactive
    let screen = NSScreen.screens.first ?? NSScreen.main
    let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
    p.setFrame(
      NSRect(
        x: area.maxX - card.frame.width - 14, y: area.maxY - card.frame.height - 14, width: card.frame.width,
        height: card.frame.height), display: true)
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
    // Indikátor nesmí skončit na snímku.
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
  /// Časovač běží i při otevřeném menu nebo modálním okně.
  private static func timer(_ interval: TimeInterval, _ fire: @escaping () -> Void) -> Timer {
    let t = Timer(timeInterval: interval, repeats: false) { _ in fire() }
    RunLoop.main.add(t, forMode: .common)
    return t
  }

  /// Stav pro test: dotaz otevřený a zda je karta vidět.
  var isAsking: Bool { question != nil }
  var isVisible: Bool { isShowing }
  /// Test: odpověď jako kliknutím.
  func answerForTest(_ ok: Bool, allowFor: TimeInterval? = nil) { answerQuestion(ok, allowFor: allowFor) }
}
