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
 func deliverRemote(_ handover:RemoteCaptureService.Handover){
  let root=handover.directory
  let images=handover.files.map(\.lastPathComponent).filter{fm.fileExists(atPath:root.appendingPathComponent($0).path)}
  guard !images.isEmpty else{try? fm.removeItem(at:root);return}
  let library=deliveryLibrary()
  switch DeliveryResolver.resolve(Self.normalized(handover.target),in:library){
  case .append(let id,_):appendRemote(images,root:root,to:id,open:handover.open)
  case .create(let id,let title,let folder,let subfolder,_):createRemote(images,root:root,id:id,title:title,folder:folder,subfolder:subfolder,open:handover.open)
  case .reject:
   // Cíl mezitím zmizel nebo přišel o právo; snímky se neztratí, uloží se jako nová relace.
   createRemote(images,root:root,id:UUID().uuidString.lowercased(),title:"",folder:nil,subfolder:nil,open:handover.open)
  }
 }

 private func createRemote(_ images:[String],root:URL,id:String,title:String,folder:LibraryID?,subfolder:LibraryID?,open:Bool){
  let topic=folder.flatMap{f in remoteTopics.first{$0.id==f}} ?? Topics.initialTopic
  var draft=Draft(images:images,comment:"",title:title.isEmpty ? nil:title,topic:topic)
  draft.sessionID=id
  if let subfolder,subfolder.hasPrefix(topic.id+"/"){draft.subfolder=String(subfolder.dropFirst(topic.id.count+1))}
  do{try saveNewSession(draft,root:root)}catch{keepRemote(draft,root:root,error:error);return}
  try? fm.removeItem(at:root)
  Topics.rememberLast(topic)
  if open{openRemoteSession(id)}
 }

 private func appendRemote(_ images:[String],root:URL,to id:String,open:Bool){
  // Relace otevřená v okně dostane snímky rovnou; uloží je uživatel.
  if let composer,!terminatingRemote,composer.draft.previous?.session?.lowercased() == id {
   for image in images{
    let name=UUID().uuidString+".png"
    guard (try? fm.moveItem(at:root.appendingPathComponent(image),to:composer.root.appendingPathComponent(name))) != nil else{continue}
    composer.appendCapturedImage(name)
   }
   try? fm.removeItem(at:root)
   if open{composer.reveal()}
   return
  }
  guard let found=remoteSessions().first(where:{$0.id==id}) else{createRemote(images,root:root,id:UUID().uuidString.lowercased(),title:"",folder:nil,subfolder:nil,open:open);return}
  let work:URL
  do{work=try quickSessionRoot()}catch{notifyLater(L("Snímky z iPhonu se nepodařilo uložit: ")+error.localizedDescription);return}
  var draft=Draft(images:[],comment:"")
  do{
   draft=try workingDraft(from:found.session,topic:found.topic,root:work)
   for image in images{let name=UUID().uuidString+".png";try fm.moveItem(at:root.appendingPathComponent(image),to:work.appendingPathComponent(name));draft.images.append(name)}
   try saveRemoteAppend(draft,root:work)
  }catch{
   // Doplnění selhalo: nové snímky zůstanou jako samostatná relace ve stejné složce.
   for image in draft.images where draft.previous?.imported[image]==nil{try? fm.moveItem(at:work.appendingPathComponent(image),to:root.appendingPathComponent(image))}
   try? fm.removeItem(at:work)
   let left=((try? fm.contentsOfDirectory(atPath:root.path)) ?? []).filter{$0.hasSuffix(".png")}
   var fallback=Draft(images:left,comment:"",title:found.session.title,topic:found.topic)
   if left.isEmpty{try? fm.removeItem(at:root);notifyLater(L("Snímky z iPhonu se nepodařilo uložit: ")+error.localizedDescription);return}
   fallback.sessionID=UUID().uuidString.lowercased()
   keepRemote(fallback,root:root,error:error);return
  }
  try? fm.removeItem(at:root);try? fm.removeItem(at:work)
  if open{openRemoteSession(id)}
 }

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
   catch{showError(L("Poznámka je uložená lokálně. Cloudovou kopii se nepodařilo připravit.")+" "+error.localizedDescription)}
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
