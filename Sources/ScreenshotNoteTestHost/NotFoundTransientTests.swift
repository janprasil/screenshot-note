import AppKit
@testable import ScreenshotNoteKit

/// Server pro 404 bez obálky API: přesun, koš a příloha kontextu jdou přes skutečný transport se stubem;
/// detail relace umí holou 404 (nerozhodnutá relace) a not_found bez důvodu (smazaná).
@MainActor final class NotFoundFixture {
 enum Reply:String,CaseIterable{case bare,html,notFound}
 let c=cloudFixtureConnection(),folderID=UUID(),archive=UUID(),root:URL,png=cloudFixturePNG(0.6)
 let ids:[UUID],bundle=Data(#"{"format":"screenshot-note-context","version":1}"#.utf8)
 var failing:[String:Reply]=[:],states:[UUID:String]=[:],subfolders:[UUID:UUID]=[:],locations:[UUID:Int]=[:]
 var moves=0,trashes=0,detailHits:[UUID]=[],clock=Date(timeIntervalSince1970:1_800_000_000)
 var store:CloudFolders!
 init(_ root:URL,count:Int=3)throws {
  self.root=root;ids=(0..<count).map{_ in UUID()};for id in ids{states[id]="active"}
  store=CloudFolders(file:root.appendingPathComponent("folders.json"),connection:{[unowned self] in self.c},localTopics:{[]},request:{[unowned self] _,path,_,_ in
   if path=="/api/v1/me"{return try cloudFixtureMe(self.c.ownerID!)}
   if path.contains("/images/"){return self.png}
   if path.contains("/attachments/"){if let kind=self.failing["attachment"]{try await self.reply(kind,path,method:"GET")};return self.bundle}
   let data:Any
   if path=="/api/v1/folders"{data=["data":[["id":self.folderID.uuidString,"name":"Chyby","revision":"1","combined":false,"combined_file":"All.md","subfolders_revision":"1",
    "subfolders":[["id":self.archive.uuidString,"folder_id":self.folderID.uuidString,"parent_id":NSNull(),"name":"Archiv","revision":"1"]]]]]}
   else if path.contains("?") {
    let wanted=path.contains("state=trashed") ? "trashed":"active"
    data=["data":self.ids.filter{self.states[$0]==wanted}.map{self.item($0,trashed:wanted=="trashed")},"pagination":["has_more":false]]
   } else {
    let id=self.ids.first{path.contains($0.uuidString.lowercased())}!,n=self.ids.firstIndex(of:id)!
    self.detailHits.append(id)
    if self.states[id]=="bare"{throw CloudFailure("404",status:404)}
    if self.states[id]=="purged"{throw CloudFailure("404",status:404,code:"not_found")}
    let p="/api/v1/sessions/"+id.uuidString.lowercased()
    let attachments:[[String:Any]]=n==0 ? [["kind":"context","bytes":self.bundle.count,"sha256":sessionFingerprint(self.bundle),"path":p+"/attachments/1/context"]]:[]
    var detail=self.item(id,trashed:self.states[id]=="trashed")
    detail.merge(["title":"Relace \(n)","comment":"Text","template":defaultMarkdownTemplate,"captions":[""],"created_at":"2026-01-0\(n%9+1)T10:\(String(format:"%02d",n%60)):00Z",
     "images":[["index":1,"path":p+"/images/1","attachments":attachments]]]){$1}
    data=["data":detail]
   }
   return try JSONSerialization.data(withJSONObject:data)
  },send:{[unowned self] _,path,method,_,body in
   let id=self.ids.first{path.contains($0.uuidString.lowercased())}!
   if path.hasSuffix("/move") {
    self.moves+=1;if let kind=self.failing["move"]{try await self.reply(kind,path,method:method)}
    self.subfolders[id]=(json(body)["subfolder_id"] as? String).flatMap(UUID.init(uuidString:));self.locations[id,default:1]+=1
    return try JSONSerialization.data(withJSONObject:["data":["id":id.uuidString,"folder_id":self.folderID.uuidString,"subfolder_id":self.subfolders[id].map{$0.uuidString as Any} ?? NSNull(),"location_revision":String(self.locations[id,default:1]),"revision":"1"]])
   }
   if path.hasSuffix("/trash"){self.trashes+=1;if let kind=self.failing["trash"]{try await self.reply(kind,path,method:method)};self.states[id]="trashed"}else{self.states[id]="active"}
   return try JSONSerialization.data(withJSONObject:["data":["id":id.uuidString]])
  },now:{[unowned self] in self.clock},pending:{_ in false},recycle:{try fm.removeItem(at:$0)})
 }
 private func item(_ id:UUID,trashed:Bool)->[String:Any] {
  ["id":id.uuidString,"updated_at":"t1","trashed_at":trashed ? "2026-01-01T00:00:00Z":NSNull(),"subfolder_id":subfolders[id].map{$0.uuidString as Any} ?? NSNull(),"location_revision":String(locations[id,default:1])]
 }
 /// Odpověď 404 v daném tvaru přes CloudTransport (ReviewStub musí být nainstalovaný).
 private func reply(_ kind:Reply,_ path:String,method:String)async throws {
  ReviewStub.handler={_,_,_ in
   switch kind {
    case .bare: return (404,Data())
    case .html: return (404,Data("<!DOCTYPE html><title>404: This page could not be found.</title>".utf8))
    case .notFound: return (404,["error":["code":"not_found","message":"Not found."]])
   }
  }
  _ = try await CloudTransport.shared.request(CloudEndpoint("https://fixture.invalid")!,path,method:method,token:c.token,limit:CloudTransport.jsonLimit)
  throw CloudFailure.invalid
 }
 var target:URL{root.appendingPathComponent("cloud")}
 var base:URL{try! Topics.checkedDestination(target.path)}
 func record(_ id:UUID)->SessionRecord?{SessionIndex.shared.cloud(id,base:base)}
 func file(_ id:UUID)->URL{URL(fileURLWithPath:record(id)!.file)}
 func hasContext(_ id:UUID)->Bool{record(id)?.files.keys.contains{$0.hasSuffix(".context.json")}==true}
 func start()async throws{await store.refresh(c);try store.setFolder(store.topics[0],path:target.path);await store.refresh(c)}
 func scan(after seconds:Double=20)async{clock=clock.addingTimeInterval(seconds);await store.refresh(c)}
}

/// Holá a HTML 404 jsou přechodné (zkusí se znovu), konečná je jen 404 z API; limit 20 kontrol detailu rotuje.
@MainActor func notFoundTransientTests() async throws {
 let language=AppLanguage.override;AppLanguage.override="cs";defer{AppLanguage.override=language}
 let root=fm.temporaryDirectory.appendingPathComponent("sn-not-found-"+UUID().uuidString)
 try fm.createDirectory(at:root,withIntermediateDirectories:true);defer{try? fm.removeItem(at:root)}
 let previousIndex=SessionIndex.shared;defer{SessionIndex.shared=previousIndex}
 let restore=ReviewStub.install();defer{restore()}
 for kind in NotFoundFixture.Reply.allCases {
  let dir=root.appendingPathComponent(kind.rawValue);try fm.createDirectory(at:dir,withIntermediateDirectories:true)
  SessionIndex.shared=SessionIndex(file:dir.appendingPathComponent("index.json"))
  let f=try NotFoundFixture(dir),final=kind == .notFound,s0=f.ids[0],s1=f.ids[1],s2=f.ids[2]
  // Příloha kontextu: ověřená 404 přílohu přeskočí, holá stažení relace odloží a další průchod ji stáhne.
  f.failing["attachment"]=kind;try await f.start()
  assert(!f.hasContext(s0),kind.rawValue)
  assert(final ? f.record(s0) != nil && f.store.lastError==nil : f.record(s0)==nil,kind.rawValue)
  f.failing["attachment"]=nil;await f.scan()
  assert(f.hasContext(s0) != final && f.record(s0) != nil && f.store.lastError==nil,kind.rawValue)
  // Přesun ve Finderu: ověřená 404 vrátí relaci na místo, holá ji nechá a přesun zopakuje.
  let archiveDir=f.target.appendingPathComponent("Archiv",isDirectory:true);try fm.createDirectory(at:archiveDir,withIntermediateDirectories:true)
  f.failing["move"]=kind;try fm.moveItem(at:f.file(s1),to:archiveDir.appendingPathComponent(f.file(s1).lastPathComponent));await f.scan()
  let movedBack=f.store.notices.contains{$0.contains("nešlo v cloudu přesunout")}
  assert(f.moves==1 && movedBack==final && f.file(s1).deletingLastPathComponent().lastPathComponent==(final ? "cloud":"Archiv") && f.subfolders[s1]==nil,kind.rawValue)
  f.failing["move"]=nil;await f.scan()
  assert(f.moves==(final ? 1:2) && (f.subfolders[s1]==f.archive)==(!final) && fm.fileExists(atPath:f.file(s1).path),kind.rawValue)
  // Přesun do .trash: ověřená 404 záznam zahodí, holá ho nechá (relace zůstává v cloudu aktivní).
  let trash=f.target.appendingPathComponent(".trash");try fm.createDirectory(at:trash,withIntermediateDirectories:true)
  f.failing["trash"]=kind;try fm.moveItem(at:f.file(s2),to:trash.appendingPathComponent(f.file(s2).lastPathComponent));await f.scan(after:5)
  assert(f.trashes==1 && f.states[s2]=="active" && (f.record(s2)==nil)==final && (final || f.record(s2)?.trashed != true),kind.rawValue)
  // Dosavadní chování: relace aktivní v cloudu se stejným průchodem stáhne zpět do kořene (kopie v .trash zůstává).
  if !final{assert(f.file(s2).deletingLastPathComponent().lastPathComponent=="cloud" && fm.fileExists(atPath:f.file(s2).path),kind.rawValue)}
 }
 print("PASS: bare and HTML 404 on context attachment download, session move and trash are transient; only the API not_found is final")
 // Limit 20 kontrol na průchod: nerozhodnuté relace jdou na konec, smazaná mimo prvních 20 se vyřídí hned v dalším průchodu.
 let dir=root.appendingPathComponent("rotation");try fm.createDirectory(at:dir,withIntermediateDirectories:true)
 SessionIndex.shared=SessionIndex(file:dir.appendingPathComponent("index.json"))
 let r=try NotFoundFixture(dir,count:26);try await r.start();assert(r.store.lastError==nil && r.ids.allSatisfy{r.record($0) != nil})
 for id in r.ids{r.states[id]="bare"}
 r.detailHits=[];await r.scan()
 let pass1=r.detailHits,first=Set(pass1),waiting=r.ids.filter{!first.contains($0)}
 assert(r.detailHits.count==20 && first.count==20 && waiting.count==6 && r.ids.allSatisfy{r.record($0) != nil})
 r.states[waiting.last!]="purged"
 r.detailHits=[];await r.scan()
 // Nejdřív 6 dosud nekontrolovaných, pak nejdéle nekontrolované v pořadí z minulého průchodu.
 assert(Set(r.detailHits.prefix(6))==Set(waiting) && Array(r.detailHits[6..<20])==Array(pass1.prefix(14)),"rotation")
 // Smazaná relace z kořene jde do .trash; nerozhodnuté zůstávají na místě.
 assert(r.record(waiting.last!)?.trashed==true && r.record(waiting.last!)?.file.contains("/.trash/")==true,"deleted session not handled")
 assert(r.ids.filter{$0 != waiting.last!}.allSatisfy{r.record($0) != nil && r.record($0)?.trashed != true},"undecided session changed")
 // Třetí průchod začne zbylými 6 z prvního.
 r.detailHits=[];await r.scan()
 assert(Array(r.detailHits.prefix(6))==Array(pass1.suffix(6)),"oldest first")
 print("PASS: orphan detail checks rotate: 20 undecided sessions do not block the rest, a deleted one is handled on the next pass")
}
