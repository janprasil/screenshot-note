import AppKit
import ScreenshotNoteLink

/// Knihovna pro iPhone a uložení vzdálené série do relace.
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

 /// Uloží sérii do relace; `open` = Dokončit na iPhonu, relace se pak otevře.
 func deliverRemote(_ handover:RemoteCaptureService.Handover,attempt:Int=0){
  let root=handover.directory
  let images=handover.files.map(\.lastPathComponent).filter{fm.fileExists(atPath:root.appendingPathComponent($0).path)}
  guard !images.isEmpty else{try? fm.removeItem(at:root);return}
  let target=Self.normalized(handover.target)
  let library=deliveryLibrary()
  // Cloudová relace založená odsud je vidět až po stažení; do té doby se dávka odloží.
  let id:String;switch target{case .existing(let value):id=value;case .new(let value,_,_,_):id=value}
  if library.sessions[id] == nil,let created=remoteCreated[id] ?? uploadedRemote(target) {
   if retryRemote(handover,attempt:attempt){return}
   // Offline může takhle vzniknout víc relací se stejným názvem; snímky se ale neztratí.
   createRemote(images,root:root,id:UUID().uuidString.lowercased(),title:created.title,folder:created.folder,subfolder:nil,open:handover.open);return
  }
  switch DeliveryResolver.resolve(target,in:library){
  case .append(let id,_):appendRemote(images,root:root,to:id,handover:handover,attempt:attempt)
  case .create(let id,let title,let folder,let subfolder,_):createRemote(images,root:root,id:id,title:title,folder:folder,subfolder:subfolder,open:handover.open)
  case .reject:
   // Cíl mezitím zmizel nebo přišel o právo; snímky se neztratí, uloží se jako nová relace.
   createRemote(images,root:root,id:UUID().uuidString.lowercased(),title:"",folder:nil,subfolder:nil,open:handover.open)
  }
 }
 static let remoteRetryLimit=30
 /// Nová cloudová relace už nahraná (třeba před restartem appky), ale ještě nestažená.
 private func uploadedRemote(_ target:SessionRef)->(title:String,folder:String)?{
  guard case .new(let id,let title,let folder?,_)=target,let uuid=UUID(uuidString:id),let topic=remoteTopics.first(where:{$0.id==folder}),let cloud=topic.cloudFolderID,CloudLibrary.shared.isCommitted(uuid,folder:cloud) else{return nil}
  return (title,topic.id)
 }
 /// Zkusí doručení později (cloud ještě nestáhl nebo nedoplnil relaci); při ukončení appky ne.
 private func retryRemote(_ handover:RemoteCaptureService.Handover,attempt:Int)->Bool{
  guard !terminatingRemote,attempt<Self.remoteRetryLimit else{return false}
  let token=UUID();remoteRetries[token]=handover
  DispatchQueue.main.asyncAfter(deadline:.now()+4){[weak self] in
   // Ukončení appky ji mezitím mohlo uložit samo.
   guard let self,let pending=self.remoteRetries.removeValue(forKey:token) else{return}
   self.deliverRemote(pending,attempt:attempt+1)
  }
  return true
 }

 private func createRemote(_ images:[String],root:URL,id:String,title:String,folder:LibraryID?,subfolder:LibraryID?,open:Bool){
  let topic=folder.flatMap{f in remoteTopics.first{$0.id==f}} ?? Topics.initialTopic
  var draft=Draft(images:images,comment:"",title:title.isEmpty ? nil:title,topic:topic)
  // Už nahrané ID by enqueue tiše přeskočil; snímky pak dostanou novou relaci.
  let taken=topic.cloudFolderID.map{folder in UUID(uuidString:id).map{CloudLibrary.shared.isCommitted($0,folder:folder)} ?? false} ?? false
  let id=taken ? UUID().uuidString.lowercased():id
  draft.sessionID=id
  if let subfolder,subfolder.hasPrefix(topic.id+"/"){draft.subfolder=String(subfolder.dropFirst(topic.id.count+1))}
  // Cíl volí iPhone; zapamatovaná podsložka okna se nepoužije.
  do{try saveNewSession(draft,root:root,rememberedSubfolder:false)}catch{keepRemote(draft,root:root,error:error);return}
  try? fm.removeItem(at:root)
  if topic.cloudFolderID != nil{remoteCreated[id]=(title,topic.id)}
  Topics.rememberLast(topic)
  if open{openRemoteSession(id)}
 }

 private func appendRemote(_ images:[String],root:URL,to id:String,handover:RemoteCaptureService.Handover,attempt:Int){
  let open=handover.open
  // Relace otevřená v okně dostane snímky rovnou; uloží je uživatel.
  if let composer,!terminatingRemote,composer.draft.previous?.session?.lowercased() == id {
   var failed:[String]=[]
   for image in images{
    let name=UUID().uuidString+".png",moved=composer.root.appendingPathComponent(name)
    guard (try? fm.moveItem(at:root.appendingPathComponent(image),to:moved)) != nil else{failed.append(image);continue}
    if !composer.appendCapturedImage(name){try? fm.moveItem(at:moved,to:root.appendingPathComponent(image));failed.append(image)}
   }
   if open{composer.reveal()}
   if failed.isEmpty{try? fm.removeItem(at:root)}
   else{keepRemote(Draft(images:failed,comment:"",title:composer.draft.title,topic:composer.draft.topic),root:root,error:CloudFailure.invalid)}
   return
  }
  // Odložená rozpracovaná verze téže relace dostane snímky do sebe; přepsaný soubor by její uložení zablokoval.
  if var parked=try? readDraft(draftRoot),parked.previous?.session?.lowercased() == id {
   for image in images{
    let name=UUID().uuidString+".png"
    guard (try? fm.moveItem(at:root.appendingPathComponent(image),to:draftRoot.appendingPathComponent(name))) != nil else{continue}
    parked.images.append(name)
   }
   do{try stage(parked,root:draftRoot)}catch{
    // Koncept se nezapsal; přesunuté snímky se vrátí a odloží zvlášť.
    NSLog("Screenshot Note: parked draft not updated: %@",error.localizedDescription)
    let known=Set((try? readDraft(draftRoot))?.images ?? [])
    for name in parked.images where !known.contains(name){try? fm.moveItem(at:draftRoot.appendingPathComponent(name),to:root.appendingPathComponent(name))}
   }
   let left=((try? fm.contentsOfDirectory(atPath:root.path)) ?? []).filter{$0.hasSuffix(".png")}
   if left.isEmpty{try? fm.removeItem(at:root)}else{keepRemote(Draft(images:left,comment:"",title:parked.title,topic:parked.topic),root:root,error:CloudFailure.invalid)}
   if open && !terminatingRemote && composer == nil && !isBusy{resume()}
   return
  }
  guard let found=remoteSessions().first(where:{$0.id==id}) else{createRemote(images,root:root,id:UUID().uuidString.lowercased(),title:"",folder:nil,subfolder:nil,open:open);return}
  let work:URL
  do{work=try quickSessionRoot()}catch{if !retryRemote(handover,attempt:attempt){keepRemote(Draft(images:images,comment:"",title:found.session.title,topic:found.topic),root:root,error:error)};return}
  var draft=Draft(images:[],comment:"")
  do{
   draft=try workingDraft(from:found.session,topic:found.topic,root:work)
   for image in images{let name=UUID().uuidString+".png";try fm.moveItem(at:root.appendingPathComponent(image),to:work.appendingPathComponent(name));draft.images.append(name)}
   try saveRemoteAppend(draft,root:work)
  }catch{
   // Nové snímky se vrátí zpět; cloud může mít ještě rozpracované doplnění, zkusí se znovu.
   for image in draft.images where draft.previous?.imported[image]==nil{try? fm.moveItem(at:work.appendingPathComponent(image),to:root.appendingPathComponent(image))}
   try? fm.removeItem(at:work)
   let left=((try? fm.contentsOfDirectory(atPath:root.path)) ?? []).filter{$0.hasSuffix(".png")}
   if left.isEmpty{try? fm.removeItem(at:root);notifyRemote(L("Snímky z iPhonu se nepodařilo uložit: ")+error.localizedDescription);return}
   if found.topic.cloudFolderID != nil{
    let retried=RemoteCaptureService.Handover(device:handover.device,series:handover.series,target:handover.target,files:left.map{root.appendingPathComponent($0)},directory:root,open:open)
    if retryRemote(retried,attempt:attempt){return}
   }
   var fallback=Draft(images:left,comment:"",title:found.session.title,topic:found.topic)
   fallback.sessionID=UUID().uuidString.lowercased()
   keepRemote(fallback,root:root,error:error);return
  }
  try? fm.removeItem(at:root);try? fm.removeItem(at:work)
  if open{openRemoteSession(id)}
 }

 /// Při ukončení appky se odložené dávky uloží hned, bez oken.
 func flushRemoteRetries(){
  let pending=remoteRetries.values;remoteRetries.removeAll()
  for handover in pending{deliverRemote(handover,attempt:Self.remoteRetryLimit)}
 }

 /// Při ukončení appky jen do logu; modální okno by blokovalo odhlášení.
 func notifyRemote(_ message:String){if terminatingRemote{NSLog("Screenshot Note: %@",message)}else{notifyLater(message)}}

 /// Uložení doplněné relace bez okna, stejně jako tlačítko Uložit.
 private func saveRemoteAppend(_ draft:Draft,root:URL)throws{
  guard let topic=draft.topic,let previous=draft.previous else{throw CloudFailure.invalid}
  let upload=topic.savesToCloud == true
  if upload{try CloudLibrary.shared.requireAccount()}
  if topic.cloudFolderID != nil && upload{try appendToCloudSession(draft,previous:previous,topic:topic,root:root);clearDraft(draft,root:root)}
  else if upload{
   // Místní složka s kopií v cloudu: finish snímky z pracovní složky smaže, cloud dostane kopii.
   let copy=try quickSessionRoot();defer{try? fm.removeItem(at:copy)}
   for image in draft.images{try fm.copyItem(at:root.appendingPathComponent(image),to:copy.appendingPathComponent(image));try copyAnnotationSidecar(from:root.appendingPathComponent(image),to:copy.appendingPathComponent(image))}
   try finishSession(draft,root:root)
   do{try CloudLibrary.shared.enqueue(draft,root:copy)}
   catch{notifyRemote(L("Poznámka je uložená lokálně. Cloudovou kopii se nepodařilo připravit.")+" "+error.localizedDescription)}
  }
  else{try finishSession(draft,root:root)}
  if upload{
   let folder=topic.cloudFolderID
   Task{@MainActor in await CloudLibrary.shared.sync();await CloudFolders.shared.refresh(CloudLibrary.shared.connection,folders:folder.flatMap{f in CloudLibrary.shared.takeChangedFolders().map{$0.union([f])}})}
  }
 }

 /// Neuložené snímky se odloží; při ukončení appky bez okna.
 private func keepRemote(_ draft:Draft,root:URL,error:Error){
  guard terminatingRemote else{keepUnsavedQuickSession(draft,root:root,error:error);return}
  let target=unsavedQuickRoot.appendingPathComponent(UUID().uuidString,isDirectory:true)
  do{try fm.createDirectory(at:unsavedQuickRoot,withIntermediateDirectories:true);try fm.moveItem(at:root,to:target);try stage(draft,root:target)}
  catch{NSLog("Screenshot Note: remote series not kept: %@",error.localizedDescription)}
 }

 /// Otevře uloženou relaci v okně; cloudová se objeví až po stažení.
 func openRemoteSession(_ id:String,attempt:Int=0){
  guard !terminatingRemote else{return}
  // Rozpracovanou práci nepřepíše; relace zůstane uložená.
  if composer != nil || isBusy{CloudFolders.shared.notify(L("Snímky z iPhonu jsou uložené v relaci. Otevřeš ji přes Otevřít relaci."));return}
  guard let found=remoteSessions().first(where:{$0.id==id}) else{
   // Cloudová relace se stáhne po synchronizaci; zkusí se znovu.
   if attempt<Self.remoteOpenAttempts{DispatchQueue.main.asyncAfter(deadline:.now()+2){[weak self] in self?.openRemoteSession(id,attempt:attempt+1)}}
   else{CloudFolders.shared.notify(L("Snímky z iPhonu jsou uložené. Relace se objeví po synchronizaci."))}
   return
  }
  do{
   let(parked,root)=try workingCopy()
   guard parked.images.isEmpty,parked.comment.isEmpty,(parked.title ?? "").isEmpty else{
    try? fm.removeItem(at:root);session=nil
    CloudFolders.shared.notify(L("Snímky z iPhonu jsou uložené v relaci. Otevřeš ji přes Otevřít relaci."));return
   }
   do{present(try workingDraft(from:found.session,topic:found.topic,root:root),root:root)}
   catch{try? fm.removeItem(at:root);session=nil;throw error}
  }catch{showError(error.localizedDescription)}
 }
 static let remoteOpenAttempts=15
}
