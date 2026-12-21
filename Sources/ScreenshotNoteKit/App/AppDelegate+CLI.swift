import Foundation

extension AppDelegate {
  static let cliServer = CLIServer { arguments in await AppDelegate.performCLI(arguments) }

  /// Runs a CLI request through the same AppActions as Shortcuts; arguments are parsed again here, not trusted.
  static func performCLI(_ arguments: [String]) async -> [String: Any] {
    guard case .command(let command) = CLICommand.parse(arguments) else {
      return ["result": CLICommand.Outcome.invalid.rawValue]
    }
    do {
      switch command {
      case .listFolders:
        let folders = await MainActor.run { () -> [AppFolder] in
          saveCLIFolders()
          return AppActions.folders
        }
        return ["result": CLICommand.Outcome.ok.rawValue, "folders": CLIChannel.folderList(folders)]
      case .capture(let full, let request): try await AppActions.capture(full: full, request: request)
      case .record(let request, let seconds, let immediate):
        try await AppActions.record(request: request, maxSeconds: seconds, immediate: immediate)
      }
      return ["result": CLICommand.Outcome.ok.rawValue]
    } catch let failure as AppActions.Failure {
      return ["result": await CLICommand.Outcome(failure).rawValue]
    } catch is CancellationError {
      return ["result": CLICommand.Outcome.cancelled.rawValue]
    } catch {
      return ["result": CLICommand.Outcome.failed.rawValue]
    }
  }

  /// Folder list for `--list-folders` while the app is not running; a stale list is fine, the app checks the folder.
  @MainActor static func saveCLIFolders() {
    bestEffort("CLI folder list") {
      try CLIChannel.foldersJSON(AppActions.folders).write(to: CLIChannel.foldersFile, options: .atomic)
    }
  }
}
