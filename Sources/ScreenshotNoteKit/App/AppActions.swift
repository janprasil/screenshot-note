import AppKit

/// Folder offered to Shortcuts actions; only folders with a local directory.
public struct AppFolder: Equatable {
  public let id: String
  public let name: String
}

/// Result of one capture; the Shortcuts action waits until the screenshot reaches the session.
enum CaptureOutcome { case captured, cancelled, busy, failed }

/// App actions for App Intents (executable target); the same paths as the menu and the hotkeys.
@MainActor public enum AppActions {
  public enum Failure: Error, CustomLocalizedStringResourceConvertible {
    case notReady, unknownFolder, busy, cancelled, captureFailed, recordingFailed, recordingCancelled, textTooLong
    case lengthNotAllowed
    public var localizedStringResource: LocalizedStringResource {
      switch self {
      case .busy:
        return LocalizedStringResource(stringLiteral: L("app.actions.screenshotNoteAlreadyCapturing"))
      case .cancelled: return LocalizedStringResource(stringLiteral: L("app.actions.screenshotCancelled"))
      case .recordingCancelled: return LocalizedStringResource(stringLiteral: L("app.actions.screenRecordingCancelled"))
      case .recordingFailed: return LocalizedStringResource(stringLiteral: L("app.actions.screenRecordingNotStart"))
      case .captureFailed: return LocalizedStringResource(stringLiteral: L("app.actions.screenshotNotTaken"))
      case .notReady:
        return LocalizedStringResource(stringLiteral: L("app.actions.screenshotNoteStartingTry"))
      case .unknownFolder:
        return LocalizedStringResource(stringLiteral: L("common.folderNoLongerExists"))
      case .textTooLong:
        return LocalizedStringResource(
          stringLiteral: LF("app.actions.titleNoteTooLong", CaptureRequest.titleLimit, CaptureRequest.noteLimit))
      case .lengthNotAllowed:
        return LocalizedStringResource(stringLiteral: L("app.actions.recordingLengthNotAllowed"))
      }
    }
  }

  public static var folders: [AppFolder] {
    Topics.all.filter { !Topics.hasNoLocalDirectory($0) }.map { AppFolder(id: $0.id, name: $0.displayName) }
  }

  public static func capture(full: Bool, request: CaptureRequest) async throws {
    let app = try delegate()
    guard request.withinLimits else { throw Failure.textTooLong }
    if let folderID = request.folderID { _ = try topic(folderID) }
    try Task.checkCancellation()
    // A stopped shortcut closes the region selection; a screenshot already taken is still delivered.
    let outcome = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        app.capture(full: full, request: request) { continuation.resume(returning: $0) }
      }
    } onCancel: {
      Task { @MainActor in app.cancelPendingCapture?() }
    }
    switch outcome {
    case .captured: return
    case .cancelled: throw Failure.cancelled
    case .busy: throw Failure.busy
    case .failed: throw Failure.captureFailed
    }
  }
  /// Waits for the recording to start (after setup or countdown), not for it to end; a cancelled shortcut stops a pending recording.
  public static func record(request: CaptureRequest, maxSeconds: Int?, immediate: Bool) async throws {
    let app = try delegate()
    guard request.withinLimits else { throw Failure.textTooLong }
    guard maxSeconds.map(RecordingLimits.lengths.contains) ?? true else { throw Failure.lengthNotAllowed }
    guard !app.isBusy else { throw Failure.busy }
    if let folderID = request.folderID { _ = try topic(folderID) }
    try Task.checkCancellation()
    let outcome: RecordingController.StartOutcome = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        // The result comes exactly once: from the recording, or right away when the recording did not start at all.
        var resumed = false
        let finish = { (value: RecordingController.StartOutcome) in
          if !resumed {
            resumed = true
            continuation.resume(returning: value)
          }
        }
        app.startRecording(
          request: request, maxDuration: maxSeconds.map { TimeInterval(max(1, $0)) }, immediate: immediate,
          started: finish)
        // Without screen recording permission the state stays idle and the app shows its own error.
        if app.recording.state == .idle { finish(.failed) }
      }
    } onCancel: {
      // Only setup or countdown; a running recording no longer belongs to the shortcut.
      Task { @MainActor in if [.preparing, .counting].contains(app.recording.state) { app.recording.stop() } }
    }
    switch outcome {
    case .started: return
    case .cancelled: throw Failure.recordingCancelled
    case .failed: throw Failure.recordingFailed
    }
  }
  public static func resume() throws {
    let app = try delegate()
    guard app.composer != nil || !app.isBusy else { throw Failure.busy }
    app.resume()
  }
  public static func openFolder(_ id: String) throws {
    let app = try delegate()
    let folder = try topic(id)
    // Do not recreate a moved folder, otherwise the "folder directory missing" warning would disappear.
    guard !FolderDialogs.isMissing(folder) else { throw Failure.unknownFolder }
    try app.openFolderPath(folder.folder)
  }

  private static func delegate() throws -> AppDelegate {
    // Before startup finishes (setup, menu) the action would hit uninitialized state.
    guard let app = NSApp.delegate as? AppDelegate, app.settings != nil else { throw Failure.notReady }
    return app
  }
  private static func topic(_ id: String) throws -> Topic {
    guard let topic = Topics.all.first(where: { $0.id == id }), !Topics.hasNoLocalDirectory(topic) else {
      throw Failure.unknownFolder
    }
    return topic
  }
}
