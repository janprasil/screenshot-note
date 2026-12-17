import AppKit

/// An app or AI tool that can open a session's local folder.
struct FolderApp: Equatable {
  /// A regular app, or a new AI conversation over the folder (desktop via a link, CLI in a terminal).
  enum Kind: Equatable { case app, claudeCLI, claudeDesktop, codexDesktop, codexCLI }
  let bundleID: String
  let fallbackName: String
  var kind: Kind = .app
  var isAI: Bool { kind != .app }
  /// The app that opens the target: for AI the link handler, for CLI Terminal.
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
    // CLI tools get the terminal icon, desktop AI its own app.
    let source = (kind == .claudeCLI || kind == .codexCLI) ? OpenIn.terminal : url
    let image =
      source.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSImage(
        systemSymbolName: "folder", accessibilityDescription: nil)!
    image.size = NSSize(width: 16, height: 16)
    return image
  }
}

/// Opens a folder in Obsidian, an editor, an IDE or Finder; the last choice is remembered.
enum OpenIn {
  static let key = "openFolderApp"
  static let finder = FolderApp(bundleID: "com.apple.finder", fallbackName: "Finder")
  static let obsidian = "md.obsidian"
  // Order of the menu and of the default choice: Obsidian, VS Code, Cursor, other editors and IDEs, terminals, Finder.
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
  // A new empty AI conversation in the given folder.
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
  /// CLI path from the login shell (a GUI app does not have the user's PATH); the result is kept until the app quits.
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
  /// Link parameter value (RFC 3986, slash included).
  static func queryValue(_ value: String) -> String { uriValue(value) }
  static let aiKey = "askAIApp"
  /// Last app for Open in (without AI).
  static var current: FolderApp {
    let saved = UserDefaults.standard.string(forKey: key)
    let apps = installed
    return apps.first { $0.bundleID == saved } ?? apps.first ?? finder
  }
  /// Last AI tool for Ask in; nil when none is installed.
  static var currentAI: FolderApp? {
    let saved = UserDefaults.standard.string(forKey: aiKey)
    let tools = installedAI
    return tools.first { $0.bundleID == saved } ?? tools.first
  }
  /// Apps and AI each have their own remembered choice.
  static func remember(_ app: FolderApp) {
    guard !isExportingDesign else { return }
    UserDefaults.standard.set(app.bundleID, forKey: app.isAI ? aiKey : key)
  }

  /// Opens the folder; Obsidian only opens vaults, `file` is the Markdown of the selected session.
  static func open(_ folder: URL, file: URL?, in app: FolderApp, fail: @escaping (String) -> Void) {
    // A missing folder is not created; saving handles it with its own dialog.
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

  /// Link to an empty AI conversation in the given folder; nil for a CLI without a link.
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
  /// Terminal script: goes to the folder and runs the CLI (no permission to control Terminal needed).
  static func terminalScript(_ folder: URL, command: String) -> String {
    let quoted = "'" + folder.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    return "#!/bin/zsh -l\ncd -- " + quoted + " && exec " + command + "\n"
  }
  static func openAI(_ folder: URL, in app: FolderApp, fail: @escaping (String) -> Void) {
    if let url = aiURL(folder, kind: app.kind) {
      if !NSWorkspace.shared.open(url) { fail(LF("capture.openIn.notOpen", app.name)) }
      return
    }
    // CLI without a link: a one-off .command file opened in Terminal.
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

  /// Obsidian vaults from its config (`id` → path).
  static func obsidianVaults() -> [(id: String, path: String)] {
    let config = fm.homeDirectoryForCurrentUser.appendingPathComponent(
      "Library/Application Support/obsidian/obsidian.json")
    guard let data = try? boundedData(config, max: 2_000_000),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let vaults = json["vaults"] as? [String: Any]
    else { return [] }
    return vaults.compactMap { id, value in ((value as? [String: Any])?["path"] as? String).map { (id, $0) } }
  }
  /// The nearest vault that contains the folder.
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
  /// Obsidian link parameter value in NFC: everything except unreserved characters is encoded, slash included.
  static func uriValue(_ value: String) -> String {
    value.precomposedStringWithCanonicalMapping.addingPercentEncoding(
      withAllowedCharacters: CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? value
  }
  /// Link to the vault; with a file inside the vault it opens that file directly.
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
  /// A folder outside a vault: Obsidian cannot open it by link, the user adds it as a vault themselves (there is no API for it).
  static func askObsidianVault(_ folder: URL) {
    let alert = NSAlert()
    alert.messageText = L("capture.openIn.folderNotAnyObsidian")
    alert.informativeText = L("capture.openIn.obsidianChooseOpenFolder")
    // Path to copy; the button does not close the dialog.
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

/// Copies the path and briefly shows a confirmation.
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

/// Button with the app's colored icon and name (AppButton would recolor the icon).
final class AppIconButton: AppButton {
  /// Link in the folder row: accent color like other links.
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

/// Suggestion row: name (match in bold) and the location in gray below; highlight across the full width.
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
    // The typed part of the name in bold, ignoring case and diacritics.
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

/// Suggestion list below the name field; the window does not take focus, typing stays in the field.
final class SuggestionList: NSObject {
  private var panel: NSPanel?
  private var rows: [SuggestionRow] = []
  private(set) var items: [(title: String, detail: String?)] = []
  private var selectedIndex: Int? { didSet { for (i, row) in rows.enumerated() { row.selected = i == selectedIndex } } }
  var onPick: ((Int) -> Void)?
  var isVisible: Bool { panel?.isVisible == true }
  var window: NSWindow? { panel }
  var selected: Int? { selectedIndex.flatMap { items.indices.contains($0) ? $0 : nil } }
  // More than 6 suggestions are hard to read in a small panel; another letter is faster than the arrow keys.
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

/// Compares session names ignoring case, diacritics and surrounding spaces.
func sessionTitleKey(_ value: String) -> String {
  value.trimmingCharacters(in: .whitespacesAndNewlines).folding(
    options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
}

/// Name of a session without an entered name: the default name and the time, so sessions don't get mixed up.
func timestampedSessionTitle(_ base: String, at date: Date = Date()) -> String {
  let format = DateFormatter()
  format.locale = Locale(identifier: Locale.preferredLanguages.first ?? "en")
  format.setLocalizedDateFormatFromTemplate("dMHHmm")
  return base + " · " + format.string(from: date)
}
