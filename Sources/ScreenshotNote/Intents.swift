import AppIntents
import ScreenshotNoteKit

// build.sh (appintentsmetadataprocessor) generates the action metadata from this module only.
// Texts are Localizable.strings keys in English (Apple convention); the system translates them from the bundle.

struct FolderEntity: AppEntity {
  static var typeDisplayRepresentation: TypeDisplayRepresentation = "Folder"
  static var defaultQuery = FolderQuery()
  let id: String
  let name: String
  var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct FolderQuery: EntityStringQuery {
  @MainActor func entities(for identifiers: [String]) async throws -> [FolderEntity] {
    AppActions.folders.filter { identifiers.contains($0.id) }.map(FolderEntity.init)
  }
  @MainActor func suggestedEntities() async throws -> [FolderEntity] { AppActions.folders.map(FolderEntity.init) }
  @MainActor func entities(matching string: String) async throws -> [FolderEntity] {
    AppActions.folders.filter { $0.name.localizedCaseInsensitiveContains(string) }.map(FolderEntity.init)
  }
}

extension FolderEntity {
  init(_ folder: AppFolder) { self.init(id: folder.id, name: folder.name) }
}

struct CaptureAreaIntent: AppIntent {
  static var title: LocalizedStringResource = "Capture area"
  static var description = IntentDescription(
    "Selects an area of the screen and adds the screenshot to the current session, or saves it right away as a new session. The folder applies only to a new session, the heading only to a session without one."
  )
  static var openAppWhenRun = true
  @Parameter(title: "Folder") var folder: FolderEntity?
  @Parameter(title: "Title") var heading: String?
  @Parameter(title: "Screenshot note") var note: String?
  @Parameter(title: "Save right away as a new session", default: false) var saveNow: Bool
  @MainActor func perform() async throws -> some IntentResult {
    try await AppActions.capture(
      full: false, request: CaptureRequest(folderID: folder?.id, title: heading, note: note, saveNow: saveNow))
    return .result()
  }
}

struct CaptureFullScreenIntent: AppIntent {
  static var title: LocalizedStringResource = "Capture full screen"
  static var description = IntentDescription(
    "Captures the full screen like the menu item and adds the screenshot to the current session, or saves it right away as a new session. The folder applies only to a new session, the heading only to a session without one."
  )
  static var openAppWhenRun = true
  @Parameter(title: "Folder") var folder: FolderEntity?
  @Parameter(title: "Title") var heading: String?
  @Parameter(title: "Screenshot note") var note: String?
  @Parameter(title: "Save right away as a new session", default: false) var saveNow: Bool
  @MainActor func perform() async throws -> some IntentResult {
    try await AppActions.capture(
      full: true, request: CaptureRequest(folderID: folder?.id, title: heading, note: note, saveNow: saveNow))
    return .result()
  }
}

/// Recording lengths to choose from: must match RecordingLimits.lengths (shared with the CLI); AppActions.record refuses
/// any other value. Without one the recording ends at RecordingLimits.maxDuration.
enum RecordingLength: Int, AppEnum {
  case s5 = 5
  case s10 = 10
  case s15 = 15
  case s30 = 30
  case s45 = 45
  case s60 = 60
  static var typeDisplayRepresentation: TypeDisplayRepresentation = "Recording length"
  static var caseDisplayRepresentations: [RecordingLength: DisplayRepresentation] = [
    .s5: "5 s", .s10: "10 s", .s15: "15 s", .s30: "30 s", .s45: "45 s", .s60: "60 s",
  ]
}

struct RecordScreenIntent: AppIntent {
  static var title: LocalizedStringResource = "Record video"
  static var description = IntentDescription(
    "Records the screen. Without a length you stop the recording yourself, at most after 10 minutes. Start immediately skips the setup and uses the last choice (screen or area, countdown)."
  )
  static var openAppWhenRun = true
  @Parameter(title: "Folder") var folder: FolderEntity?
  @Parameter(title: "Maximum length") var length: RecordingLength?
  @Parameter(title: "Start immediately", default: false) var immediate: Bool
  @Parameter(title: "Title") var heading: String?
  @Parameter(title: "Screenshot note") var note: String?
  @Parameter(title: "Save right away as a new session", default: false) var saveNow: Bool
  @MainActor func perform() async throws -> some IntentResult {
    try await AppActions.record(
      request: CaptureRequest(folderID: folder?.id, title: heading, note: note, saveNow: saveNow),
      maxSeconds: length?.rawValue, immediate: immediate)
    return .result()
  }
}

struct ResumeDraftIntent: AppIntent {
  static var title: LocalizedStringResource = "Open a session"
  static var description = IntentDescription("Opens the current session or a list of saved sessions.")
  static var openAppWhenRun = true
  @MainActor func perform() async throws -> some IntentResult {
    try AppActions.resume()
    return .result()
  }
}

struct OpenFolderIntent: AppIntent {
  static var title: LocalizedStringResource = "Open folder in Finder"
  static var description = IntentDescription("Opens the folder’s local directory in Finder.")
  @Parameter(title: "Folder") var folder: FolderEntity
  @MainActor func perform() async throws -> some IntentResult {
    try AppActions.openFolder(folder.id)
    return .result()
  }
}

struct ScreenshotNoteShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: CaptureAreaIntent(),
      phrases: ["Capture area with \(.applicationName)", "Screenshot an area with \(.applicationName)"],
      shortTitle: "Capture area", systemImageName: "viewfinder")
    AppShortcut(
      intent: CaptureFullScreenIntent(), phrases: ["Capture full screen with \(.applicationName)"],
      shortTitle: "Capture full screen", systemImageName: "display")
    AppShortcut(
      intent: RecordScreenIntent(), phrases: ["Record video with \(.applicationName)"], shortTitle: "Record video",
      systemImageName: "record.circle")
    AppShortcut(
      intent: ResumeDraftIntent(), phrases: ["Open a session in \(.applicationName)"], shortTitle: "Open a session",
      systemImageName: "square.and.pencil")
  }
}
