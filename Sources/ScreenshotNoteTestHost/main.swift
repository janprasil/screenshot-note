import AppKit
import Carbon
import CoreGraphics

@testable import ScreenshotNoteKit

// Test host: the same switches as before in the app; the binary is not packaged into the .app.
// Line-buffered output to the pipe so PASS lines survive a test crash.
setvbuf(stdout, nil, _IOLBF, 0)
// The test host never checks for updates.
Updates.disabled = true
// No alert from a finished folder move either.
MainActor.assumeIsolated { FolderDialogs.showMessage = { _ in } }
// Tests and previews use their own temporary index.
if CommandLine.arguments.contains(where: {
  ($0.hasSuffix("-test") && $0 != "--preview-test") || $0 == "--design-export"
}) {
  SessionIndex.shared = SessionIndex(
    file: fm.temporaryDirectory.appendingPathComponent("sn-index-" + UUID().uuidString + ".json"))
  TemplateDefaults.shared = TemplateDefaults(
    store: UserDefaults(suiteName: "sn-test-" + UUID().uuidString)!, connection: { nil })
  // Everything is collected, so that a test of a folder sees only the switches of that folder.
  GlobalContext.defaults = UserDefaults(suiteName: "sn-test-" + UUID().uuidString)!
  setGlobalContext(everyPart)
}
/// Runs an async suite when `flag` is given and never returns then: no Dock icon, exit 0 on success, 1 on failure.
/// `timeout` ends a stuck run with a readable error before the caller's own timeout.
func runSuite(_ flag: String, _ name: String, timeout: Int? = nil, _ body: @escaping () async throws -> Void) {
  guard CommandLine.arguments.contains(flag) else { return }
  _ = NSApplication.shared
  NSApp.setActivationPolicy(.prohibited)
  if let timeout {
    DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeout)) {
      fputs("\(name) timed out after \(timeout) s.\n", stderr)
      exit(1)
    }
  }
  Task {
    do {
      try await body()
      exit(0)
    } catch {
      fputs("\(name) failed: \(error)\n", stderr)
      exit(1)
    }
  }
  dispatchMain()
}

runSuite("--folder-sync-self-test", "Cloud folder sync test", timeout: 75) { @MainActor in
  try await cloudFolderSyncTests()
}
runSuite("--folder-safety-self-test", "Folder safety test") { @MainActor in
  try await missingRootTests()
  try await windowDeleteTests()
  try await nestedFolderTests()
  try libraryFolderTests()
  try await subfolderTests()
  try await notFoundTransientTests()
  try await restoredContextTests()
  try await outboxNotFoundTests()
  outboxDispositionTableTests()
  writeParkedReasonTests()
  try await outboxFollowupTests()
  try await outboxReviewTests()
  try await stopSyncTests()
  try await cloudRenameTests()
  try await refreshQueueTests()
  try await linkedRemoteTests()
  print("Folder safety self-test passed")
}
runSuite("--folder-transfer-self-test", "Folder transfer test") { @MainActor in
  try await folderTransferTests()
  try await folderTransferScopeTests()
}
runSuite("--bridge-self-test", "Browser bridge test") { try await browserBridgeTests() }
runSuite("--link-self-test", "iPhone link test", timeout: 60) {
  try await linkHostTests()
  try await linkHandshakeTests()
  try await linkPairingSessionTests()
  try await linkDevicesTests()
  try await remoteCaptureTests()
  try await remoteBatchTests()
  try await remoteImageLimitTests()
  try remoteTargetTests()
  try await remoteStagingTests()
}
runSuite("--context-self-test", "Capture context test") { @MainActor in
  try await captureContextTests()
  try await macContextTests()
  try bridgeContractTests()
  try recordedPagesTests()
  try elementMappingTests()
  try videoElementTrackTests()
  try frozenScreensTests()
  try elementAnnotationTests()
  try videoElementEditorTests()
  try videoLayerTests()
  try videoClickTests()
  try curvedArrowTests()
  try textFitTests()
  try cloudAttachmentTests()
  try cloudAttachmentPolicyTests()
  try await videoElementUploadTests()
  print("Capture context self-test passed")
}
runSuite("--video-self-test", "Video quality test", timeout: 90) { @MainActor in try await videoQualityTests() }
runSuite("--cloud-self-test", "Native REST integration") { @MainActor in try await cloudIntegrationTest() }
runSuite("--cloud-live-self-test", "Live web test", timeout: 240) { @MainActor in try await cloudLiveTests() }

if CommandLine.arguments.contains("--self-test") {
  try cloudUnitTests()
  try serverMarkdownTests()
  try MainActor.assumeIsolated {
    try openInTests()
    try linkPairingWindowTests()
  }
  captureLinkTests()
  cliTests()
  let interactiveUITests = CommandLine.arguments.contains("--interactive-ui-tests")
  _ = NSApplication.shared
  NSApp.setActivationPolicy(interactiveUITests ? .accessory : .prohibited)
  AppLanguage.override = "cs"
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  try draftStagingTests(root: root)
  remoteIndicatorTests()
  try remoteDraftTests(root: root)
  try deleteLocalSessionTests(root: root)
  let (image, drawing, data) = annotationImageTests()
  let markdown = liveMarkdownTests()
  markdownToolbarTests()
  modalDialogTests(interactiveUITests: interactiveUITests)
  contextDialogTests()
  recordingDimTests(interactiveUITests: interactiveUITests)
  pickerAndAlertTests()
  cancelFirstAlertTests()
  MainActor.assumeIsolated { movingFolderStateTests() }
  MainActor.assumeIsolated { folderDialogUploadTests() }
  /// AppKit plays the closing of a window in a proxy window, which goes away only with a running loop.
  func waitForClosingWindows() {
    let until = Date().addingTimeInterval(5)
    while NSApp.windows.contains(where: \.isVisible) && Date() < until {
      RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
  }
  func probe(_ name: String) {
    let shown = NSApp.windows.filter(\.isVisible).map {
      "\(type(of: $0)) \($0.frame) alpha \($0.alphaValue) level \($0.level.rawValue) \(String(describing: $0.delegate))"
    }
    print("PROBE", name, "reduceMotion", NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, shown)
  }
  probe("start")
  MainActor.assumeIsolated { folderSettingsTests() }
  probe("folderSettings")
  for round in 1...20 {
    try MainActor.assumeIsolated { try newFolderFromSessionTests() }
    probe("round \(round)")
    waitForClosingWindows()
    probe("round \(round) after waiting")
  }
  probe("newFolder")
  menuIconTests()
  probe("menuIconTests")
  editingMenuTests(markdown: markdown)
  let rectangle = try annotationModelTests(drawing: drawing, data: data, root: root)
  annotationUndoShortcutTests(image: image)
  annotationWindowSizeTests()
  probe("annotationWindowSizeTests")
  videoFillWarningTests(image: image)
  try annotationCanvasTests(image: image, rectangle: rectangle, root: root, interactiveUITests: interactiveUITests)
  print(
    "PASS: drawing/crop mouse interaction, tool cursors, transparent inline text alignment, formatting actions (modal UI tests run only with --interactive-ui-tests)"
  )
  print("PASS: image-dependent editor dimensions and screen limits")
  print("PASS: object selection, properties, deletion, undo, crop dimensions and editable annotation persistence")
  print("PASS: Select All responder command and editing menu shortcut")
  print("PASS: live Markdown headings, bold text, source and selection preserved")
  try sessionNamingTests(root: root)
  probe("sessionNamingTests")
  let (topic, topicRoot, topicDest) = try topicSessionTests(root: root)
  let (compose, deleteRoot, remove) = try composerImageTests(topic: topic, topicRoot: topicRoot)
  captureControlTests(compose: compose, remove: remove, topic: topic, deleteRoot: deleteRoot)
  try cancelAndRecoveryTests(root: root, topic: topic)
  try recordingBackupTests(root: root.appendingPathComponent("backup"))
  try MainActor.assumeIsolated { try recordingTargetTests() }
  assert(Shortcut(key: 103, modifiers: UInt32(256), name: "\u{F70E}").display == "⌘F11")
  assert(Shortcut.keyName(122, fallback: "?") == "F1" && Shortcut.keyName(111, fallback: "?") == "F12")
  print(
    "PASS: topic persistence/routing, combined append preserving existing content, separate sessions, image removal and F-key labels"
  )
  macShortcutTests()
  probe("macShortcutTests")
  recordingSetupTests()
  let panel = panelTests()
  try compactComposerTests(panel: panel, compose: compose, deleteRoot: deleteRoot, topic: topic)
  try previousSessionTests(root: root, topic: topic, topicDest: topicDest)
  try languageTests(root: root)
  try updateTests()
  probe("updateTests")
  print(
    "PASS: updater starts only in production builds with an HTTPS feed and public key, never in tests; release candidates are opt-in"
  )
  try onboardingTests()
  probe("onboardingTests")
  try MainActor.assumeIsolated { try sessionTagsTests() }
  print("PASS: first-run guide shows only on a fresh install or an unfinished guide; existing installs are marked done")
  let (loadedMany, manyRoot) = try customTemplateTests(root: root, topic: topic)
  try combinedFileTemplateTests(root: root, topic: topic)
  imageNoteRemovalTests(loadedMany: loadedMany, manyRoot: manyRoot)
  if !interactiveUITests {
    waitForClosingWindows()
    let visible = NSApp.windows.filter(\.isVisible)
    assert(
      visible.isEmpty,
      visible.map { "\(type(of: $0)) \($0.title) \($0.frame) \(String(describing: $0.delegate))" }.joined(
        separator: "; "))
    print("PASS: default regression checks opened no visible windows")
  }
  print("PASS: titles, Markdown headings, multiple images, legacy drafts, annotations PNG dimensions")
  exit(0)
}

fputs(
  "Usage: ScreenshotNote --self-test [--interactive-ui-tests] | --folder-transfer-self-test | --bridge-self-test | --cloud-self-test | --folder-sync-self-test\n",
  stderr)
exit(2)
