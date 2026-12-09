import AppKit
import ScreenshotNoteLink

/// Knihovna pro iPhone a předání vzdálené série ke kontrole.
extension AppDelegate {
 /// Složky s místním adresářem; jen do nich jde ukládat bez dialogu.
 private var remoteTopics:[Topic]{Topics.all.filter{$0.savesLocally && !Topics.hasNoLocalDirectory($0) && !FolderDialogs.isMissing($0)}}
 /// ID podsložky je unikátní napříč složkami.
 private static func subfolderID(_ topic:Topic,_ key:String)->String{topic.id+"/"+key}

 /// Uložené relace s ID, nejnovější první.
 private func remoteSessions()->[(topic:Topic,session:PreviousSession,id:String)]{
  var result:[(topic:Topic,session:PreviousSession,id:String)]=[]
  for topic in remoteTopics{for session in (try? previousSessions(for:topic)) ?? []{if let id=session.target.session{result.append((topic,session,id.lowercased()))}}}
  return result.sorted{$0.session.modified>$1.session.modified}
 }

 /// Do cizí relace týmové složky smí přidávat jen autor nebo správce.
 private func mayAppend(_ topic:Topic,_ id:String)->Bool{
  guard topic.cloudFolderID != nil else{return true}
  return UUID(uuidString:id).map{CloudFolders.shared.mayChange($0,topic:topic)} ?? false
 }

 func remoteLibrary()->LibrarySnapshot{
  var folders:[FolderInfo]=[]
  for topic in remoteTopics{
   let kind:FolderKind=topic.cloudFolderID == nil ? .local:(topic.cloudTeam == true ? .team:.cloud)
   folders.append(FolderInfo(id:topic.id,name:topic.name,kind:kind,ownerName:topic.cloudTeam == true ? topic.cloudOwnerName:nil))
   // Vnořená podsložka nese celou cestu, rodičem je vždy složka.
   for choice in subfolderChoices(topic){folders.append(FolderInfo(id:Self.subfolderID(topic,choice.key),name:subfolderPath(choice.key,in:topic) ?? choice.name,parentFolderID:topic.id,kind:kind))}
  }
  let open=composer?.draft.previous?.session?.lowercased()
  let sessions=remoteSessions().prefix(Self.remoteSessionLimit).map{SessionInfo(id:$0.id,title:$0.session.title,folderID:$0.topic.id,updatedAt:$0.session.modified,isOpenOnMac:$0.id == open)}
  return LibrarySnapshot(sessions:Array(sessions),folders:folders)
 }
 static let remoteSessionLimit=200

 /// Název cíle série pro indikátor; zjišťuje se jednou za sérii.
 func remoteSessionTitle(_ target:SessionRef,series:UUID)->String?{
  if let title=remoteTitles[series]{return title}
  let title:String?
  switch target{
  case .new(_,let value,_,_):title=value
  case .existing(let id):title=remoteSessions().first{$0.id==id.lowercased()}?.session.title
  }
  if remoteTitles.count>=50{remoteTitles.removeAll()}
  if let title{remoteTitles[series]=title}
  return title
 }

 /// Stav knihovny pro rozhodnutí o cíli; ID relací malými písmeny.
 private func deliveryLibrary()->DeliveryLibrary{
  let topics=remoteTopics
  var subfolders:[LibraryID:LibraryID]=[:]
  for topic in topics{for choice in subfolderChoices(topic){subfolders[Self.subfolderID(topic,choice.key)]=topic.id}}
  let sessions=remoteSessions().map{DeliveryLibrary.Session(id:$0.id,title:$0.session.title,folderID:$0.topic.id,writable:mayAppend($0.topic,$0.id))}
  // Stejná relace může být ve dvou složkách (kopie); platí novější.
  var unique:[LibraryID:DeliveryLibrary.Session]=[:];for s in sessions where unique[s.id]==nil{unique[s.id]=s}
  return DeliveryLibrary(sessions:Array(unique.values),liveFolders:Set(topics.map(\.id)),liveSubfolders:subfolders)
 }

 /// ID relace z iPhonu se porovnává malými písmeny, stejně jako v knihovně.
 private static func normalized(_ target:SessionRef)->SessionRef{
  switch target{
  case .existing(let id):return .existing(id:id.lowercased())
  case .new(let id,let title,let folder,let subfolder):return .new(id:id.lowercased(),title:title,folderID:folder,subfolderID:subfolder)
  }
 }

 func remoteAccepts(_ target:SessionRef)->Bool{
  if case .reject=DeliveryResolver.resolve(Self.normalized(target),in:deliveryLibrary()){return false}
  return true
 }

 /// Snímky z iPhonu se nikdy neuloží ani nenahrají samy; čekají na kontrolu na Macu.
 /// `open` = Dokončit na iPhonu: volné okno je hned ukáže, jinak počkají v Neuložených relacích.
 func deliverRemote(_ handover:RemoteCaptureService.Handover){
  let root=handover.directory
  let images=handover.files.map(\.lastPathComponent).filter{fm.fileExists(atPath:root.appendingPathComponent($0).path)}
  guard !images.isEmpty else{try? fm.removeItem(at:root);return}
  let target=Self.normalized(handover.target)
  var draft=Draft(images:images,comment:"",topic:Topics.initialTopic)
  switch DeliveryResolver.resolve(target,in:deliveryLibrary()){
  case .append(let id,_):
   if appendToOpenRemote(images,root:root,id:id,open:handover.open){return}
   if let found=remoteSessions().first(where:{$0.id==id}){
    // Kopie uložené relace s novými snímky na konci; uloží ji až uživatel.
    do{var working=try workingDraft(from:found.session,topic:found.topic,root:root);working.images+=images;draft=working}
    catch{draft=Draft(images:images,comment:"",title:found.session.title,topic:found.topic)}
   }
  case .create(let id,let title,let folder,let subfolder,_):
   let topic=folder.flatMap{f in remoteTopics.first{$0.id==f}} ?? Topics.initialTopic
   draft=Draft(images:images,comment:"",title:title.isEmpty ? nil:title,topic:topic)
   draft.sessionID=id
   if let subfolder,subfolder.hasPrefix(topic.id+"/"){draft.subfolder=String(subfolder.dropFirst(topic.id.count+1))}
  case .reject:break
  }
  reviewRemote(draft,root:root,open:handover.open)
 }

 /// Okno nebo odložený koncept s toutéž relací dostane snímky do sebe; uloží je uživatel.
 private func appendToOpenRemote(_ images:[String],root:URL,id:String,open:Bool)->Bool{
  if let composer,!terminatingRemote,composer.draft.previous?.session?.lowercased() == id {
   var failed:[String]=[]
   for image in images{
    let name=UUID().uuidString+".png",moved=composer.root.appendingPathComponent(name)
    guard (try? fm.moveItem(at:root.appendingPathComponent(image),to:moved)) != nil else{failed.append(image);continue}
    if !composer.appendCapturedImage(name){try? fm.moveItem(at:moved,to:root.appendingPathComponent(image));failed.append(image)}
   }
   if open{composer.reveal()}
   if failed.isEmpty{try? fm.removeItem(at:root)}
   else{reviewRemote(Draft(images:failed,comment:"",title:composer.draft.title,topic:composer.draft.topic),root:root,open:false)}
   return true
  }
  guard var parked=try? readDraft(draftRoot),parked.previous?.session?.lowercased() == id else{return false}
  for image in images{
   let name=UUID().uuidString+".png"
   guard (try? fm.moveItem(at:root.appendingPathComponent(image),to:draftRoot.appendingPathComponent(name))) != nil else{continue}
   parked.images.append(name)
  }
  do{try stage(parked,root:draftRoot)}catch{
   // Koncept se nezapsal; přesunuté snímky se vrátí a počkají zvlášť.
   NSLog("Screenshot Note: parked draft not updated: %@",error.localizedDescription)
   let known=Set((try? readDraft(draftRoot))?.images ?? [])
   for name in parked.images where !known.contains(name){try? fm.moveItem(at:draftRoot.appendingPathComponent(name),to:root.appendingPathComponent(name))}
  }
  let left=((try? fm.contentsOfDirectory(atPath:root.path)) ?? []).filter{$0.hasSuffix(".png")}
  if left.isEmpty{try? fm.removeItem(at:root)}else{reviewRemote(Draft(images:left,comment:"",title:parked.title,topic:parked.topic),root:root,open:false)}
  if open && !terminatingRemote && composer == nil && !isBusy{resume()}
  return true
 }

 /// Série jde do Neuložených relací; Dokončit ji při volném okně rovnou otevře.
 private func reviewRemote(_ draft:Draft,root:URL,open:Bool){
  let kept=unsavedQuickRoot.appendingPathComponent(UUID().uuidString,isDirectory:true)
  do{try fm.createDirectory(at:unsavedQuickRoot,withIntermediateDirectories:true);try fm.moveItem(at:root,to:kept);try stage(draft,root:kept)}
  catch{
   NSLog("Screenshot Note: remote series not kept: %@",error.localizedDescription)
   notifyRemote(LF("Snímky z iPhonu se nepodařilo odložit. Zkopíruj si je ze složky %@.",fm.fileExists(atPath:kept.path) ? kept.path:root.path))
   return
  }
  guard !terminatingRemote else{return}
  let parked=(try? readDraft(draftRoot)).map{!$0.images.isEmpty || !$0.comment.isEmpty || !($0.title ?? "").isEmpty} ?? false
  guard open,composer == nil,!parked,!isBusy else{
   CloudFolders.shared.notify(L("Snímky z iPhonu čekají na kontrolu. Najdeš je v menu Neuložené relace."))
   return
  }
  // Okno pracuje přímo ve složce; Uložit nebo Zahodit ji smaže, Zrušit se zeptá.
  autosave(draft,root:kept);session=kept
  present(draft,root:kept,baseline:Draft(images:[],comment:""))
 }

 /// Při ukončení appky jen do logu; modální okno by blokovalo odhlášení.
 func notifyRemote(_ message:String){if terminatingRemote{NSLog("Screenshot Note: %@",message)}else{notifyLater(message)}}
}
