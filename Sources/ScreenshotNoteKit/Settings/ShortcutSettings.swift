import AppKit
import Carbon
import ServiceManagement

final class ShortcutButton: AppButton {
  var shortcut: Shortcut!
  var onChange: ((Shortcut) -> Bool)?
  var recording = false
  /// False when the shortcut does not work now (another app or macOS has it): the button shows a dash.
  var available = true
  func showShortcut() {
    title = available ? shortcut.display : "—"
    setAccessibilityLabel(available ? nil : L("settings.shortcuts.notSet"))
  }
  override var acceptsFirstResponder: Bool { true }
  override func mouseDown(with event: NSEvent) {
    recording = true
    role = .primary
    title = L("settings.shortcuts.pressCombinationEllipsis")
    window?.makeFirstResponder(self)
  }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if recording {
      keyDown(with: event)
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
  override func keyDown(with event: NSEvent) {
    guard recording else {
      super.keyDown(with: event)
      return
    }
    if event.keyCode == 53 {
      recording = false
      role = .secondary
      showShortcut()
      return
    }
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    guard !flags.intersection([.command, .control, .option]).isEmpty else {
      title = L("settings.shortcuts.include")
      return
    }
    var mods: UInt32 = 0
    if flags.contains(.command) { mods |= UInt32(cmdKey) }
    if flags.contains(.control) { mods |= UInt32(controlKey) }
    if flags.contains(.option) { mods |= UInt32(optionKey) }
    if flags.contains(.shift) { mods |= UInt32(shiftKey) }
    let candidate = Shortcut(
      key: UInt32(event.keyCode), modifiers: mods,
      name: Shortcut.keyName(
        UInt32(event.keyCode), fallback: event.charactersIgnoringModifiers?.uppercased() ?? "\(event.keyCode)"))
    if onChange?(candidate) == true { shortcut = candidate }
    recording = false
    role = .secondary
    showShortcut()
  }
}

/// Saves the hotkey when it does not collide with the others and can be registered; otherwise shows an error and returns false.
func assignShortcut(_ id: Int, _ candidate: Shortcut, hotkeys: Hotkeys) -> Bool {
  let others = (1...3).filter { $0 != id }.map(Shortcut.load)
  guard !others.contains(where: { candidate.key == $0.key && candidate.modifiers == $0.modifiers }) else {
    showError(L("settings.shortcuts.combinationAlreadyAssignedAnother"))
    return false
  }
  let old = Shortcut.load(id)
  UserDefaults.standard.set(try? JSONEncoder().encode(candidate), forKey: "shortcut\(id)")
  let errors = hotkeys.register()
  if !errors.isEmpty {
    UserDefaults.standard.set(try? JSONEncoder().encode(old), forKey: "shortcut\(id)")
    _ = hotkeys.register()
    showError(errors.joined(separator: "\n"))
    return false
  }
  return true
}

final class ShortcutSettings: ModalDialog {
  let hotkeys: Hotkeys
  private var shortcutButtons: [ShortcutButton] = []
  private var macButton: AppButton!
  private var macHint: NSTextField!
  init(hotkeys: Hotkeys) { self.hotkeys = hotkeys }
  func show() {
    makeWindow(width: 620, height: 500)
    window.title = L("common.keyboardShortcuts")
    let view = installDesignRoot(window, showClose: false)
    view.addSubview(
      designLabel(
        L("common.keyboardShortcuts"), NSRect(x: 28, y: 436, width: 560, height: 34), size: 24, weight: .semibold))
    view.addSubview(
      designLabel(
        L("settings.shortcuts.clickShortcutPressNew"), NSRect(x: 28, y: 408, width: 560, height: 22), size: 12,
        color: AppPalette.secondary))
    shortcutButtons = []
    for id in 1...3 {
      let y = CGFloat(334 - (id - 1) * 72)
      view.addSubview(
        designLabel(
          [L("common.selectedArea"), L("common.entireMainScreen"), L("common.videoRecordingStartStop")][id - 1],
          NSRect(x: 28, y: y + 12, width: 290, height: 23), size: 14, weight: .medium))
      let button = ShortcutButton(frame: NSRect(x: 342, y: y + 4, width: 250, height: 38))
      button.shortcut = Shortcut.load(id)
      button.toolTip = L("settings.shortcuts.macFnMayInvoke")
      button.onChange = { [weak self] candidate in
        guard let self, assignShortcut(id, candidate, hotkeys: self.hotkeys) else { return false }
        DispatchQueue.main.async { self.refresh() }
        return true
      }
      view.addSubview(button)
      shortcutButtons.append(button)
      view.addSubview(DesignDivider(NSRect(x: 28, y: y - 16, width: 564, height: 1)))
    }
    // Switch between the macOS hotkeys (⇧⌘4/3/5) and the app's default hotkeys.
    view.addSubview(
      designLabel(L("common.macosShortcuts"), NSRect(x: 28, y: 118, width: 290, height: 23), size: 14, weight: .medium))
    macHint = designLabel("", NSRect(x: 28, y: 72, width: 300, height: 44), size: 11, color: AppPalette.secondary)
    macHint.usesSingleLineMode = false
    macHint.lineBreakMode = .byWordWrapping
    macHint.maximumNumberOfLines = 3
    view.addSubview(macHint)
    macButton = styledButton(
      "", role: .secondary, frame: NSRect(x: 342, y: 94, width: 250, height: 38), target: self,
      action: #selector(toggleMacShortcuts))
    view.addSubview(macButton)
    refresh()
    view.addSubview(
      designLabel(
        L("settings.shortcuts.pressEscapeCancelRecording"), NSRect(x: 28, y: 28, width: 390, height: 22), size: 11,
        color: AppPalette.secondary))
    let done = styledButton(
      L("common.done"), role: .primary, frame: NSRect(x: 482, y: 22, width: 110, height: 34), target: self,
      action: #selector(cancel))
    done.keyEquivalent = "\r"
    view.addSubview(done)
    presentAppWindow(window)
    _ = runModal(export: "shortcuts")
  }
  private func refresh() {
    let system = SystemHotkeys.live()
    for (i, button) in shortcutButtons.enumerated() where !button.recording {
      button.shortcut = Shortcut.load(i + 1)
      button.available = shortcutAvailable(i + 1, hotkeys: hotkeys, system: system)
      button.showShortcut()
    }
    let mac = macShortcutsTakenOver()
    macButton.title = mac ? L("common.giveBackMacosShortcuts") : L("common.useMacosShortcuts")
    macHint.stringValue =
      mac
      ? L("common.systemShortcutsTakenOver")
      : L("common.screenshotNoteTakesOver")
  }
  @MainActor @objc func toggleMacShortcuts() {
    if macShortcutsTakenOver() { restoreMacShortcuts(hotkeys) } else { applyMacShortcuts(hotkeys) }
    refresh()
    window.makeKeyAndOrderFront(nil)
  }
}
