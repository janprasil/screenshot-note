import AppKit

/// Složka nabízená akcím Zkratek; jen složky s místním adresářem.
public struct AppFolder:Equatable {
 public let id:String
 public let name:String
}

/// Akce appky pro App Intents (executable target); stejné cesty jako menu a zkratky.
@MainActor public enum AppActions {
 public enum Failure:Error,CustomLocalizedStringResourceConvertible {
  case notReady,unknownFolder
  public var localizedStringResource:LocalizedStringResource{
   switch self {
   case .notReady:return LocalizedStringResource(stringLiteral:L("Screenshot Note se ještě spouští, zkus to znovu."))
   case .unknownFolder:return LocalizedStringResource(stringLiteral:L("Složka už neexistuje nebo nemá místní adresář."))
   }
  }
 }

 public static var folders:[AppFolder]{Topics.all.filter{!Topics.hasNoLocalDirectory($0)}.map{AppFolder(id:$0.id,name:$0.displayName)}}

 public static func capture(full:Bool,folderID:String?)throws{
  let app=try delegate()
  if let folderID{_ = try topic(folderID)}
  app.capture(full:full,topicID:folderID)
 }
 public static func record()throws{try delegate().startRecording()}
 public static func resume()throws{try delegate().resume()}
 public static func openFolder(_ id:String)throws{let app=try delegate();app.openFolderPath(try topic(id).folder)}

 private static func delegate()throws->AppDelegate{
  // Bez dokončeného startu (nastavení, menu) by akce narazila na neinicializovaný stav.
  guard let app=NSApp.delegate as? AppDelegate,app.settings != nil else{throw Failure.notReady}
  return app
 }
 private static func topic(_ id:String)throws->Topic{
  guard let topic=Topics.all.first(where:{$0.id==id}),!Topics.hasNoLocalDirectory(topic) else{throw Failure.unknownFolder}
  return topic
 }
}
