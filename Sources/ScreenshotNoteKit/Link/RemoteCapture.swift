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
  return activeDisplays().enumerated().map{index,id in
   let mode=CGDisplayCopyDisplayMode(id)
   let bounds=CGDisplayBounds(id)
   return RemoteDisplay(id:id,name:names[id] ?? L("Displej")+" \(index+1)",bounds:bounds,pixelWidth:mode?.pixelWidth ?? Int(bounds.width),pixelHeight:mode?.pixelHeight ?? Int(bounds.height),asleep:CGDisplayIsAsleep(id) != 0)
  }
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

 private struct SeriesKey:Hashable{let device:UUID;let series:UUID}
 /// Cíl platí od prvního snímku série.
 private struct Series{let target:SessionRef;let directory:URL;var files:[URL];var lastShot:Date}
 private var series:[SeriesKey:Series]=[:]
 private var capturing=false
 /// Rozběhnutý seznam displejů; další požadavky dostanou jeho výsledek.
 private var displayWaiters:[([DisplayInfo])->Void]?

 init(system:RemoteCaptureSystem,staging:URL){self.system=system;self.staging=staging}

 /// Požadavky ověřených iPhonů jdou sem; snímky z minulého běhu se smažou.
 func attach(to host:LinkHost){
  try? FileManager.default.removeItem(at:staging)
  host.handleRequests{[weak self] frame,peer,done in
   let message=frame.message
   done()
   DispatchQueue.main.async{self?.handle(message,device:peer.deviceID){peer.send(Frame($0))}}
  }
 }

 func handle(_ message:LinkMessage,device:UUID,reply:@escaping (LinkMessage)->Void){
  dispatchPrecondition(condition:.onQueue(.main))
  switch message{
  case .listDisplays:listDisplays{reply(.displays($0))}
  case .capture(let request):capture(request,device:device){reply(.captureResult($0))}
  default:break
  }
 }

 /// Snímky série v pořadí pořízení.
 func files(device:UUID,series id:UUID)->[URL]{series[SeriesKey(device:device,series:id)]?.files ?? []}

 // MARK: Displeje

 func listDisplays(_ completion:@escaping ([DisplayInfo])->Void){
  // Souběžné obnovy sdílí jedno snímání; procesy se nehromadí.
  if displayWaiters != nil{displayWaiters!.append(completion);return}
  displayWaiters=[completion]
  collectDisplays{[self] list in
   let waiters=displayWaiters ?? [];displayWaiters=nil
   for waiter in waiters{waiter(list)}
  }
 }

 private func collectDisplays(_ completion:@escaping ([DisplayInfo])->Void){
  let displays=system.displays()
  // Bez oprávnění nebo na zamčeném Macu přijde seznam bez náhledů.
  guard system.hasScreenAccess,!system.isLocked else{completion(displays.map{$0.info(thumbnail:nil)});return}
  let directory=staging.appendingPathComponent("displays-"+UUID().uuidString)
  try? FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
  var thumbnails:[CGDirectDisplayID:Data]=[:]
  let group=DispatchGroup()
  for display in displays where !display.asleep{
   group.enter()
   let file=directory.appendingPathComponent("\(display.id).png")
   system.capture(display,to:file){ok in
    guard ok else{group.leave();return}
    Self.makeThumbnail(file){thumbnail in thumbnails[display.id]=thumbnail;group.leave()}
   }
  }
  group.notify(queue:.main){
   try? FileManager.default.removeItem(at:directory)
   // Mac se mohl mezitím zamknout; náhledy pak nejdou ven.
   let allowed=self.system.hasScreenAccess && !self.system.isLocked
   completion(displays.map{$0.info(thumbnail:allowed ? thumbnails[$0.id]:nil)})
  }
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
  expireSeries(keeping:key)
  let current=series[key] ?? Series(target:request.target,directory:staging.appendingPathComponent(device.uuidString+"-"+request.seriesID.uuidString),files:[],lastShot:now())
  do{try FileManager.default.createDirectory(at:current.directory,withIntermediateDirectories:true)}catch{fail(.internalError);return}
  let file=current.directory.appendingPathComponent(UUID().uuidString+".png")
  capturing=true;onCapturing(true)
  system.capture(display,to:file){[self] ok in
   capturing=false;onCapturing(false)
   // Displej se mohl během snímku odpojit nebo přeskládat; snímek by pak ukazoval něco jiného.
   guard ok,let live=system.displays().first(where:{$0.id == display.id}),live.bounds == display.bounds,!live.asleep,!system.isLocked else{
    try? FileManager.default.removeItem(at:file)
    fail(ok ? failure(for:display):failure(for:display,fallback:.internalError))
    return
   }
   var updated=series[key] ?? current
   updated.files.append(file);updated.lastShot=now();series[key]=updated
   let index=updated.files.count
   Self.makeThumbnail(file){completion(CaptureResult(requestID:request.requestID,indexInSeries:index,thumbnail:$0))}
  }
 }

 /// Zahodí opuštěné série a nad limitem ty nejstarší, i se soubory.
 private func expireSeries(keeping key:SeriesKey){
  let limit=now().addingTimeInterval(-seriesLifetime)
  // Od nejstarší; prošlé série tvoří začátek seznamu.
  let others=series.filter{$0.key != key}.sorted{$0.value.lastShot<$1.value.lastShot}
  let drop=max(others.prefix{$0.value.lastShot<limit}.count,others.count-(maxSeries-1))
  for (old,s) in others.prefix(drop){series[old]=nil;try? FileManager.default.removeItem(at:s.directory)}
 }

 /// Proč snímek nevznikl, podle stavu Macu po pokusu.
 private func failure(for display:RemoteDisplay,fallback:CaptureFailure = .displayGone)->CaptureFailure{
  if system.isLocked{return .macLocked}
  if !system.hasScreenAccess{return .noScreenPermission}
  guard let now=system.displays().first(where:{$0.id == display.id}),now.bounds == display.bounds else{return .displayGone}
  return now.asleep ? .macLocked:fallback
 }
}
