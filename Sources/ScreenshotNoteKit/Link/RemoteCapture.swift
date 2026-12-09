import AppKit
import CoreGraphics
import ScreenshotNoteLink

/// Displej, jak ho vidí vzdálená spoušť.
struct RemoteDisplay:Equatable{
 let id:CGDirectDisplayID;let name:String
 /// Globální body Quartz.
 let bounds:CGRect
 let pixelWidth:Int;let pixelHeight:Int
 /// Displej spí; snímek by byl černý.
 var asleep=false
 func info(thumbnail:Data?)->DisplayInfo{DisplayInfo(id:id,name:name,width:pixelWidth,height:pixelHeight,thumbnail:thumbnail)}
}

/// Stav Macu pro vzdálenou spoušť; testy ho nahradí.
protocol RemoteCaptureSystem:AnyObject{
 func displays()->[RemoteDisplay]
 var isLocked:Bool{get}
 var hasScreenAccess:Bool{get}
 /// Celý displej do souboru; `completion` na hlavní frontě.
 func capture(_ display:RemoteDisplay,to file:URL,completion:@escaping (Bool)->Void)
}

/// Skutečný Mac: displeje z CoreGraphics, snímek přes snímací pipeline appky.
final class LiveRemoteCaptureSystem:RemoteCaptureSystem{
 func displays()->[RemoteDisplay]{
  var names:[CGDirectDisplayID:String]=[:]
  for screen in NSScreen.screens{
   if let number=screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber{names[number.uint32Value]=screen.localizedName}
  }
  return Self.onlineDisplays().enumerated().map{index,id in
   let mode=CGDisplayCopyDisplayMode(id)
   let bounds=CGDisplayBounds(id)
   return RemoteDisplay(id:id,name:names[id] ?? L("Displej")+" \(index+1)",bounds:bounds,pixelWidth:mode?.pixelWidth ?? Int(bounds.width),pixelHeight:mode?.pixelHeight ?? Int(bounds.height),asleep:CGDisplayIsAsleep(id) != 0)
  }
 }
 /// Připojené displeje včetně spících; zrcadlené kopie vynechá.
 static func onlineDisplays()->[CGDirectDisplayID]{
  var count:UInt32=0
  guard CGGetOnlineDisplayList(0,nil,&count) == .success,count>0 else{return []}
  var ids=[CGDirectDisplayID](repeating:0,count:Int(count))
  guard CGGetOnlineDisplayList(count,&ids,&count) == .success else{return []}
  return ids.prefix(Int(count)).filter{CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay}
 }
 /// Zamčená obrazovka nebo uživatel mimo konzoli (přepnutý účet).
 var isLocked:Bool{
  guard let session=CGSessionCopyCurrentDictionary() as? [String:Any] else{return true}
  if session["CGSSessionScreenIsLocked"] as? Bool == true{return true}
  return session[kCGSessionOnConsoleKey as String] as? Bool == false
 }
 /// Jen zjištění; žádost o oprávnění by na Macu otevřela dialog bez uživatele u něj.
 var hasScreenAccess:Bool{CGPreflightScreenCaptureAccess()}
 func capture(_ display:RemoteDisplay,to file:URL,completion:@escaping (Bool)->Void){
  ScreenCapture.captureDisplay(bounds:display.bounds,to:file,completion:completion)
 }
}

/// Vzdálená spoušť z iPhonu: seznam displejů s náhledy a snímek celého displeje.
/// Běží na hlavní frontě.
final class RemoteCaptureService{
 static let shared=RemoteCaptureService(system:LiveRemoteCaptureSystem(),staging:FileManager.default.temporaryDirectory.appendingPathComponent("ScreenshotNote-Remote"))
 /// Delší strana náhledu v pixelech.
 static let thumbnailPixels=320
 /// Nejvýš tolik čekatelů na jeden seznam displejů; další dostanou seznam bez náhledů.
 static let maxDisplayWaiters=8
 /// Pod touto volnou kapacitou disku se další snímek nepřijme.
 static let minimumFreeBytes:Int64=512<<20

 let system:RemoteCaptureSystem
 /// Snímky sérií, dokud je appka neuloží do relace.
 let staging:URL
 /// Místní snímek nebo záznam právě běží.
 var isBusy:()->Bool={false}
 /// Vzdálený snímek začal (true) nebo skončil; místní snímání mezitím čeká.
 var onCapturing:(Bool)->Void={_ in}
 var now:()->Date={Date()}
 /// Série bez nového snímku se po této době zahodí i se soubory.
 var seriesLifetime:TimeInterval=3600
 /// Nejvýš tolik rozpracovaných sérií; nejstarší ustoupí.
 var maxSeries=20
 /// Nejvýš tolik snímků v jedné sérii.
 var maxShotsPerSeries=500

 private struct SeriesKey:Hashable{let device:UUID;let series:UUID}
 /// Cíl platí od prvního snímku série.
 private struct Series{let target:SessionRef;let directory:URL;var files:[URL];var lastShot:Date}
 private var series:[SeriesKey:Series]=[:]
 private var capturing=false
 /// Série, do které právě vzniká snímek; úklid ji nechá být.
 private var inFlight:SeriesKey?
 private var throttle=CaptureThrottle()
 /// Rozběhnutý seznam displejů; další požadavky dostanou jeho výsledek.
 private var displayWaiters:[([DisplayInfo])->Void]?
 private var cleanupScheduled=false

 init(system:RemoteCaptureSystem,staging:URL){self.system=system;self.staging=staging}

 /// Požadavky ověřených iPhonů jdou sem; snímky z minulého běhu se smažou.
 func attach(to host:LinkHost){
  try? FileManager.default.removeItem(at:staging)
  host.handleRequests{[weak self] frame,peer,done in
   let message=frame.message
   // Příjmový limit se uvolní až po odeslání odpovědi; iPhone tak nezahltí ani odchozí frontu.
   DispatchQueue.main.async{
    guard let self else{done();return}
    self.handle(message,device:peer.deviceID,reply:{peer.send(Frame($0),sent:done)},finished:done)
   }
  }
 }

 /// Každý požadavek skončí právě jednou: odpovědí `reply`, nebo bez ní voláním `finished`.
 func handle(_ message:LinkMessage,device:UUID,reply:@escaping (LinkMessage)->Void,finished:@escaping ()->Void={}){
  dispatchPrecondition(condition:.onQueue(.main))
  switch message{
  case .listDisplays:listDisplays{reply(.displays($0))}
  case .capture(let request):capture(request,device:device){reply(.captureResult($0))}
  // iPhone čeká na knihovnu hned po displejích; relace a složky doplní tiché ukládání do relace.
  case .listLibrary:reply(.library(LibrarySnapshot(sessions:[],folders:[])))
  default:finished()
  }
 }

 /// Snímky série v pořadí pořízení.
 func files(device:UUID,series id:UUID)->[URL]{series[SeriesKey(device:device,series:id)]?.files ?? []}

 // MARK: Displeje

 func listDisplays(_ completion:@escaping ([DisplayInfo])->Void){
  // Souběžné obnovy sdílí jedno snímání; procesy se nehromadí.
  if displayWaiters != nil{
   guard displayWaiters!.count<Self.maxDisplayWaiters else{completion(system.displays().map{$0.info(thumbnail:nil)});return}
   displayWaiters!.append(completion);return
  }
  displayWaiters=[completion]
  collectDisplays{[self] list in
   let waiters=displayWaiters ?? [];displayWaiters=nil
   for waiter in waiters{waiter(list)}
  }
 }

 private func collectDisplays(_ completion:@escaping ([DisplayInfo])->Void){
  let displays=system.displays()
  // Bez oprávnění, na zamčeném Macu nebo s plným diskem přijde seznam bez náhledů.
  guard system.hasScreenAccess,!system.isLocked,hasFreeSpace() else{completion(displays.map{$0.info(thumbnail:nil)});return}
  let directory=staging.appendingPathComponent("displays-"+UUID().uuidString)
  try? FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
  var thumbnails:[CGDirectDisplayID:Data]=[:]
  let group=DispatchGroup()
  for display in displays where !display.asleep{
   group.enter()
   let file=directory.appendingPathComponent("\(display.id).png")
   system.capture(display,to:file){[self] ok in
    // Displej, který se mezitím přesunul, by v náhledu ukázal jiný obsah.
    guard ok,isUnchanged(display) else{group.leave();return}
    Self.makeThumbnail(file){thumbnail in thumbnails[display.id]=thumbnail;group.leave()}
   }
  }
  group.notify(queue:.main){[self] in
   try? FileManager.default.removeItem(at:directory)
   // Mac se mohl mezitím zamknout nebo přeskládat displeje; takové náhledy nejdou ven.
   let allowed=system.hasScreenAccess && !system.isLocked
   completion(displays.map{$0.info(thumbnail:allowed && isUnchanged($0) ? thumbnails[$0.id]:nil)})
  }
 }

 /// Displej je pořád připojený na stejném místě a nespí.
 private func isUnchanged(_ display:RemoteDisplay)->Bool{
  system.displays().contains{$0.id == display.id && $0.bounds == display.bounds && !$0.asleep}
 }

 /// Náhled se počítá mimo hlavní frontu, výsledek přijde na ni.
 private static func makeThumbnail(_ file:URL,_ completion:@escaping (Data?)->Void){
  DispatchQueue.global(qos:.userInitiated).async{
   let thumbnail=ScreenCapture.thumbnail(of:file,maxPixels:thumbnailPixels)
   DispatchQueue.main.async{completion(thumbnail)}
  }
 }

 // MARK: Snímek

 func capture(_ request:ScreenshotNoteLink.CaptureRequest,device:UUID,completion:@escaping (CaptureResult)->Void){
  func fail(_ failure:CaptureFailure){completion(CaptureResult(requestID:request.requestID,failure:failure))}
  let key=SeriesKey(device:device,series:request.seriesID)
  guard request.target.isWellFormed else{fail(.targetUnavailable);return}
  guard !capturing,!isBusy() else{fail(.tooSoon);return}
  guard !system.isLocked else{fail(.macLocked);return}
  guard system.hasScreenAccess else{fail(.noScreenPermission);return}
  guard let display=system.displays().first(where:{$0.id == request.displayID}) else{fail(.displayGone);return}
  guard !display.asleep else{fail(.macLocked);return}
  expireSeries()
  let current=series[key] ?? Series(target:request.target,directory:staging.appendingPathComponent(device.uuidString+"-"+request.seriesID.uuidString),files:[],lastShot:now())
  // Plná série nebo skoro plný disk: snímek by Mac stejně neudržel.
  guard current.files.count<maxShotsPerSeries,hasFreeSpace() else{fail(.internalError);return}
  // Odstup se hlídá i na Macu, nejen na iPhonu.
  guard throttle.allow(at:now()) else{fail(.tooSoon);return}
  do{try FileManager.default.createDirectory(at:current.directory,withIntermediateDirectories:true)}catch{fail(.internalError);return}
  let file=current.directory.appendingPathComponent(UUID().uuidString+".png")
  capturing=true;inFlight=key;onCapturing(true)
  system.capture(display,to:file){[self] ok in
   capturing=false;inFlight=nil;onCapturing(false)
   // Displej se mohl během snímku odpojit nebo přeskládat; snímek by pak ukazoval něco jiného.
   guard ok,isUnchanged(display),!system.isLocked else{
    try? FileManager.default.removeItem(at:file)
    // Série bez jediného snímku by složku nechala ležet mimo úklid.
    if series[key] == nil{try? FileManager.default.removeItem(at:current.directory)}
    fail(ok ? failure(for:display):failure(for:display,fallback:.internalError))
    return
   }
   var updated=series[key] ?? current
   updated.files.append(file);updated.lastShot=now();series[key]=updated
   // Nad limitem ustoupí nejstarší série, až když nová má snímek.
   evictOverLimit(keeping:key)
   scheduleCleanup()
   let index=updated.files.count
   Self.makeThumbnail(file){[self] thumbnail in
    // Snímek vznikl na odemčeném Macu; náhled po zamčení už nejde ven.
    let allowed=system.hasScreenAccess && !system.isLocked
    completion(CaptureResult(requestID:request.requestID,indexInSeries:index,thumbnail:allowed ? thumbnail:nil))
   }
  }
 }

 private func hasFreeSpace()->Bool{
  let values=try? staging.deletingLastPathComponent().resourceValues(forKeys:[.volumeAvailableCapacityForImportantUsageKey])
  return (values?.volumeAvailableCapacityForImportantUsage).map{$0 >= Self.minimumFreeBytes} ?? true
 }

 /// Úklid opuštěných sérií běží i bez dalších snímků.
 private func scheduleCleanup(){
  guard !cleanupScheduled else{return}
  cleanupScheduled=true
  DispatchQueue.main.asyncAfter(deadline:.now()+min(seriesLifetime,600)){[weak self] in
   guard let self else{return}
   self.cleanupScheduled=false
   self.expireSeries()
   if !self.series.isEmpty{self.scheduleCleanup()}
  }
 }

 /// Zahodí série bez snímku déle než `seriesLifetime`, i se soubory; rozběhnutou nechá.
 func expireSeries(){
  let limit=now().addingTimeInterval(-seriesLifetime)
  for (old,s) in series where old != inFlight && s.lastShot<limit{series[old]=nil;try? FileManager.default.removeItem(at:s.directory)}
 }

 private func evictOverLimit(keeping key:SeriesKey){
  let others=series.filter{$0.key != key && $0.key != inFlight}.sorted{$0.value.lastShot<$1.value.lastShot}
  for (old,s) in others.prefix(max(0,series.count-maxSeries)){series[old]=nil;try? FileManager.default.removeItem(at:s.directory)}
 }

 /// Proč snímek nevznikl, podle stavu Macu po pokusu.
 private func failure(for display:RemoteDisplay,fallback:CaptureFailure = .displayGone)->CaptureFailure{
  if system.isLocked{return .macLocked}
  if !system.hasScreenAccess{return .noScreenPermission}
  guard let live=system.displays().first(where:{$0.id == display.id}),live.bounds == display.bounds else{return .displayGone}
  return live.asleep ? .macLocked:fallback
 }
}
