import AppKit
import BridgeWire
import Carbon
import ScreenshotNoteLink

@testable import ScreenshotNoteKit

// --self-test: remote shot indicator, dialogs, menus, shortcuts and recording setup.

func remoteIndicatorTests() {
  // Remote screenshot indicator: a prompt, approval for 10 min, without an answer a decline.
  // Own suite: a failed assert kills the process before any defer, so the app's settings stay untouched.
  let suite = "ScreenshotNoteTests.\(UUID().uuidString)"
  RemoteSettings.defaults = UserDefaults(suiteName: suite)!
  defer {
    RemoteSettings.defaults.removePersistentDomain(forName: suite)
    RemoteSettings.defaults = .standard
  }
  RemoteSettings.shutterSound = false
  let hud = RemoteHUD()
  let phone = UUID()
  hud.presents = false
  var answers: [Bool] = []
  RemoteSettings.confirmEach = false
  assert(!hud.needsConfirmation(phone))
  hud.confirm(device: phone, name: "iPhone", within: 5) { answers.append($0) }
  assert(answers == [true] && !hud.isAsking)
  RemoteSettings.confirmEach = true
  assert(hud.needsConfirmation(phone))
  hud.confirm(device: phone, name: "iPhone", within: 5) { answers.append($0) }
  assert(hud.isAsking && hud.isVisible)
  // A second simultaneous prompt is declined.
  hud.confirm(device: UUID(), name: "iPhone 2", within: 5) { answers.append($0) }
  assert(answers == [true, false])
  hud.answerForTest(true, allowFor: RemoteHUD.allowWindow)
  assert(answers == [true, false, true] && !hud.isAsking && !hud.isVisible && !hud.needsConfirmation(phone))
  hud.now = { RemoteCaptureService.uptime() + RemoteHUD.allowWindow + 1 }
  assert(hud.needsConfirmation(phone))
  hud.confirm(device: phone, name: "iPhone", within: 0.05) { answers.append($0) }
  let until = Date().addingTimeInterval(2)
  while hud.isAsking && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
  assert(answers == [true, false, true, false])
  hud.shot(name: "iPhone", index: 3, session: "Onboarding")
  assert(hud.isVisible)
  hud.hideForCapture()
  assert(!hud.isVisible)
  // Cards differ in height; the panel takes the size of each new card, never the previous one.
  let shown = RemoteHUD()
  let result = BatchResult(
    batchID: UUID(), sessionID: "s", delivered: 2, skippedDuplicates: 1,
    notices: [.duplicatesSkipped, .itemsMissingOnPhone])
  shown.preview(name: "iPhone")
  assert(shown.sizesForTest.map { $0.panel.height == 64 && $0.card.height == 64 } == true)
  shown.delivered(device: phone, name: "iPhone", result: result, session: "Onboarding")
  assert(shown.sizesForTest.map { $0.panel.height == 110 && $0.card.height == 110 } == true, "HUD grows")
  shown.hideForCapture()
  shown.preview(name: "iPhone")
  assert(shown.sizesForTest.map { $0.panel.height == 64 && $0.card.height == 64 } == true, "HUD shrinks")
  shown.hideForCapture()
  print(
    "PASS: remote shot indicator: asks on the Mac when confirming is on, allows a phone for 10 minutes, declines without an answer, hides before the next shot"
  )
}

func modalDialogTests(interactiveUITests: Bool) {
  // ModalDialog: the shared panel setup, and closing the window ends the modal loop but keeps the window.
  let modal = ModalDialog()
  modal.makeWindow(width: 200, height: 100, style: .resizable)
  assert(
    modal.window is ScreenshotPanel && modal.window.delegate === modal
      && modal.window.styleMask == [.nonactivatingPanel, .resizable] && modal.window.frame.size.width == 200)
  if interactiveUITests {
    var timedOut = false
    let close = Timer(timeInterval: 0.05, repeats: false) { _ in assert(!modal.windowShouldClose(modal.window)) }
    RunLoop.main.add(close, forMode: .modalPanel)
    let timeout = Timer(timeInterval: 3, repeats: false) { _ in
      timedOut = true
      NSApp.abortModal()
    }
    RunLoop.main.add(timeout, forMode: .modalPanel)
    modal.window.setFrameOrigin(NSPoint(x: -12000, y: -12000))
    assert(modal.runModal(export: "unused"))
    timeout.invalidate()
    assert(!timedOut && !modal.window.isVisible)
  } else {
    assert(!modal.windowShouldClose(modal.window))
  }
  print("PASS: modal dialog panel setup; closing the window stops the modal loop and keeps the window")
}

func recordingDimTests(interactiveUITests: Bool) {
  // The rest of the recorded screen and the other screens, never the region itself.
  let screen = CGRect(x: 0, y: 0, width: 1000, height: 800), other = CGRect(x: 1000, y: 100, width: 500, height: 400)
  let region = CGRect(x: 100, y: 200, width: 300, height: 250)
  let strips = RecordingDim.strips(of: screen, around: region)
  func area(_ rects: [CGRect]) -> CGFloat { rects.reduce(0) { $0 + $1.width * $1.height } }
  func overlaps(_ a: CGRect, _ b: CGRect) -> Bool { !a.intersection(b).isEmpty }
  assert(
    strips.count == 4 && area(strips) == area([screen]) - area([region])
      && strips.allSatisfy { strip in
        screen.contains(strip) && !overlaps(strip, region) && strips.filter { overlaps($0, strip) }.count == 1
      }, "\(strips)")
  assert(RecordingDim.strips(of: screen, around: screen).isEmpty)
  assert(RecordingDim.strips(of: other, around: region) == [other])
  // A region in the corner has nothing on two sides.
  assert(RecordingDim.strips(of: screen, around: CGRect(x: 0, y: 0, width: 300, height: 250)).count == 2)
  if interactiveUITests, let main = NSScreen.screens.first?.frame {
    // The strip at the top reaches under the menu bar; AppKit must not push it down over the region.
    let region = main.insetBy(dx: 200, dy: 200)
    let dim = RecordingDim(around: region, screens: [main])
    let frames = dim.windows.map(\.frame)
    assert(frames == RecordingDim.strips(of: main, around: region), "dimming moved to \(frames)")
    assert(dim.windows.allSatisfy { $0.isVisible && $0.ignoresMouseEvents })
    let windows = dim.windows
    dim.close()
    assert(windows.allSatisfy { !$0.isVisible })
  }
  print("PASS: dimming covers everything outside the recorded region and nothing of it")
}

func pickerAndAlertTests() {
  let start = fm.temporaryDirectory
  let picker = directoryPanel(message: "m", start: start)
  assert(
    picker.canChooseDirectories && !picker.canChooseFiles && picker.canCreateDirectories
      && picker.prompt == L("ui.choose")
      && picker.message == "m" && picker.directoryURL?.standardizedFileURL == start.standardizedFileURL)
  let systemPrompt = NSOpenPanel().prompt
  assert(directoryPanel(prompt: nil).prompt == systemPrompt && directoryPanel(prompt: "p").prompt == "p")
  let alert = makeAlert("t", "i", buttons: ["a", "b", "c"], escape: true, onTop: true)
  assert(
    alert.messageText == "t" && alert.informativeText == "i" && alert.buttons.map(\.title) == ["a", "b", "c"]
      && alert.buttons[2].keyEquivalent == "\u{1b}" && alert.window.level == .modalPanel && alert.alertStyle == .warning
  )
  let plain = makeAlert("t", buttons: ["a", "b"])
  assert(plain.buttons[1].keyEquivalent != "\u{1b}" && plain.window.level != .modalPanel)
  let host = CALayer()
  host.bounds = CGRect(x: 0, y: 0, width: 200, height: 100)
  assert(!celebrate(in: host, reduceMotion: true) && host.sublayers == nil)
  assert(celebrate(in: host, reduceMotion: false) && host.sublayers?.first is CAEmitterLayer)
  print("PASS: directory picker, plain alert setup and confetti that Reduce Motion skips")
}

private final class ClickCounter: NSObject {
  var clicks = 0
  @objc func click() { clicks += 1 }
}

func cancelFirstAlertTests() {
  let language = AppLanguage.override
  defer { AppLanguage.override = language }
  for next in ["en", "cs"] {
    AppLanguage.override = next
    let alert = FolderDialogs.leftOutAlert(
      Topic(id: "a", name: "A", detail: "", folder: "/a", combined: false, combinedFile: ""),
      [TransferProblem(path: "a/b/c", reason: .depth)])
    alert.layout()
    let list = (alert.accessoryView as? NSScrollView)?.documentView as? NSTextView
    assert(list?.string.isEmpty == false && list?.acceptsFirstResponder == false, "the list takes Return in " + next)
    let counter = ClickCounter()
    alert.buttons[0].target = counter
    alert.buttons[0].action = #selector(ClickCounter.click)
    assert(alert.buttons[0].keyEquivalent == "\r", "Return in " + next)
    let esc = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: alert.window.windowNumber,
      context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
    assert(alert.window.performKeyEquivalent(with: esc) && counter.clicks == 1, "Esc in " + next)
  }
  print("PASS: the dialog about items that cannot move cancels with Return and Esc in both languages")
}

/// Issue #261: the folder list and detail show a move that waits for its next attempt.
@MainActor func movingFolderStateTests() {
  let c = cloudFixtureConnection()
  let topic = Topic(id: "moving", name: "Moving", detail: "", folder: "/tmp/moving", combined: false, combinedFile: "")
  let settings = TopicSettings(connection: { c })
  settings.previewDefaultID = ""
  settings.list = [topic]
  settings.editingID = topic.id
  func texts(_ view: NSView) -> [String] {
    ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts)
  }
  for moving in [false, true] {
    settings.isMoving = { moving && $0.id == topic.id }
    settings.show(present: false, reload: false)
    let row = settings.tableView(settings.table, viewFor: nil, row: 0)!
    assert(texts(row).contains(L("folders.settings.turningSyncEllipsis")) == moving, "\(texts(row))")
    assert(row.subviews.contains { $0 is NSProgressIndicator } == moving)
    assert((settings.syncCaption.stringValue == L("folders.settings.moveContinues")) == moving)
    // A waiting move can be started again by hand.
    assert(settings.syncButton.isEnabled)
  }
  print("PASS: folder settings show an unfinished move to the cloud in the list and in the detail")
}

func menuIconTests() {
  let menuImage = menuIcon("folder")
  assert(menuImage?.isTemplate == true && menuImage?.size == NSSize(width: 18, height: 18))
  assert(menuIcon("no.such.symbol.screenshot-note") == nil)
  print("PASS: status menu icons are 18 pt templates")
}

func macShortcutTests() {
  // The macOS shortcuts toggle recognizes only the complete ⇧⌘4/3/5 set.
  let savedShortcuts = (1...3).map { UserDefaults.standard.data(forKey: "shortcut\($0)") }
  for id in 1...3 { UserDefaults.standard.removeObject(forKey: "shortcut\(id)") }
  assert(!usesMacShortcuts())
  assert((1...3).map { Shortcut.load($0).display } == ["⌘F11", "⌘F12", "⌘F10"])
  for id in 1...3 {
    UserDefaults.standard.set(try! JSONEncoder().encode(macShortcuts[id - 1]), forKey: "shortcut\(id)")
  }
  assert(usesMacShortcuts())
  assert(macShortcuts.map(\.display) == ["⇧⌘4", "⇧⌘3", "⇧⌘5"])
  UserDefaults.standard.removeObject(forKey: "shortcut3")
  assert(!usesMacShortcuts())
  // The backup of system shortcuts keeps the restore offer even after one app shortcut changes.
  let savedBackup = UserDefaults.standard.object(forKey: SystemScreenshotShortcuts.backupKey)
  UserDefaults.standard.removeObject(forKey: SystemScreenshotShortcuts.backupKey)
  assert(!macShortcutsTakenOver())
  UserDefaults.standard.set(["30": ["enabled": false]], forKey: SystemScreenshotShortcuts.backupKey)
  assert(macShortcutsTakenOver() && SystemScreenshotShortcuts.backup?["30"] != nil)
  // Undo turns the system shortcuts on even when the backup holds them as off
  // (another build took them over first).
  let savedOff: [String: Any] = [
    "30": ["enabled": false, "value": ["parameters": [52, 21, 1_179_648], "type": "standard"]]
  ]
  let on = SystemScreenshotShortcuts.enabledEntries(saved: savedOff, current: ["28": ["enabled": false]])
  let entries = on.values.compactMap { $0 as? [String: Any] }
  assert(Set(on.keys) == ["28", "30", "184"] && entries.allSatisfy { $0["enabled"] as? Bool == true })
  let value184 = (on["184"] as? [String: Any])?["value"] as? [String: Any]
  assert(value184?["parameters"] as? [Int] == [53, 23, 1_179_648])
  // A missing entry or flag is the macOS default, on.
  let live = SystemScreenshotShortcuts.liveStates(["30": ["enabled": false], "28": [:]])
  assert(live == [28: true, 30: false, 184: true])
  // An app shortcut is unavailable while an enabled macOS shortcut has the same combination.
  let shiftCommand4 = Shortcut(key: 21, modifiers: UInt32(shiftKey | cmdKey), name: "4")
  assert(SystemHotkeys.flags(carbon: shiftCommand4.modifiers) == 0x120000)
  let systemArea = SystemHotkeys.Entry(enabled: true, key: 21, flags: 0x120000)
  assert(SystemHotkeys.takes(shiftCommand4, from: [systemArea]))
  assert(!SystemHotkeys.takes(shiftCommand4, from: [SystemHotkeys.Entry(enabled: false, key: 21, flags: 0x120000)]))
  // ⌃⇧⌘4 (to the clipboard) is another combination; device flags beyond the four modifiers do not count.
  assert(!SystemHotkeys.takes(shiftCommand4, from: [SystemHotkeys.Entry(enabled: true, key: 21, flags: 0x160000)]))
  let withDeviceFlag = SystemHotkeys.Entry(enabled: true, key: 21, flags: 0x120000 | 0x800000)
  assert(SystemHotkeys.takes(shiftCommand4, from: [withDeviceFlag]))
  // Only another build's backup counts as holding the shortcuts.
  let others = [AppEnvironment.production, .test, .local].filter { $0 != .current }.map(\.bundleID)
  assert(!SystemScreenshotShortcuts.heldByOtherBuild { $0 == AppEnvironment.current.bundleID ? [:] : nil })
  assert(SystemScreenshotShortcuts.heldByOtherBuild { $0 == others[0] ? ["30": ["enabled": false]] : nil })
  if let savedBackup {
    UserDefaults.standard.set(savedBackup, forKey: SystemScreenshotShortcuts.backupKey)
  } else {
    UserDefaults.standard.removeObject(forKey: SystemScreenshotShortcuts.backupKey)
  }
  for id in 1...3 {
    if let d = savedShortcuts[id - 1] {
      UserDefaults.standard.set(d, forKey: "shortcut\(id)")
    } else {
      UserDefaults.standard.removeObject(forKey: "shortcut\(id)")
    }
  }
  print("PASS: macOS shortcut set detection")
}

func recordingSetupTests() {
  // Recording settings: full screen with a 3 s countdown by default, the front window maps to full screen, a region without an area cannot start.
  let keys = ["recordingTarget", "recordingCountdownEnabled", "recordingCountdown", "recordingRegion"]
  let savedSetup = keys.map { UserDefaults.standard.object(forKey: $0) }
  for key in keys { UserDefaults.standard.removeObject(forKey: key) }
  assert(
    RecordingPreferences.target == .screen && RecordingPreferences.countdownEnabled
      && RecordingPreferences.countdown == 3 && RecordingPreferences.region == nil)
  UserDefaults.standard.set("window", forKey: "recordingTarget")
  assert(RecordingPreferences.target == .screen)
  var choices: [RecordingSetup.Choice?] = []
  let setup = RecordingSetup { choices.append($0) }
  assert(setup.target == .screen && setup.canStart && setup.usesCountdown && setup.countdownSeconds == 3)
  setup.choose(.region)
  assert(!setup.canStart)
  setup.confirm()
  assert(choices.isEmpty)
  if let display = NSScreen.screens.first {
    let area = CGRect(x: display.frame.minX + 100, y: display.frame.minY + 100, width: 320, height: 200)
    setup.setRegion(area, on: display)
    assert(setup.canStart)
    setup.setCountdown(enabled: true, seconds: 10)
    setup.setCountdown(enabled: true, seconds: 7)
    assert(setup.countdownSeconds == 10)
    setup.setCountdown(enabled: false)
    setup.confirm()
    assert(
      choices.count == 1 && choices[0]?.target == .region && choices[0]?.region == area && choices[0]?.countdown == 0)
    // The choices are saved for the next recording.
    assert(
      RecordingPreferences.target == .region && !RecordingPreferences.countdownEnabled && recordingCountdown == 10
        && RecordingPreferences.region == area)
    setup.confirm()
    assert(choices.count == 1)
  }
  let cancelled = RecordingSetup { choices.append($0) }
  cancelled.dismiss()
  assert(choices.last! == nil)
  for (key, value) in zip(keys, savedSetup) {
    if let value {
      UserDefaults.standard.set(value, forKey: key)
    } else {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }
  print("PASS: recording setup defaults, region requirement, countdown choice and saved preferences")
}
