import AppKit
@testable import ScreenshotNoteKit

/// Jedna tabulka „co dělat s chybou API“ pro všechny fronty outboxu (M1), bez sítě.
func outboxDispositionTableTests() {
 func f(_ status:Int,_ code:CloudErrorCode?=nil)->CloudFailure{CloudFailure("x",status:status,code:code)}
 let bare=f(404),api=f(404,.notFound),html=CloudFailure("x",status:404,code:.unknown("html"))
 let upload=OutboxOperation.upload(addition:false,team:false),addition=OutboxOperation.upload(addition:true,team:false),team=OutboxOperation.upload(addition:false,team:true)
 let rows:[(CloudFailure,OutboxOperation,OutboxDisposition,String)]=[
  // 404: konečná jen ověřená z API; holá, HTML a 405 se všude opakují.
  (api,.removal,.done,"removal api 404"),(bare,.removal,.retry,"removal bare 404"),(html,.removal,.retry,"removal html 404"),
  (api,.edit,.park(.notFound),"edit api 404"),(bare,.edit,.retry,"edit bare 404"),(f(405),.edit,.retry,"edit 405"),
  (api,.tags,.park(.notFound),"tags api 404"),(bare,.tags,.retry,"tags bare 404"),(f(405),.tags,.retry,"tags 405"),
  (api,team,.park(.teamUnavailable),"team upload api 404"),(bare,team,.retry,"team upload bare 404"),
  (api,addition,.park(.cannotExtend),"addition api 404"),(bare,addition,.retry,"addition bare 404"),(api,upload,.retry,"new upload 404"),
  // Koš: nahrávání a úpravy odloží, mazání příloh počká ve frontě.
  (f(409,.sessionTrashed),upload,.park(.sessionTrashed),"upload session_trashed"),(f(409,.folderTrashed),upload,.park(.folderTrashed),"upload folder_trashed"),
  (f(409,.sessionTrashed),.edit,.park(.sessionTrashed),"edit session_trashed"),(f(409,.folderTrashed),.tags,.park(.sessionTrashed),"tags folder_trashed"),
  (f(409,.sessionTrashed),.removal,.retry,"removal session_trashed"),(f(409,.jobConflict),.removal,.retry,"removal job_conflict"),
  (f(409,.jobConflict),upload,.park(.conflict),"upload job_conflict"),
  // Souběh: doplnění a úprava se sloučí; nová relace se změnou jinde opakuje.
  (f(409,.sessionChanged),addition,.rebase,"addition session_changed"),(f(409,.sessionChanged),.edit,.rebase,"edit session_changed"),(f(409,.sessionChanged),upload,.retry,"upload session_changed"),
  (f(409,.subfolderNotFound),upload,.toFolderRoot,"subfolder gone"),
  // Odmítnutí: 400 úpravy a mazání odloží; štítky jen se známým kódem, nahrávání po opakování (classify).
  (f(400,.invalidParameters),.edit,.park(.rejected),"edit 400"),(f(413),.edit,.park(.rejected),"edit 413"),
  (f(400,.invalidLabel),.tags,.park(.rejected),"tags invalid_label"),(f(400),.tags,.retry,"tags other 400"),
  (f(409,.tagLimit),.tags,.park(.rejected),"tags tag_limit"),(f(409,.resourceLimit),.tags,.park(.rejected),"tags legacy resource_limit"),(f(409,.groupConflict),.tags,.park(.rejected),"tags group_conflict"),
  (f(400,.invalidParameters),.removal,.park(.rejected),"removal 400"),(f(400,.folderRequired),upload,.park(.folderRequired),"upload folder_required"),(f(400),upload,.retry,"upload other 400"),
  // Role a zařízení: cizí relace všude odloží; zařízení bez práva zastaví frontu, mazání odloží (rozhodnutí 15. 12.).
  (f(403,.roleForbidden),.edit,.park(.roleForbidden),"edit role"),(f(403,.roleForbidden),.tags,.park(.roleForbidden),"tags role"),(f(403,.roleForbidden),.removal,.park(.roleForbidden),"removal role"),(f(403,.roleForbidden),team,.park(.roleForbidden),"upload role"),
  (f(403,.deviceForbidden),.edit,.retry,"edit device"),(f(403,.deviceForbidden),.removal,.park(.rejected),"removal device"),(f(403,.deviceForbidden),.attachment,.retry,"attachment device stops"),
  // Kvóta: odstup knihovny; mazání kvótu nemá (classify zastaví frontu).
  (f(402),upload,.cooldown,"upload 402"),(f(413,.billingStorageLimit),.edit,.cooldown,"edit storage"),(f(402),.tags,.cooldown,"tags 402"),(f(402),.removal,.retry,"removal 402"),
  // Příloha nahrávané relace: odmítnutí ji vynechá, přechodná chyba se opakuje s celou úlohou.
  (f(415),.attachment,.skip,"attachment 415"),(f(404),.attachment,.skip,"attachment 404"),(f(409,.sessionTrashed),.attachment,.skip,"attachment trashed"),(f(503),.attachment,.retry,"attachment 503"),
  (f(503),.edit,.retry,"edit 503"),(f(429),.removal,.retry,"removal 429"),
 ]
 for (failure,operation,expected,name) in rows{assert(OutboxPolicy.disposition(for:failure,operation:operation)==expected,name)}
 assert(OutboxPolicy.disposition(for:URLError(.timedOut),operation:.edit) == .retry && OutboxPolicy.disposition(for:CloudFailure.invalid,operation:.removal) == .retry,"local errors retry")
 print("PASS: one outbox disposition table for uploads, additions, edits, tags, attachment removals and uploaded attachments")
}

/// Odložené nálezy z review fáze 2: souběh úprav, identita mazaných příloh, fronta po účtech, device_forbidden, nezapsané odložení.
@MainActor func outboxFollowupTests() async throws {
 let language=AppLanguage.override;AppLanguage.override="cs";defer{AppLanguage.override=language}
 let root=fm.temporaryDirectory.appendingPathComponent("sn-outbox-policy-"+UUID().uuidString)
 try fm.createDirectory(at:root,withIntermediateDirectories:true);defer{try? fm.removeItem(at:root)}
 let previousIndex=SessionIndex.shared;SessionIndex.shared=SessionIndex(file:root.appendingPathComponent("index.json"));defer{SessionIndex.shared=previousIndex}
 let restore=ReviewStub.install();defer{restore()}
 let vault=CloudMemoryVault();vault.value=cloudFixtureConnection();let c=vault.value!,owner=c.ownerID!
 var clock=Date(timeIntervalSince1970:1_800_000_000)
 let queue=root.appendingPathComponent("queue")
 let lib=CloudLibrary(queue:queue,vault:vault,endpoint:CloudEndpoint(c.endpoint)!,now:{clock},recycle:{try fm.removeItem(at:$0)})
 func pass()async{clock=clock.addingTimeInterval(4000);await lib.sync()}
 typealias Fields=CloudLibrary.CloudEdit.Fields

 // 1. Uložení během odesílání (PATCH): novější úprava zůstane ve frontě se základem a revizí ze serveru, nic se neztratí.
 let shots=root.appendingPathComponent("shots");try fm.createDirectory(at:shots,withIntermediateDirectories:true)
 let png=cloudFixturePNG(0.6);try png.write(to:shots.appendingPathComponent("old.png"))
 let id=UUID(),shas=[sessionFingerprint(png)],editFile=queue.appendingPathComponent(".edits/"+id.uuidString.lowercased()+".json")
 var server=["title":"T0","comment":"C0","captions":[""],"revision":"4"] as [String:Any],patches:[[String:Any]]=[],inFlight:(()->Void)?=nil
 ReviewStub.handler={method,path,body in
  if path=="/api/v1/me"{return (200,["data":["id":owner.uuidString]])}
  if method=="PATCH" {
   let sent=json(body);patches.append(sent)
   guard sent["revision"] as? String==server["revision"] as? String else{return (409,["error":["code":"session_changed","message":"Změněno."]])}
   for key in ["title","comment","captions"]{server[key]=sent[key]};server["revision"]=String(Int(server["revision"] as! String)!+1)
   inFlight?();inFlight=nil
  }
  return (200,["data":server])
 }
 try lib.enqueueEdit(Draft(images:["old.png"],comment:"C0",title:"T1"),root:shots,sessionID:id,base:shas,original:Fields(title:"T0",comment:"C0",captions:[""]),revision:"4")
 // Během PATCH uživatel uloží znovu (komentář); zápis odpovídá enqueueEdit s vyšší generací.
 inFlight={
  var newer=json(try! Data(contentsOf:editFile));newer["fields"]=["title":"T1","comment":"C2","captions":[""]];newer["generation"]=2
  try! JSONSerialization.data(withJSONObject:newer).write(to:editFile)
 }
 await pass()
 assert(patches.count==1 && server["title"] as? String=="T1" && lib.pendingCount==1 && lib.queuedEdit(id)?.comment=="C2","newer save during PATCH stays queued")
 await pass()
 assert(patches.count==2 && patches[1]["revision"] as? String=="5" && server["comment"] as? String=="C2" && server["title"] as? String=="T1" && lib.pendingCount==0,"newer save sent on top of the first")
 print("PASS: a text edit saved again while its PATCH is in flight stays queued with the server revision and is sent next; nothing is deleted")

 // 2. Mazání příloh drží identitu: snímek smazaný na webu posune pozice, kontext se smaže u správného snímku.
 let s2=UUID(),ctxA=Data("A".utf8),ctxB=Data("B".utf8),shaA=sessionFingerprint(ctxA),shaB=sessionFingerprint(ctxB)
 let base=root.appendingPathComponent("cloud").path
 SessionIndex.shared.put(SessionRecord(id:s2.uuidString.lowercased(),file:base+"/S2/S2.md",start:0,length:0,hash:"",heading:"",title:"Dvě",comment:"",template:"",images:["1.png","2.png"],notes:[:],combined:false,footer:"",
  files:["assets/1.context.json":shaA,"assets/2.context.json":shaB],seen:0,base:base))
 var draft=Draft(images:["a.png","b.png"],comment:"",title:"Dvě")
 draft.previous=PreviousSessionTarget(path:"",start:0,length:0,original:"",fingerprint:"",imported:["a.png":"1.png","b.png":"2.png"]);draft.removedContexts=["2.png"]
 try lib.enqueueAttachmentRemoval(draft,sessionID:s2)
 // Na webu mezitím zmizel první snímek: kontext B je teď u snímku 1.
 var deletes:[String]=[],detail:(Int,Any)=(200,["data":["id":s2.uuidString,"title":"Dvě","comment":"","template":"","captions":[""],
  "images":[["index":1,"path":"/api/v1/sessions/\(s2.uuidString.lowercased())/images/1","attachments":[["kind":"context","bytes":1,"sha256":shaB,"path":"/x"]]]]]] as [String:Any])
 ReviewStub.handler={method,path,_ in
  if path=="/api/v1/me"{return (200,["data":["id":owner.uuidString]])}
  if method=="DELETE"{deletes.append(path);return (200,["data":["deleted":1]])}
  if path.hasSuffix(s2.uuidString.lowercased()){return detail}
  return (404,["error":["code":"not_found","message":"Not found."]])
 }
 await pass()
 assert(deletes.count==2 && deletes.allSatisfy{$0.contains("/attachments/1/")} && lib.pendingCount==0,"removal follows the attachment identity: \(deletes)")
 // Příloha už na serveru není (smazaná jinde): nic se nemaže a mazání je hotové.
 try lib.enqueueAttachmentRemoval(draft,sessionID:s2)
 detail=(200,["data":["id":s2.uuidString,"title":"Dvě","comment":"","template":"","captions":[""],"images":[["index":1,"path":"/api/v1/sessions/\(s2.uuidString.lowercased())/images/1"]]]] as [String:Any])
 deletes=[];await pass()
 assert(deletes.isEmpty && lib.pendingCount==0 && lib.parkedItems.isEmpty,"attachment already gone")
 // Relace ověřeně neexistuje (not_found u detailu): mazání je hotové; holá 404 detailu ho nechá ve frontě.
 try lib.enqueueAttachmentRemoval(draft,sessionID:s2)
 detail=(404,Data());await pass()
 assert(lib.pendingCount==1 && lib.parkedItems.isEmpty,"bare 404 on the detail keeps the removal")
 detail=(404,["error":["code":"not_found","message":"Not found."]]);await pass()
 assert(lib.pendingCount==0 && lib.parkedItems.isEmpty && deletes.isEmpty,"confirmed 404 on the detail finishes the removal")
 print("PASS: attachment removals keep the attachment identity: a shifted image is found by sha256, a missing attachment or session needs no DELETE")

 // 3. Fronta mazání po účtech: čekající mazání jiného účtu stejné relace zůstane, vlastní se zapíše vedle (nic do Odložených).
 let removals=queue.appendingPathComponent(".attachment-removals"),shared=UUID(),foreign=UUID()
 let legacy=removals.appendingPathComponent(shared.uuidString.lowercased()+".json")
 try JSONSerialization.data(withJSONObject:["endpoint":c.endpoint,"ownerID":foreign.uuidString,"sessionID":shared.uuidString,"indices":[2]]).write(to:legacy)
 var mine=draft;mine.removedContexts=["1.png"]
 try lib.enqueueAttachmentRemoval(mine,sessionID:shared)
 let files=try fm.contentsOfDirectory(atPath:removals.path).filter{$0.hasPrefix(shared.uuidString.lowercased())}
 assert(files.count==2 && fm.fileExists(atPath:legacy.path) && lib.parkedItems.isEmpty && lib.pendingCount==1,"foreign removal untouched: \(files)")
 ReviewStub.handler={method,path,_ in
  if path=="/api/v1/me"{return (200,["data":["id":owner.uuidString]])}
  if method=="DELETE"{deletes.append(path);return (200,["data":["deleted":1]])}
  return (404,["error":["code":"not_found","message":"Not found."]])
 }
 deletes=[];await pass()
 assert(deletes.count==2 && fm.fileExists(atPath:legacy.path) && lib.pendingCount==0,"own removal sent, foreign one kept for its account")
 print("PASS: the attachment removal queue is keyed by session and account; another account's pending removal stays queued for that account")

 // 4. 403 device_forbidden u mazání: odloží se a aplikace ověří připojení (onDeviceForbidden).
 var verified:[String]=[]
 lib.onDeviceForbidden={verified.append($0)}
 let denied=UUID();var deniedDraft=mine;deniedDraft.removedContexts=["1.png"]
 try lib.enqueueAttachmentRemoval(deniedDraft,sessionID:denied)
 ReviewStub.handler={method,path,_ in
  if path=="/api/v1/me"{return (200,["data":["id":owner.uuidString]])}
  if method=="DELETE"{return (403,["error":["code":"device_forbidden","message":"Zařízení nemá právo zápisu."]])}
  return (404,["error":["code":"not_found","message":"Not found."]])
 }
 await pass()
 assert(verified==[c.token] && lib.parkedItems.count==1 && lib.parkedItems[0].kind == .removal,"device_forbidden removal verifies the device")
 try lib.discardParked(lib.parkedItems[0]);lib.onDeviceForbidden=nil
 print("PASS: 403 device_forbidden on an attachment removal parks it and asks the app to verify the device")

 // 5. Odložení se nezapíše (Odložené nejdou zapsat): úprava zůstane ve frontě s odstupem a hláška netvrdí, že je odložená.
 let stuck=UUID()
 try lib.enqueueEdit(Draft(images:["old.png"],comment:"C0",title:"Zaseklá"),root:shots,sessionID:stuck,base:shas,original:Fields(title:"T0",comment:"C0",captions:[""]),revision:"4")
 let conflicts=queue.appendingPathComponent(".conflicts");try? fm.createDirectory(at:conflicts,withIntermediateDirectories:true)
 try fm.setAttributes([.posixPermissions:0o500],ofItemAtPath:conflicts.path);defer{try? fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:conflicts.path)}
 var patched=0
 ReviewStub.handler={method,path,_ in
  if path=="/api/v1/me"{return (200,["data":["id":owner.uuidString]])}
  if method=="PATCH"{patched+=1;return (409,["error":["code":"session_trashed","message":"Relace je v koši."]])}
  return (200,["data":["title":"T0","comment":"C0","captions":[""],"revision":"4"]])
 }
 await pass()
 assert(patched==1 && lib.pendingCount==1 && lib.parkedItems.isEmpty && lib.lastError?.contains("ani odložit")==true && lib.lastError?.contains("zůstala odložená")==false,"unparked edit: \(lib.lastError ?? "")")
 // Odstup: hned další průchod úpravu neposílá znovu.
 clock=clock.addingTimeInterval(5);await lib.sync();assert(patched==1,"unparked edit backs off")
 try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:conflicts.path)
 await pass()
 assert(patched==2 && lib.pendingCount==0 && lib.parkedItems.count==1 && lib.lastError?.contains("zůstala odložená")==true,"edit parks once the folder is writable")
 print("PASS: an edit whose parked copy cannot be written stays queued with a backoff and a message that does not claim it was parked")
}
