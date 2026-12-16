import AppKit

/// Složka nabízená akcím Zkratek; jen složky s místním adresářem.
public struct AppFolder: Equatable {
  public let id: String
  public let name: String
}

/// Výsledek jednoho snímku; akce Zkratek čeká, až snímek dorazí do relace.
enum CaptureOutcome { case captured, cancelled, busy, failed }

/// Akce appky pro App Intents (executable target); stejné cesty jako menu a zkratky.
@MainActor public enum AppActions {
  public enum Failure: Error, CustomLocalizedStringResourceConvertible {
    case notReady, unknownFolder, busy, cancelled, captureFailed, recordingFailed, recordingCancelled
    public var localizedStringResource: LocalizedStringResource {
      switch self {
      case .busy:
        return LocalizedStringResource(stringLiteral: L("Screenshot Note právě snímá, nahrává nebo vybírá relaci."))
      case .cancelled: return LocalizedStringResource(stringLiteral: L("Snímek byl zrušen."))
      case .recordingCancelled: return LocalizedStringResource(stringLiteral: L("Záznam obrazovky byl zrušen."))
      case .recordingFailed: return LocalizedStringResource(stringLiteral: L("Záznam obrazovky se nepodařilo spustit."))
      case .captureFailed: return LocalizedStringResource(stringLiteral: L("Snímek se nepodařilo pořídit."))
      case .notReady:
        return LocalizedStringResource(stringLiteral: L("Screenshot Note se ještě spouští, zkus to znovu."))
      case .unknownFolder:
        return LocalizedStringResource(stringLiteral: L("Složka už neexistuje nebo nemá místní adresář."))
      }
    }
  }

  public static var folders: [AppFolder] {
    Topics.all.filter { !Topics.hasNoLocalDirectory($0) }.map { AppFolder(id: $0.id, name: $0.displayName) }
  }

  public static func capture(full: Bool, request: CaptureRequest) async throws {
    let app = try delegate()
    if let folderID = request.folderID { _ = try topic(folderID) }
    try Task.checkCancellation()
    // Zastavená zkratka zavře výběr oblasti; pořízený snímek už doručí.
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
  /// Čeká na začátek záznamu (po nastavení nebo odpočtu), ne na jeho konec; zrušená zkratka čekající záznam zastaví.
  public static func record(request: CaptureRequest, maxSeconds: Int?, immediate: Bool) async throws {
    let app = try delegate()
    guard !app.isBusy else { throw Failure.busy }
    if let folderID = request.folderID { _ = try topic(folderID) }
    try Task.checkCancellation()
    let outcome: RecordingController.StartOutcome = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        // Výsledek přijde právě jednou: ze záznamu, nebo hned, když se záznam vůbec nespustil.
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
        // Bez oprávnění k záznamu obrazovky zůstane stav idle a appka ukáže vlastní chybu.
        if app.recording.state == .idle { finish(.failed) }
      }
    } onCancel: {
      // Jen nastavení nebo odpočet; běžící záznam už zkratce nepatří.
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
    // Přesunutou složku znovu nevytvářet, jinak by zmizelo upozornění „Chybí adresář složky“.
    guard !FolderDialogs.isMissing(folder) else { throw Failure.unknownFolder }
    try app.openFolderPath(folder.folder)
  }

  private static func delegate() throws -> AppDelegate {
    // Bez dokončeného startu (nastavení, menu) by akce narazila na neinicializovaný stav.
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
