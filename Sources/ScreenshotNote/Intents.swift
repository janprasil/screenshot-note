import AppIntents
import ScreenshotNoteKit

// Metadata akcí generuje build.sh (appintentsmetadataprocessor) jen z tohoto modulu.
// Texty jsou klíče z Localizable.strings (český originál = klíč), systém je překládá z bundlu.

struct FolderEntity:AppEntity {
 static var typeDisplayRepresentation:TypeDisplayRepresentation="Složka"
 static var defaultQuery=FolderQuery()
 let id:String
 let name:String
 var displayRepresentation:DisplayRepresentation{DisplayRepresentation(title:"\(name)")}
}

struct FolderQuery:EntityStringQuery {
 @MainActor func entities(for identifiers:[String])async throws->[FolderEntity]{AppActions.folders.filter{identifiers.contains($0.id)}.map(FolderEntity.init)}
 @MainActor func suggestedEntities()async throws->[FolderEntity]{AppActions.folders.map(FolderEntity.init)}
 @MainActor func entities(matching string:String)async throws->[FolderEntity]{
  AppActions.folders.filter{$0.name.localizedCaseInsensitiveContains(string)}.map(FolderEntity.init)
 }
}

extension FolderEntity {
 init(_ folder:AppFolder){self.init(id:folder.id,name:folder.name)}
}

struct CaptureAreaIntent:AppIntent {
 static var title:LocalizedStringResource="Vyfotit oblast"
 static var description=IntentDescription("Vybere oblast obrazovky a přidá snímek do rozpracované relace. Složka platí jen pro novou relaci.")
 static var openAppWhenRun=true
 @Parameter(title:"Složka") var folder:FolderEntity?
 @MainActor func perform()async throws->some IntentResult{try await AppActions.capture(full:false,folderID:folder?.id);return .result()}
}

struct CaptureFullScreenIntent:AppIntent {
 static var title:LocalizedStringResource="Vyfotit celou obrazovku"
 static var description=IntentDescription("Vyfotí celou obrazovku stejně jako položka v menu a přidá snímek do rozpracované relace. Složka platí jen pro novou relaci.")
 static var openAppWhenRun=true
 @Parameter(title:"Složka") var folder:FolderEntity?
 @MainActor func perform()async throws->some IntentResult{try await AppActions.capture(full:true,folderID:folder?.id);return .result()}
}

struct RecordScreenIntent:AppIntent {
 static var title:LocalizedStringResource="Nahrát video"
 static var description=IntentDescription("Otevře nastavení záznamu obrazovky. Bez délky záznam ukončíš sám, nejdéle po 60 sekundách. Složka platí jen pro novou relaci.")
 static var openAppWhenRun=true
 @Parameter(title:"Složka") var folder:FolderEntity?
 // Horní mez odpovídá RecordingLimits.maxDuration; delší hodnotu appka stejně zkrátí.
 @Parameter(title:"Maximální délka (s)",inclusiveRange:(1,60)) var seconds:Int?
 @MainActor func perform()async throws->some IntentResult{try AppActions.record(folderID:folder?.id,maxSeconds:seconds);return .result()}
}

struct ResumeDraftIntent:AppIntent {
 static var title:LocalizedStringResource="Otevřít rozpracovanou poznámku"
 static var description=IntentDescription("Otevře rozpracovanou relaci nebo výběr uložených relací.")
 static var openAppWhenRun=true
 @MainActor func perform()async throws->some IntentResult{try AppActions.resume();return .result()}
}

struct OpenFolderIntent:AppIntent {
 static var title:LocalizedStringResource="Otevřít složku ve Finderu"
 static var description=IntentDescription("Otevře místní adresář složky ve Finderu.")
 @Parameter(title:"Složka") var folder:FolderEntity
 @MainActor func perform()async throws->some IntentResult{try AppActions.openFolder(folder.id);return .result()}
}

struct ScreenshotNoteShortcuts:AppShortcutsProvider {
 static var appShortcuts:[AppShortcut]{
  AppShortcut(intent:CaptureAreaIntent(),phrases:["Capture area with \(.applicationName)","Screenshot an area with \(.applicationName)"],shortTitle:"Vyfotit oblast",systemImageName:"viewfinder")
  AppShortcut(intent:CaptureFullScreenIntent(),phrases:["Capture full screen with \(.applicationName)"],shortTitle:"Vyfotit celou obrazovku",systemImageName:"display")
  AppShortcut(intent:RecordScreenIntent(),phrases:["Record video with \(.applicationName)"],shortTitle:"Nahrát video",systemImageName:"record.circle")
  AppShortcut(intent:ResumeDraftIntent(),phrases:["Resume draft in \(.applicationName)"],shortTitle:"Otevřít rozpracovanou poznámku",systemImageName:"square.and.pencil")
 }
}
