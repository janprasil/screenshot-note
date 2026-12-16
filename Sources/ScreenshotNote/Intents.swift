import AppIntents
import ScreenshotNoteKit

// Metadata akcí generuje build.sh (appintentsmetadataprocessor) jen z tohoto modulu.
// Texty jsou klíče z Localizable.strings (český originál = klíč), systém je překládá z bundlu.

struct FolderEntity: AppEntity {
  static var typeDisplayRepresentation: TypeDisplayRepresentation = "Složka"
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
  static var title: LocalizedStringResource = "Vyfotit oblast"
  static var description = IntentDescription(
    "Vybere oblast obrazovky a přidá snímek do rozpracované relace, nebo ho hned uloží jako novou relaci. Složka platí jen pro novou relaci, nadpis jen pro relaci bez nadpisu."
  )
  static var openAppWhenRun = true
  @Parameter(title: "Složka") var folder: FolderEntity?
  @Parameter(title: "Nadpis") var heading: String?
  @Parameter(title: "Poznámka ke snímku") var note: String?
  @Parameter(title: "Hned uložit jako novou relaci", default: false) var saveNow: Bool
  @MainActor func perform() async throws -> some IntentResult {
    try await AppActions.capture(
      full: false, request: CaptureRequest(folderID: folder?.id, title: heading, note: note, saveNow: saveNow))
    return .result()
  }
}

struct CaptureFullScreenIntent: AppIntent {
  static var title: LocalizedStringResource = "Vyfotit celou obrazovku"
  static var description = IntentDescription(
    "Vyfotí celou obrazovku stejně jako položka v menu a přidá snímek do rozpracované relace, nebo ho hned uloží jako novou relaci. Složka platí jen pro novou relaci, nadpis jen pro relaci bez nadpisu."
  )
  static var openAppWhenRun = true
  @Parameter(title: "Složka") var folder: FolderEntity?
  @Parameter(title: "Nadpis") var heading: String?
  @Parameter(title: "Poznámka ke snímku") var note: String?
  @Parameter(title: "Hned uložit jako novou relaci", default: false) var saveNow: Bool
  @MainActor func perform() async throws -> some IntentResult {
    try await AppActions.capture(
      full: true, request: CaptureRequest(folderID: folder?.id, title: heading, note: note, saveNow: saveNow))
    return .result()
  }
}

/// Délky záznamu; horní mez odpovídá RecordingLimits.maxDuration.
enum RecordingLength: Int, AppEnum {
  case s5 = 5
  case s10 = 10
  case s15 = 15
  case s30 = 30
  case s45 = 45
  case s60 = 60
  static var typeDisplayRepresentation: TypeDisplayRepresentation = "Délka záznamu"
  static var caseDisplayRepresentations: [RecordingLength: DisplayRepresentation] = [
    .s5: "5 s", .s10: "10 s", .s15: "15 s", .s30: "30 s", .s45: "45 s", .s60: "60 s",
  ]
}

struct RecordScreenIntent: AppIntent {
  static var title: LocalizedStringResource = "Nahrát video"
  static var description = IntentDescription(
    "Nahraje obrazovku. Bez délky záznam ukončíš sám, nejdéle po 60 sekundách. Spustit hned přeskočí nastavení a použije poslední volbu (obrazovka nebo oblast, odpočet)."
  )
  static var openAppWhenRun = true
  @Parameter(title: "Složka") var folder: FolderEntity?
  @Parameter(title: "Maximální délka") var length: RecordingLength?
  @Parameter(title: "Spustit hned", default: false) var immediate: Bool
  @Parameter(title: "Nadpis") var heading: String?
  @Parameter(title: "Poznámka ke snímku") var note: String?
  @Parameter(title: "Hned uložit jako novou relaci", default: false) var saveNow: Bool
  @MainActor func perform() async throws -> some IntentResult {
    try await AppActions.record(
      request: CaptureRequest(folderID: folder?.id, title: heading, note: note, saveNow: saveNow),
      maxSeconds: length?.rawValue, immediate: immediate)
    return .result()
  }
}

struct ResumeDraftIntent: AppIntent {
  static var title: LocalizedStringResource = "Otevřít relaci"
  static var description = IntentDescription("Otevře rozpracovanou relaci nebo výběr uložených relací.")
  static var openAppWhenRun = true
  @MainActor func perform() async throws -> some IntentResult {
    try AppActions.resume()
    return .result()
  }
}

struct OpenFolderIntent: AppIntent {
  static var title: LocalizedStringResource = "Otevřít složku ve Finderu"
  static var description = IntentDescription("Otevře místní adresář složky ve Finderu.")
  @Parameter(title: "Složka") var folder: FolderEntity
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
      shortTitle: "Vyfotit oblast", systemImageName: "viewfinder")
    AppShortcut(
      intent: CaptureFullScreenIntent(), phrases: ["Capture full screen with \(.applicationName)"],
      shortTitle: "Vyfotit celou obrazovku", systemImageName: "display")
    AppShortcut(
      intent: RecordScreenIntent(), phrases: ["Record video with \(.applicationName)"], shortTitle: "Nahrát video",
      systemImageName: "record.circle")
    AppShortcut(
      intent: ResumeDraftIntent(), phrases: ["Open a session in \(.applicationName)"], shortTitle: "Otevřít relaci",
      systemImageName: "square.and.pencil")
  }
}
