import AppKit

/// Aplikace nebo AI nástroj, ve kterém jde otevřít místní složku relace.
struct FolderApp: Equatable {
  /// Běžná aplikace, nebo nová konverzace AI nad složkou (desktop přes odkaz, CLI v terminálu).
  enum Kind: Equatable { case app, claudeCLI, claudeDesktop, codexDesktop, codexCLI }
  let bundleID: String
  let fallbackName: String
  var kind: Kind = .app
  var isAI: Bool { kind != .app }
  /// Aplikace, která cíl otevře: u AI obsluha odkazu, u CLI Terminal.
  var url: URL? {
    switch kind {
    case .app: return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    case .claudeDesktop: return NSWorkspace.shared.urlForApplication(toOpen: URL(string: "claude://code/new")!)
    case .codexDesktop: return NSWorkspace.shared.urlForApplication(toOpen: URL(string: "codex://new")!)
    case .claudeCLI:
      return NSWorkspace.shared.urlForApplication(toOpen: URL(string: "claude-cli://open")!)
        ?? (OpenIn.cliPath("claude") != nil ? OpenIn.terminal : nil)
    case .codexCLI: return OpenIn.cliPath("codex") != nil ? OpenIn.terminal : nil
    }
  }
  var name: String {
    kind == .app
      ? (url.map { fm.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? fallbackName)
      : fallbackName
  }
  var icon: NSImage {
    // CLI nástroje mají ikonu terminálu, desktop AI svou aplikaci.
    let source = (kind == .claudeCLI || kind == .codexCLI) ? OpenIn.terminal : url
    let image =
      source.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSImage(
        systemSymbolName: "folder", accessibilityDescription: nil)!
    image.size = NSSize(width: 16, height: 16)
    return image
  }
}

/// Otevření složky v Obsidianu, editoru, IDE nebo Finderu; poslední volba se pamatuje.
enum OpenIn {
  static let key = "openFolderApp"
  static let finder = FolderApp(bundleID: "com.apple.finder", fallbackName: "Finder")
  static let obsidian = "md.obsidian"
  // Pořadí nabídky i výchozí volby: Obsidian, VS Code, Cursor, další editory a IDE, terminály, Finder.
  static let known: [FolderApp] = [
    FolderApp(bundleID: obsidian, fallbackName: "Obsidian"),
    FolderApp(bundleID: "com.microsoft.VSCode", fallbackName: "Visual Studio Code"),
    FolderApp(bundleID: "com.todesktop.230313mzl4w4u92", fallbackName: "Cursor"),
    FolderApp(bundleID: "com.exafunction.windsurf", fallbackName: "Windsurf"),
    FolderApp(bundleID: "dev.zed.Zed", fallbackName: "Zed"),
    FolderApp(bundleID: "com.vscodium", fallbackName: "VSCodium"),
    FolderApp(bundleID: "com.sublimetext.4", fallbackName: "Sublime Text"),
    FolderApp(bundleID: "com.panic.Nova", fallbackName: "Nova"),
    FolderApp(bundleID: "com.barebones.bbedit", fallbackName: "BBEdit"),
    FolderApp(bundleID: "abnerworks.Typora", fallbackName: "Typora"),
    FolderApp(bundleID: "com.jetbrains.intellij", fallbackName: "IntelliJ IDEA"),
    FolderApp(bundleID: "com.jetbrains.intellij.ce", fallbackName: "IntelliJ IDEA CE"),
    FolderApp(bundleID: "com.jetbrains.WebStorm", fallbackName: "WebStorm"),
    FolderApp(bundleID: "com.apple.dt.Xcode", fallbackName: "Xcode"),
    FolderApp(bundleID: "com.apple.Terminal", fallbackName: "Terminal"),
    FolderApp(bundleID: "com.googlecode.iterm2", fallbackName: "iTerm"),
    finder,
  ]
  // Nová prázdná konverzace AI v dané složce.
  static let ai: [FolderApp] = [
    FolderApp(bundleID: "ai.claude-cli", fallbackName: L("capture.openIn.claudeCodeTerminal"), kind: .claudeCLI),
    FolderApp(bundleID: "ai.claude-desktop", fallbackName: L("capture.openIn.claudeDesktop"), kind: .claudeDesktop),
    FolderApp(bundleID: "ai.codex-desktop", fallbackName: L("capture.openIn.codexDesktop"), kind: .codexDesktop),
    FolderApp(bundleID: "ai.codex-cli", fallbackName: L("capture.openIn.codexCliTerminal"), kind: .codexCLI),
  ]
  static var installed: [FolderApp] { known.filter { $0 == finder || $0.url != nil } }
  static var installedAI: [FolderApp] { ai.filter { $0.url != nil } }
  static var terminal: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") }
  private static var cliPaths: [String: String?] = [:]
  /// Cesta k CLI z přihlašovacího shellu (GUI appka nemá uživatelský PATH); výsledek se drží do konce běhu.
  static func cliPath(_ name: String) -> String? {
    if let cached = cliPaths[name] { return cached }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = ["-lc", "command -v " + name]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    var found: String?
    if (try? process.run()) != nil {
      process.waitUntilExit()
      let out =
        String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(
          in: .whitespacesAndNewlines) ?? ""
      if process.terminationStatus == 0, out.hasPrefix("/") { found = out }
    }
    cliPaths[name] = found
    return found
  }
  /// Hodnota parametru odkazu (RFC 3986, i lomítko).
  static func queryValue(_ value: String) -> String { uriValue(value) }
  static let aiKey = "askAIApp"
  /// Poslední aplikace pro Otevřít v (bez AI).
  static var current: FolderApp {
    let saved = UserDefaults.standard.string(forKey: key)
    let apps = installed
    return apps.first { $0.bundleID == saved } ?? apps.first ?? finder
  }
  /// Poslední AI nástroj pro Zeptat se v; nil, když žádný není nainstalovaný.
  static var currentAI: FolderApp? {
    let saved = UserDefaults.standard.string(forKey: aiKey)
    let tools = installedAI
    return tools.first { $0.bundleID == saved } ?? tools.first
  }
  /// Aplikace a AI mají každá svou zapamatovanou volbu.
  static func remember(_ app: FolderApp) {
    guard !isExportingDesign else { return }
    UserDefaults.standard.set(app.bundleID, forKey: app.isAI ? aiKey : key)
  }

  /// Otevře složku; Obsidian umí jen trezory, `file` je Markdown vybrané relace.
  static func open(_ folder: URL, file: URL?, in app: FolderApp, fail: @escaping (String) -> Void) {
    // Chybějící složku nevytváříme, uložení ji pak řeší vlastním dialogem.
    var isDirectory: ObjCBool = false
    guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
      fail(L("common.unableOpenFolder") + folder.path)
      return
    }
    if app.bundleID == obsidian {
      openInObsidian(folder, file: file.flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil }, fail: fail)
      return
    }
    if app.isAI {
      openAI(folder, in: app, fail: fail)
      return
    }
    guard let appURL = app.url else {
      fail(LF("capture.openIn.notInstalled", app.name))
      return
    }
    NSWorkspace.shared.open([folder], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration()) {
      _, error in
      if let error { DispatchQueue.main.async { fail(error.localizedDescription) } }
    }
  }

  /// Odkaz na prázdnou konverzaci AI v dané složce; nil u CLI bez odkazu.
  static func aiURL(_ folder: URL, kind: FolderApp.Kind) -> URL? {
    let path = queryValue(folder.path)
    switch kind {
    case .claudeDesktop: return URL(string: "claude://code/new?folder=" + path)
    case .codexDesktop: return URL(string: "codex://new?path=" + path)
    case .claudeCLI:
      return NSWorkspace.shared.urlForApplication(toOpen: URL(string: "claude-cli://open")!) != nil
        ? URL(string: "claude-cli://open?cwd=" + path) : nil
    default: return nil
    }
  }
  /// Skript pro Terminal: přejde do složky a spustí CLI (bez oprávnění k ovládání Terminalu).
  static func terminalScript(_ folder: URL, command: String) -> String {
    let quoted = "'" + folder.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    return "#!/bin/zsh -l\ncd -- " + quoted + " && exec " + command + "\n"
  }
  static func openAI(_ folder: URL, in app: FolderApp, fail: @escaping (String) -> Void) {
    if let url = aiURL(folder, kind: app.kind) {
      if !NSWorkspace.shared.open(url) { fail(LF("capture.openIn.notOpen", app.name)) }
      return
    }
    // CLI bez odkazu: jednorázový .command soubor otevřený v Terminalu.
    guard let terminal, let command = app.kind == .codexCLI ? cliPath("codex") : cliPath("claude") else {
      fail(LF("capture.openIn.notInstalled", app.name))
      return
    }
    do {
      let script = fm.temporaryDirectory.appendingPathComponent("screenshot-note-" + UUID().uuidString + ".command")
      try terminalScript(folder, command: "'" + command.replacingOccurrences(of: "'", with: "'\\''") + "'").write(
        to: script, atomically: true, encoding: .utf8)
      try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
      NSWorkspace.shared.open([script], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration()) {
        _, error in if let error { DispatchQueue.main.async { fail(error.localizedDescription) } }
      }
    } catch { fail(error.localizedDescription) }
  }

  /// Trezory Obsidianu z jeho konfigurace (`id` → cesta).
  static func obsidianVaults() -> [(id: String, path: String)] {
    let config = fm.homeDirectoryForCurrentUser.appendingPathComponent(
      "Library/Application Support/obsidian/obsidian.json")
    guard let data = try? boundedData(config, max: 2_000_000),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let vaults = json["vaults"] as? [String: Any]
    else { return [] }
    return vaults.compactMap { id, value in ((value as? [String: Any])?["path"] as? String).map { (id, $0) } }
  }
  /// Nejbližší trezor, ve kterém složka leží.
  static func obsidianVault(containing folder: URL, vaults: [(id: String, path: String)] = obsidianVaults()) -> (
    id: String, root: String
  )? {
    let target = resolvedPath(folder)
    return vaults.compactMap { vault -> (id: String, root: String)? in
      let root = resolvedPath(URL(fileURLWithPath: vault.path))
      return target == root || target.hasPrefix(root + "/") ? (vault.id, root) : nil
    }.max { $0.root.count < $1.root.count }
  }
  static func resolvedPath(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
  /// Hodnota parametru odkazu Obsidianu v NFC: kóduje se vše kromě nevyhrazených znaků, i lomítko.
  static func uriValue(_ value: String) -> String {
    value.precomposedStringWithCanonicalMapping.addingPercentEncoding(
      withAllowedCharacters: CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? value
  }
  /// Odkaz na trezor; se souborem uvnitř trezoru otevře rovnou ten soubor.
  static func obsidianURL(vault: (id: String, root: String), file: URL?) -> URL? {
    var query = "vault=" + uriValue(vault.id)
    if let file {
      let path = resolvedPath(file)
      if path.hasPrefix(vault.root + "/") { query += "&file=" + uriValue(String(path.dropFirst(vault.root.count + 1))) }
    }
    return URL(string: "obsidian://open?" + query)
  }
  static func openInObsidian(_ folder: URL, file: URL?, fail: @escaping (String) -> Void) {
    guard let vault = obsidianVault(containing: folder) else {
      askObsidianVault(folder)
      return
    }
    guard let url = obsidianURL(vault: vault, file: file), NSWorkspace.shared.open(url) else {
      fail(L("capture.openIn.notOpenObsidian"))
      return
    }
  }
  /// Složka mimo trezor: Obsidian ji neotevře odkazem, uživatel ji přidá jako trezor sám.
  /// Složka mimo trezor: Obsidian ji neotevře odkazem, uživatel ji přidá jako trezor sám (API na to není).
  static func askObsidianVault(_ folder: URL) {
    let alert = NSAlert()
    alert.messageText = L("capture.openIn.folderNotAnyObsidian")
    alert.informativeText = L("capture.openIn.obsidianChooseOpenFolder")
    // Cesta ke zkopírování; tlačítko dialog nezavře.
    let box = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 28))
    let path = NSTextField(string: folder.path)
    path.isEditable = false
    path.isSelectable = true
    path.lineBreakMode = .byTruncatingMiddle
    path.toolTip = folder.path
    path.frame = NSRect(x: 0, y: 2, width: 196, height: 24)
    box.addSubview(path)
    let copy = CopyPathButton(title: L("capture.openIn.copy"), target: nil, action: nil)
    copy.path = folder.path
    copy.target = copy
    copy.action = #selector(CopyPathButton.copyPath)
    copy.bezelStyle = .rounded
    copy.frame = NSRect(x: 202, y: 0, width: 98, height: 28)
    box.addSubview(copy)
    alert.accessoryView = box
    alert.addButton(withTitle: L("capture.openIn.openObsidian"))
    alert.addButton(withTitle: L("common.close"))
    alert.window.level = .modalPanel
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: obsidian) {
      NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
    }
  }
}

/// Zkopíruje cestu a na chvíli ukáže potvrzení.
final class CopyPathButton: NSButton {
  var path = ""
  @objc func copyPath() {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(path, forType: .string)
    let original = L("capture.openIn.copy")
    title = L("capture.openIn.copied")
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.title = original }
  }

}

/// Tlačítko s barevnou ikonou aplikace a názvem (AppButton by ikonu přebarvil).
final class AppIconButton: AppButton {
  /// Odkaz v řádku složky: akcentová barva jako ostatní odkazy.
  var accent = false
  func fittingWidth(maximum: CGFloat) -> CGFloat {
    min(
      maximum,
      ceil((title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]).width) + 45
    )
  }
  override func draw(_ dirtyRect: NSRect) {
    if hovered || isHighlighted {
      NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.12 : 0.06).setFill()
      NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8).fill()
    }
    let x = title.isEmpty ? bounds.midX - 8 : 14
    image?.draw(
      in: NSRect(x: x, y: bounds.midY - 8, width: 16, height: 16), from: .zero, operation: .sourceOver,
      fraction: isEnabled ? 1 : 0.4, respectFlipped: true, hints: nil)
    if !title.isEmpty {
      let paragraph = NSMutableParagraphStyle()
      paragraph.lineBreakMode = .byTruncatingTail
      let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 13, weight: .medium),
        .foregroundColor: !isEnabled ? NSColor.tertiaryLabelColor : (accent ? AppPalette.accent : AppPalette.text),
        .paragraphStyle: paragraph,
      ]
      let height = (title as NSString).size(withAttributes: attrs).height
      (title as NSString).draw(
        in: NSRect(x: x + 23, y: bounds.midY - height / 2, width: max(0, bounds.width - x - 23 - 8), height: height),
        withAttributes: attrs)
    }
    if window?.firstResponder === self {
      AppPalette.accent.setStroke()
      let focus = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 6, yRadius: 6)
      focus.lineWidth = 1.5
      focus.stroke()
    }
  }
}

/// Řádek návrhu: název (shoda tučně) a pod ním šedě umístění; zvýraznění přes celou šířku.
final class SuggestionRow: NSView {
  var selected = false { didSet { needsDisplay = true } }
  var onHover: (() -> Void)?
  var onClick: (() -> Void)?
  private let title = NSTextField(labelWithString: ""), detail = NSTextField(labelWithString: "")
  init(frame: NSRect, item: (title: String, detail: String?), query: String) {
    super.init(frame: frame)
    for (label, y, h) in [(title, frame.height / 2 - 1, 18), (detail, frame.height / 2 - 16, 15)]
      as [(NSTextField, CGFloat, CGFloat)]
    {
      label.frame = NSRect(x: 12, y: y, width: frame.width - 24, height: h)
      label.lineBreakMode = .byTruncatingTail
      label.maximumNumberOfLines = 1
      addSubview(label)
    }
    let text = NSMutableAttributedString(
      string: item.title, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
    // Napsaná část názvu tučně, bez ohledu na velikost písmen a diakritiku.
    let range = (item.title as NSString).range(
      of: query.trimmingCharacters(in: .whitespaces), options: [.caseInsensitive, .diacriticInsensitive])
    if range.location != NSNotFound, !query.isEmpty {
      text.addAttribute(.font, value: NSFont.systemFont(ofSize: 13, weight: .semibold), range: range)
    }
    title.attributedStringValue = text
    detail.stringValue = item.detail ?? ""
    detail.font = .systemFont(ofSize: 11)
    detail.textColor = AppPalette.secondary
    detail.isHidden = (item.detail ?? "").isEmpty
    if detail.isHidden { title.frame.origin.y = (frame.height - 18) / 2 }
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel([item.title, item.detail].compactMap { $0 }.joined(separator: ", "))
  }
  required init?(coder: NSCoder) { nil }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(
      NSTrackingArea(
        rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self,
        userInfo: nil))
  }
  override func mouseEntered(with event: NSEvent) { onHover?() }
  override func mouseMoved(with event: NSEvent) { if !selected { onHover?() } }
  override func mouseUp(with event: NSEvent) {
    if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
  }
  override func draw(_ dirtyRect: NSRect) {
    if selected {
      AppPalette.accent.withAlphaComponent(0.18).setFill()
      NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }
  }
}

/// Seznam návrhů pod polem názvu; okno nepřebírá fokus, psaní zůstává v poli.
final class SuggestionList: NSObject {
  private var panel: NSPanel?
  private var rows: [SuggestionRow] = []
  private(set) var items: [(title: String, detail: String?)] = []
  private var selectedIndex: Int? { didSet { for (i, row) in rows.enumerated() { row.selected = i == selectedIndex } } }
  var onPick: ((Int) -> Void)?
  var isVisible: Bool { panel?.isVisible == true }
  var window: NSWindow? { panel }
  var selected: Int? { selectedIndex.flatMap { items.indices.contains($0) ? $0 : nil } }
  // Víc než 6 návrhů se v malém panelu špatně čte; další písmeno je rychlejší než šipky.
  static let limit = 6, rowHeight: CGFloat = 40, padding: CGFloat = 6

  func show(_ items: [(title: String, detail: String?)], below field: NSView, query: String = "") {
    guard !items.isEmpty, let parent = field.window else {
      hide()
      return
    }
    self.items = Array(items.prefix(Self.limit))
    let panel = self.panel ?? makePanel()
    self.panel = panel
    let width = min(field.bounds.width, 480)
    let height = CGFloat(self.items.count) * Self.rowHeight + Self.padding * 2
    let frame = parent.convertToScreen(field.convert(field.bounds, to: nil))
    panel.setFrame(NSRect(x: frame.minX, y: frame.minY - height - 4, width: width, height: height), display: false)
    panel.appearance = parent.effectiveAppearance
    let surface = panel.contentView!
    rows.forEach { $0.removeFromSuperview() }
    rows = self.items.enumerated().map { i, item in
      let row = SuggestionRow(
        frame: NSRect(
          x: Self.padding, y: height - Self.padding - CGFloat(i + 1) * Self.rowHeight, width: width - Self.padding * 2,
          height: Self.rowHeight), item: item, query: query)
      row.onHover = { [weak self] in self?.selectedIndex = i }
      row.onClick = { [weak self] in self?.onPick?(i) }
      surface.addSubview(row)
      return row
    }
    selectedIndex = nil
    panel.displayIfNeeded()
    if panel.parent == nil { parent.addChildWindow(panel, ordered: .above) }
    panel.level = parent.level
    panel.orderFront(nil)
  }
  func hide() {
    if let panel {
      panel.parent?.removeChildWindow(panel)
      panel.orderOut(nil)
    }
    items = []
    rows.forEach { $0.removeFromSuperview() }
    rows = []
    selectedIndex = nil
  }
  func move(_ delta: Int) {
    guard !items.isEmpty else { return }
    selectedIndex = selectedIndex.map { max(0, min(items.count - 1, $0 + delta)) } ?? (delta > 0 ? 0 : items.count - 1)
  }
  private func makePanel() -> NSPanel {
    let panel = NSPanel(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isFloatingPanel = true
    panel.hasShadow = true
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.becomesKeyOnlyIfNeeded = true
    panel.acceptsMouseMovedEvents = true
    let surface = DesignSurface(frame: .zero, fill: AppPalette.paper, radius: 10)
    surface.autoresizingMask = [.width, .height]
    panel.contentView = surface
    return panel
  }
}

/// Porovnání názvů relací bez ohledu na velikost písmen, diakritiku a okrajové mezery.
func sessionTitleKey(_ value: String) -> String {
  value.trimmingCharacters(in: .whitespacesAndNewlines).folding(
    options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
}

/// Název relace bez zadaného názvu: výchozí název a čas, aby se relace nepletly.
func timestampedSessionTitle(_ base: String, at date: Date = Date()) -> String {
  let format = DateFormatter()
  format.locale = Locale(identifier: Locale.preferredLanguages.first ?? "en")
  format.setLocalizedDateFormatFromTemplate("dMHHmm")
  return base + " · " + format.string(from: date)
}
