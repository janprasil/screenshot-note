import AppKit

/// Parametry snímku nebo videa z akce Zkratek; menu a klávesové zkratky je nepoužívají.
public struct CaptureRequest:Equatable {
 public var folderID:String?
 public var title:String?
 public var note:String?
 /// Nová samostatná relace uložená bez dialogu; rozpracovaný koncept zůstane beze změny.
 public var saveNow:Bool
 public init(folderID:String?=nil,title:String?=nil,note:String?=nil,saveNow:Bool=false){
  self.folderID=folderID;self.title=Self.text(title);self.note=Self.text(note);self.saveNow=saveNow
 }
 private static func text(_ value:String?)->String?{value.flatMap{let trimmed=$0.trimmingCharacters(in:.whitespacesAndNewlines);return trimmed.isEmpty ? nil:trimmed}}
}

/// Nadpis jen relaci bez nadpisu, poznámka patří k přidanému snímku.
func applyCaptureTexts(_ request:CaptureRequest?,image:String,to draft:inout Draft){
 guard let request else{return}
 if let title=request.title,(draft.title ?? "").trimmingCharacters(in:.whitespacesAndNewlines).isEmpty{draft.title=title}
 if let note=request.note{var notes=draft.imageNotes ?? [:];notes[image]=note;draft.imageNotes=notes}
}

extension AppDelegate {
 /// Složka z akce Zkratek, jen s místním adresářem.
 func requestedTopic(_ request:CaptureRequest?)->Topic?{
  request?.folderID.flatMap{id in Topics.all.first{$0.id==id && !Topics.hasNoLocalDirectory($0)}}
 }
 /// Pracovní adresář samostatné relace pro „hned uložit“; koncept v draftRoot se nepoužije.
 func quickSessionRoot()throws->URL{
  let root=fm.temporaryDirectory.appendingPathComponent("ScreenshotNote-Quick-"+UUID().uuidString,isDirectory:true)
  try fm.createDirectory(at:root,withIntermediateDirectories:true)
  return root
 }
 /// Uloží novou relaci bez dialogu stejnou cestou jako tlačítko Uložit; dotazy dialogu nahradí chybou.
 func saveNewSession(_ draft:Draft,root:URL)throws{
  var draft=draft
  guard let saved=draft.topic,let live=Topics.all.first(where:{$0.id==saved.id}) else{throw CloudFailure(L("Složka už neexistuje nebo nemá místní adresář."))}
  if FolderDialogs.isMissing(live){throw CloudFailure(LF("Místní adresář složky %@ chybí.",live.displayName))}
  if Topics.hasNoLocalDirectory(live){throw CloudFailure(L("Složka už neexistuje nebo nemá místní adresář."))}
  draft.topic=live
  let upload=live.savesToCloud == true
  let cloudOnly=upload && (live.cloudFolderID != nil || live.savesLocally == false)
  if upload{try CloudLibrary.shared.requireAccount()}
  if cloudOnly{try CloudLibrary.shared.enqueue(draft,root:root)}else{try finishSession(draft,root:root)}
  if upload {
   do{if !cloudOnly{try CloudLibrary.shared.enqueue(draft,root:root)}}
   catch{showError(L("Poznámka je uložená lokálně. Cloudovou kopii se nepodařilo připravit.")+" "+error.localizedDescription)}
   Task{@MainActor in await CloudLibrary.shared.sync();await CloudFolders.shared.refresh(CloudLibrary.shared.connection)}
  }
 }
}
