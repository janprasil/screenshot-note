import AppKit
import BridgeWire
import Carbon
import ServiceManagement

struct Shortcut: Codable {
  var key: UInt32
  var modifiers: UInt32
  var name: String
  func matches(_ event: NSEvent) -> Bool {
    let flags = event.modifierFlags
    var value: UInt32 = 0
    for (flag, carbon) in [
      (NSEvent.ModifierFlags.control, controlKey), (.option, optionKey), (.shift, shiftKey), (.command, cmdKey),
    ] { if flags.contains(flag) { value |= UInt32(carbon) } }
    return UInt32(event.keyCode) == key && value == modifiers
  }
  var display: String {
    var s = ""
    if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
    if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
    if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
    if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
    return s + Self.keyName(key, fallback: name)
  }
  static func keyName(_ key: UInt32, fallback: String) -> String {
    let functionKeys: [UInt32: Int] = [
      122: 1, 120: 2, 99: 3, 118: 4, 96: 5, 97: 6, 98: 7, 100: 8, 101: 9, 109: 10, 103: 11, 111: 12, 105: 13, 107: 14,
      113: 15, 106: 16, 64: 17, 79: 18, 80: 19, 90: 20,
    ]
    if let f = functionKeys[key] { return "F\(f)" }
    let special: [UInt32: String] = [
      36: "↩", 48: "⇥", 49: L("capture.hotkeys.space"), 51: "⌫", 53: "Esc", 76: "⌤", 114: "Help", 115: "Home",
      116: "Page Up",
      117: "⌦", 119: "End", 121: "Page Down", 123: "←", 124: "→", 125: "↓", 126: "↑",
    ]
    return special[key] ?? fallback
  }
  static func load(_ id: Int) -> Shortcut {
    if let d = UserDefaults.standard.data(forKey: "shortcut\(id)"),
      let s = try? JSONDecoder().decode(Shortcut.self, from: d)
    {
      return s
    }
    // 1 region (⌘F11), 2 full screen (⌘F12), 3 video recording start/stop (⌘F10); with Fn on a Mac.
    let key: [Int: (UInt32, String)] = [1: (103, "F11"), 2: (111, "F12"), 3: (109, "F10")]
    return Shortcut(key: key[id]?.0 ?? 109, modifiers: UInt32(cmdKey), name: key[id]?.1 ?? "F10")
  }
}

/// Shortcuts as in macOS: ⇧⌘4 region, ⇧⌘3 full screen, ⇧⌘5 video recording.
let macShortcuts: [Shortcut] = [(UInt32(21), "4"), (UInt32(20), "3"), (UInt32(23), "5")].map {
  Shortcut(key: $0.0, modifiers: UInt32(cmdKey | shiftKey), name: $0.1)
}
func usesMacShortcuts() -> Bool {
  (1...3).allSatisfy {
    let s = Shortcut.load($0)
    let m = macShortcuts[$0 - 1]
    return s.key == m.key && s.modifiers == m.modifiers
  }
}
let keyboardSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")

/// System screenshot shortcuts in com.apple.symbolichotkeys: 28 ⇧⌘3, 30 ⇧⌘4, 184 ⇧⌘5.
enum SystemScreenshotShortcuts {
  static let domain = "com.apple.symbolichotkeys" as CFString, key = "AppleSymbolicHotKeys" as CFString
  // Default parameters: ASCII character, keycode, ⇧⌘.
  static let ids: [String: [Int]] = [
    "28": [51, 20, 1_179_648], "30": [52, 21, 1_179_648], "184": [53, 23, 1_179_648],
  ]
  /// Backup of the original entries from the takeover; if it exists, the app holds the system shortcuts.
  static let backupKey = "systemScreenshotShortcutsBackup"
  static var backup: [String: Any]? { UserDefaults.standard.dictionary(forKey: backupKey) }
  static var takenOver: Bool { backup != nil }
  /// Current entries of the three shortcuts; a missing entry means the default (on).
  static func snapshot() -> [String: Any] {
    let all = (CFPreferencesCopyAppValue(key, domain) as? [String: Any]) ?? [:]
    return all.filter { ids[$0.key] != nil }
  }
  /// Turns the system shortcuts on or off and applies them now; false on failure.
  @discardableResult static func set(enabled: Bool) -> Bool {
    write { all in
      for (id, parameters) in ids {
        var entry = all[id] as? [String: Any] ?? ["value": ["parameters": parameters, "type": "standard"]]
        entry["enabled"] = enabled
        all[id] = entry
      }
    }
  }
  /// Restores the entries exactly from the backup (missing ones are deleted, the system uses defaults).
  @discardableResult static func restore(_ saved: [String: Any]) -> Bool {
    write { all in for id in ids.keys { all[id] = saved[id] } }
  }
  /// Turns the system shortcuts back on, with the key combinations from the backup where it has them.
  /// The backup can hold disabled entries (another Screenshot Note build had taken them over first),
  /// so it is never restored as is.
  @discardableResult static func turnOn(keeping saved: [String: Any]?) -> Bool {
    write { all in all.merge(enabledEntries(saved: saved ?? [:], current: all)) { _, new in new } }
  }
  /// Entries of the three shortcuts switched on: backup, then current, then the macOS default combination.
  static func enabledEntries(saved: [String: Any], current: [String: Any]) -> [String: Any] {
    var result: [String: Any] = [:]
    for (id, parameters) in ids {
      var entry = saved[id] as? [String: Any] ?? current[id] as? [String: Any] ?? [:]
      if entry["value"] == nil { entry["value"] = ["parameters": parameters, "type": "standard"] }
      entry["enabled"] = true
      result[id] = entry
    }
    return result
  }
  /// Live state each shortcut should have: a missing entry or flag means on (the macOS default).
  static func liveStates(_ all: [String: Any]) -> [Int32: Bool] {
    var states: [Int32: Bool] = [:]
    for id in ids.keys { states[Int32(id)!] = ((all[id] as? [String: Any])?["enabled"] as? Bool) ?? true }
    return states
  }
  private static func write(_ change: (inout [String: Any]) -> Void) -> Bool {
    var all = (CFPreferencesCopyAppValue(key, domain) as? [String: Any]) ?? [:]
    change(&all)
    CFPreferencesSetAppValue(key, all as CFDictionary, domain)
    guard CFPreferencesAppSynchronize(domain) else { return false }
    // activateSettings does not reliably apply a change to a running session (macOS 26 keeps the shortcuts off
    // until the next login), so the session state is set directly too.
    let live = applyLive(liveStates(all))
    let process = Process()
    process.executableURL = URL(
      fileURLWithPath: "/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings")
    process.arguments = ["-u"]
    let activated: Bool
    do {
      try process.run()
      process.waitUntilExit()
      activated = process.terminationStatus == 0
    } catch { activated = false }
    // activateSettings exits 0 even when it changes nothing, so it decides only when the live call is unavailable.
    return live ?? activated
  }
  /// Sets the shortcuts in the current login session (CoreGraphics, private API); nil when it is unavailable.
  private static func applyLive(_ states: [Int32: Bool]) -> Bool? {
    typealias SetEnabled = @convention(c) (Int32, Bool) -> Int32
    guard let handle = dlopen(nil, RTLD_NOW), let symbol = dlsym(handle, "CGSSetSymbolicHotKeyEnabled") else {
      return nil
    }
    let setEnabled = unsafeBitCast(symbol, to: SetEnabled.self)
    // All of them are set even when one fails.
    return states.map { setEnabled($0.key, $0.value) == 0 }.allSatisfy { $0 }
  }
  /// Another Screenshot Note build (production, staging, local) still holds the shortcuts: it kept its takeover backup.
  static func heldByOtherBuild(
    backup: (String) -> [String: Any]? = { UserDefaults(suiteName: $0)?.dictionary(forKey: backupKey) }
  ) -> Bool {
    [AppEnvironment.production, .test, .local].contains { $0 != .current && backup($0.bundleID) != nil }
  }
}

/// Live macOS shortcuts (System Settings › Keyboard › Shortcuts) read from the current login session.
enum SystemHotkeys {
  struct Entry: Equatable {
    var enabled: Bool
    var key: UInt32
    var flags: UInt64
  }
  /// Symbolic hot key IDs to look at; macOS uses well under 300.
  private static let idRange: ClosedRange<Int32> = 0...300
  /// Every system shortcut with its combination (CoreGraphics, private API); empty when it is unavailable.
  static func live() -> [Entry] {
    typealias Pointer16 = UnsafeMutablePointer<UInt16>
    // CGSModifierFlags is 32 bit.
    typealias Get = @convention(c) (Int32, Pointer16, Pointer16, UnsafeMutablePointer<UInt32>) -> Int32
    typealias IsEnabled = @convention(c) (Int32) -> Bool
    guard let handle = dlopen(nil, RTLD_NOW), let getSymbol = dlsym(handle, "CGSGetSymbolicHotKeyValue"),
      let enabledSymbol = dlsym(handle, "CGSIsSymbolicHotKeyEnabled")
    else { return [] }
    let get = unsafeBitCast(getSymbol, to: Get.self)
    let isEnabled = unsafeBitCast(enabledSymbol, to: IsEnabled.self)
    return idRange.compactMap { id in
      var character: UInt16 = 0, key: UInt16 = 0, flags: UInt32 = 0
      guard get(id, &character, &key, &flags) == 0 else { return nil }
      return Entry(enabled: isEnabled(id), key: UInt32(key), flags: UInt64(flags))
    }
  }
  /// Carbon modifiers of a Shortcut as the modifier flags macOS stores for its shortcuts.
  static func flags(carbon modifiers: UInt32) -> UInt64 {
    var flags: UInt64 = 0
    if modifiers & UInt32(shiftKey) != 0 { flags |= UInt64(NSEvent.ModifierFlags.shift.rawValue) }
    if modifiers & UInt32(controlKey) != 0 { flags |= UInt64(NSEvent.ModifierFlags.control.rawValue) }
    if modifiers & UInt32(optionKey) != 0 { flags |= UInt64(NSEvent.ModifierFlags.option.rawValue) }
    if modifiers & UInt32(cmdKey) != 0 { flags |= UInt64(NSEvent.ModifierFlags.command.rawValue) }
    return flags
  }
  /// An enabled system shortcut has this combination, so macOS catches it before the app.
  static func takes(_ shortcut: Shortcut, from entries: [Entry]) -> Bool {
    let mask = UInt64(NSEvent.ModifierFlags([.shift, .control, .option, .command]).rawValue)
    let wanted = flags(carbon: shortcut.modifiers)
    return entries.contains { $0.enabled && $0.key == shortcut.key && $0.flags & mask == wanted }
  }
}

/// Whether the app's shortcut works now: registered by the app and not caught by an enabled macOS shortcut.
func shortcutAvailable(_ id: Int, hotkeys: Hotkeys, system: [SystemHotkeys.Entry]) -> Bool {
  hotkeys.isRegistered(id) && !SystemHotkeys.takes(Shortcut.load(id), from: system)
}

/// Whether settings offer to undo: the app holds ⇧⌘4/3/5, or the system shortcuts are off.
func macShortcutsTakenOver() -> Bool { usesMacShortcuts() || SystemScreenshotShortcuts.takenOver }

/// Takes over the macOS shortcuts and turns the system ones off; on failure restores the previous state and returns false.
@MainActor @discardableResult func applyMacShortcuts(_ hotkeys: Hotkeys) -> Bool {
  let defaults = UserDefaults.standard
  let previous = (1...3).map { defaults.data(forKey: "shortcut\($0)") }
  // Backup only on the first takeover, so undo restores the user's original settings.
  let original = SystemScreenshotShortcuts.backup
  let saved = original ?? SystemScreenshotShortcuts.snapshot()
  let systemOff = SystemScreenshotShortcuts.set(enabled: false)
  if systemOff, original == nil { defaults.set(saved, forKey: SystemScreenshotShortcuts.backupKey) }
  for id in 1...3 { defaults.set(try? JSONEncoder().encode(macShortcuts[id - 1]), forKey: "shortcut\(id)") }
  let errors = hotkeys.register()
  if !errors.isEmpty {
    for id in 1...3 {
      if let d = previous[id - 1] {
        defaults.set(d, forKey: "shortcut\(id)")
      } else {
        defaults.removeObject(forKey: "shortcut\(id)")
      }
    }
    _ = hotkeys.register()
    // System back to the state before this attempt; an earlier takeover stays.
    if original == nil {
      SystemScreenshotShortcuts.restore(saved)
      defaults.removeObject(forKey: SystemScreenshotShortcuts.backupKey)
    }
    showError(L("capture.hotkeys.takeOverFailed"))
    return false
  }
  // Without turning the system shortcuts off, macOS would still catch them first; then the user has to turn them off.
  if !systemOff {
    showError(
      L(
        "capture.hotkeys.notTurnOffSystem"
      ))
    if let keyboardSettingsURL { NSWorkspace.shared.open(keyboardSettingsURL) }
  }
  return true
}

/// Restores the app's default shortcuts and turns the system shortcuts on (key combinations from the takeover backup).
@MainActor func restoreMacShortcuts(_ hotkeys: Hotkeys) {
  for id in 1...3 { UserDefaults.standard.removeObject(forKey: "shortcut\(id)") }
  let errors = hotkeys.register()
  if !errors.isEmpty { showError(errors.joined(separator: "\n")) }
  // While another build still holds ⇧⌘4/3/5, the system shortcuts stay as this build found them.
  // Otherwise undo gives the system its shortcuts back, even when the backup recorded them as off
  // (taken over by another build that has since let them go); someone who had them off on purpose turns them off again.
  let backup = SystemScreenshotShortcuts.backup
  let restored =
    SystemScreenshotShortcuts.heldByOtherBuild()
    ? backup.map { SystemScreenshotShortcuts.restore($0) } ?? true
    : SystemScreenshotShortcuts.turnOn(keeping: backup)
  if restored {
    UserDefaults.standard.removeObject(forKey: SystemScreenshotShortcuts.backupKey)
  } else {
    showError(
      L(
        "capture.hotkeys.notTurnSystemScreenshot"
      ))
    if let keyboardSettingsURL { NSWorkspace.shared.open(keyboardSettingsURL) }
  }
}

final class Hotkeys {
  var refs: [EventHotKeyRef] = []
  var handler: EventHandlerRef?
  var callback: ((Int) -> Void)?
  private var monitor: Any?
  private var registered = Set<Int>()
  /// Registered with the system by the last register(); a shortcut another app holds is missing here.
  func isRegistered(_ id: Int) -> Bool { registered.contains(id) }
  private var lastTrigger: (Int, TimeInterval)?
  @discardableResult func trigger(_ id: Int, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
    if let last = lastTrigger, last.0 == id, time - last.1 < 0.2 { return false }
    lastTrigger = (id, time)
    callback?(id)
    return true
  }
  init() {
    var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(
      GetApplicationEventTarget(),
      { _, event, context in
        guard let context = context else { return OSStatus(eventNotHandledErr) }
        var id = EventHotKeyID()
        GetEventParameter(
          event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
          MemoryLayout<EventHotKeyID>.size, nil, &id)
        Unmanaged<Hotkeys>.fromOpaque(context).takeUnretainedValue().trigger(Int(id.id))
        return noErr
      }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
  }
  func register() -> [String] {
    for r in refs { UnregisterEventHotKey(r) }
    refs = []
    registered = []
    if let monitor {
      NSEvent.removeMonitor(monitor)
      self.monitor = nil
    }
    var errors: [String] = []
    for id in 1...3 {
      let s = Shortcut.load(id)
      // The default video shortcut is simply not registered when the user already has it for a screenshot.
      if id == 3, UserDefaults.standard.data(forKey: "shortcut3") == nil,
        (1...2).map(Shortcut.load).contains(where: { $0.key == s.key && $0.modifiers == s.modifiers })
      {
        continue
      }
      var ref: EventHotKeyRef?
      let status = RegisterEventHotKey(
        s.key, s.modifiers, EventHotKeyID(signature: 0x5343_4E54, id: UInt32(id)), GetApplicationEventTarget(), 0, &ref)
      // If registering the default video shortcut fails, no error is reported (otherwise it would block screenshot shortcut changes too).
      if status == noErr, let ref = ref {
        refs.append(ref)
        registered.insert(id)
      } else if id == 3, UserDefaults.standard.data(forKey: "shortcut3") == nil {
        continue
      } else {
        errors.append(LF("capture.hotkeys.alreadyUseChangeSettings", s.display))
      }
    }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, NSApp.keyWindow is ScreenshotPanel else { return event }
      if let button = NSApp.keyWindow?.firstResponder as? ShortcutButton, button.recording { return event }
      guard let id = (1...3).first(where: { self.registered.contains($0) && Shortcut.load($0).matches(event) }) else {
        return event
      }
      if !event.isARepeat { self.trigger(id) }
      return nil
    }
    return errors
  }
  /// Temporary Esc shortcut (id 4) during region selection, countdown and recording; register() does not remove it.
  static let escapeID = 4
  private var escapeRef: EventHotKeyRef?
  var escapeActive: Bool { escapeRef != nil }
  @discardableResult func setEscape(_ on: Bool) -> Bool {
    if on == escapeActive { return true }
    if !on {
      if let ref = escapeRef { UnregisterEventHotKey(ref) }
      escapeRef = nil
      return true
    }
    var ref: EventHotKeyRef?
    let status = RegisterEventHotKey(
      53, 0, EventHotKeyID(signature: 0x5343_4E54, id: UInt32(Self.escapeID)), GetApplicationEventTarget(), 0, &ref)
    if status == noErr { escapeRef = ref }
    return escapeActive
  }
  deinit {
    setEscape(false)
    if let monitor { NSEvent.removeMonitor(monitor) }
    for r in refs { UnregisterEventHotKey(r) }
    if let h = handler { RemoveEventHandler(h) }
  }
}
