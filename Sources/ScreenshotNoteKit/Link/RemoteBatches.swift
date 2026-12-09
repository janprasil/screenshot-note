import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import ScreenshotNoteLink
import UniformTypeIdentifiers

/// Příjem dávek z Fotek iPhonu: části po kouscích s navázáním, otisk před předáním, výsledky a otisky položek na disku.
/// Ověřené snímky jdou ke kontrole na Macu; samy se nikdy neuloží ani nenahrají.
final class RemoteBatchReceiver {
 /// Ověřená dávka připravená ke kontrole; soubory PNG seřazené podle data pořízení, u videa poster s `.mp4` a `.frames` vedle.
 /// `notes` jsou popisky podle názvu souboru (části dlouhého videa); `keys` patří doručeným položkám, zahození kontroly je uvolní (`release`).
 struct Delivery{let device:UUID;let batchID:UUID;let target:SessionRef;let files:[URL];let directory:URL;let keys:[String];var notes:[String:String]=[:]}
 /// Převedená položka: jeden PNG, nebo postery částí videa.
 private struct Converted{let item:ItemHeader;let files:[URL];let notes:[String:String]}
 /// Trvalé záznamy: otisky položek po cílech a výsledky dávek po zařízeních.
 struct Ledger:Codable{
  struct Stored:Codable{var result:BatchResult;var at:Date}
  var items:[String:[String]]=[:]
  var used:[String:Date]?=nil
  var results:[String:Stored]=[:]
 }

 /// Předá ověřenou dávku ke kontrole; false = nepovedlo se a dávka se nezapíše jako doručená.
 var deliver:(Delivery)->Bool={_ in false}
 /// Rozhodnutí o cíli podle aktuální knihovny Macu.
 var resolve:(SessionRef)->DeliveryDecision={_ in .reject(.unknownSession)}
 var now:()->Date=Date.init

 let root:URL
 private var open:[UUID:BatchHeader]=[:]
 /// Dávky, které se právě ověřují a převádějí; další začátek nebo konec dostane jejich výsledek.
 private var waiters:[String:[(LinkMessage)->Void]]=[:]
 private(set) var ledger=Ledger()
 /// Výsledky starší než tohle se zahodí; iPhone dávku zkouší znovu nejvýš pár dní.
 static let resultLifetime:TimeInterval=30*24*3600
 /// Otisky cíle, do kterého dlouho nic nepřišlo, se zahodí.
 static let targetLifetime:TimeInterval=180*24*3600
 static let maxKeysPerTarget=5000
 /// Rozpracované části opuštěné dávky se po týdnu smažou.
 static let partLifetime:TimeInterval=7*24*3600

 init(root:URL){
  self.root=root
  if let data=try? Data(contentsOf:ledgerURL),let saved=try? JSONDecoder().decode(Ledger.self,from:data){ledger=saved}
  sweep()
 }

 private var ledgerURL:URL{root.appendingPathComponent("ledger.json")}
 private var partsRoot:URL{root.appendingPathComponent("Parts",isDirectory:true)}

 /// Zpracuje zprávu dávky; ostatní zprávy vrátí false. `reply` posílá odpověď, `finished` končí bez ní.
 func handle(_ message:LinkMessage,body:Data,device:UUID,authorized:@escaping ()->Bool={true},reply:@escaping (LinkMessage)->Void,finished:@escaping ()->Void)->Bool{
  switch message{
  case .batchBegin(let header):begin(header,device:device,reply:reply)
  case .chunk(let chunk):if let failure=write(chunk,body:body,device:device){reply(failure)}else{finished()}
  case .batchEnd(let batchID):end(batchID,device:device,authorized:authorized,reply:reply)
  default:return false
  }
  return true
 }

 /// Zahozená kontrola uvolní otisky; stejné položky pak půjde poslat znovu.
 func release(_ keys:[String]){
  var changed=false
  for entry in keys{
   let parts=entry.split(separator:"\n",maxSplits:1).map(String.init)
   guard parts.count == 2,var list=ledger.items[parts[0]],let index=list.firstIndex(of:parts[1]) else{continue}
   list.remove(at:index);ledger.items[parts[0]]=list;changed=true
  }
  if changed{_ = saveLedger()}
 }

 private static func failed(_ batchID:UUID,_ failure:DeliveryFailure)->LinkMessage{.batchResult(BatchResult(batchID:batchID,sessionID:nil,delivered:0,failure:failure))}
 private static func resultKey(_ device:UUID,_ batchID:UUID)->String{device.uuidString+"/"+batchID.uuidString}
 private static func itemKey(_ item:ItemHeader)->String{item.id+"|"+item.sha256.base64EncodedString()}

 private func begin(_ header:BatchHeader,device:UUID,reply:@escaping (LinkMessage)->Void){
  guard header.isValid else{reply(Self.failed(header.batchID,.internalError));return}
  let key=Self.resultKey(device,header.batchID)
  // Už doručená dávka dostane uložený výsledek; nic se nezdvojí.
  if let stored=ledger.results[key]{reply(.batchResult(stored.result));return}
  // Dávka se právě ověřuje (třeba po výpadku spojení); odpověď přijde s jejím výsledkem.
  if waiters[key] != nil{waiters[key]?.append(reply);return}
  if case .reject(let failure)=resolve(header.target){removeParts(header,device:device);reply(Self.failed(header.batchID,failure));return}
  open[device]=header
  var received:[String:Int64]=[:]
  for item in header.items{received[item.id]=min(partSize(device,header.batchID,item),item.byteCount)}
  reply(.resume(ResumeState(batchID:header.batchID,received:received)))
 }

 /// Jen souvislý zápis v rámci ohlášené velikosti; jinak dávka končí chybou a další části se tiše zahodí.
 private func write(_ chunk:ChunkHeader,body:Data,device:UUID)->LinkMessage?{
  guard let header=open[device],header.batchID == chunk.batchID else{return nil}
  guard let item=header.items.first(where:{$0.id == chunk.itemID}) else{open[device]=nil;return Self.failed(chunk.batchID,.internalError)}
  let url=partURL(device,header.batchID,item)
  guard chunk.offset == partSize(device,header.batchID,item),chunk.offset+Int64(body.count) <= item.byteCount else{open[device]=nil;return Self.failed(chunk.batchID,.internalError)}
  do{
   try FileManager.default.createDirectory(at:partsRoot,withIntermediateDirectories:true)
   if !FileManager.default.fileExists(atPath:url.path){FileManager.default.createFile(atPath:url.path,contents:nil)}
   let handle=try FileHandle(forWritingTo:url)
   defer{try? handle.close()}
   try handle.seekToEnd()
   try handle.write(contentsOf:body)
  }catch{open[device]=nil;return Self.failed(chunk.batchID,.diskFull)}
  return nil
 }

 /// Otisky a převod na PNG běží mimo hlavní vlákno; o cíli a duplicitách se rozhodne až po nich.
 private func end(_ batchID:UUID,device:UUID,authorized:@escaping ()->Bool,reply:@escaping (LinkMessage)->Void){
  let key=Self.resultKey(device,batchID)
  if let stored=ledger.results[key]{reply(.batchResult(stored.result));return}
  if waiters[key] != nil{waiters[key]?.append(reply);return}
  guard let header=open.removeValue(forKey:device),header.batchID == batchID else{reply(Self.failed(batchID,.internalError));return}
  waiters[key]=[reply]
  let ordered=header.items.sorted{$0.createdAt<$1.createdAt}
  let parts=ordered.map{(item:$0,url:partURL(device,batchID,$0))}
  let directory=root.appendingPathComponent("Ready-"+UUID().uuidString,isDirectory:true)
  DispatchQueue.global(qos:.utility).async{[weak self] in
   let bad=parts.filter{Self.size($0.url) != $0.item.byteCount || Self.sha256($0.url) != $0.item.sha256}
   var converted:[Converted]=[]
   var failure:DeliveryFailure? = bad.isEmpty ? nil:.checksumMismatch
   if failure == nil{
    do{
     try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
     var next=0
     func name(_:Int)->String{defer{next+=1};return String(format:"%04d",next)+".png"}
     for part in parts{
      if part.item.kind == .screenRecording{
       // Video podle limitů nahrávání; delší než 60 s se rozdělí na části s popiskem.
       let stored=try RemoteVideo.store(part.url,fileExtension:part.item.fileExtension,into:directory,name:name)
       converted.append(Converted(item:part.item,files:stored.map(\.poster),notes:Dictionary(uniqueKeysWithValues:stored.compactMap{p in p.caption.map{(p.poster.lastPathComponent,$0)}})))
      }else{
       let file=directory.appendingPathComponent(name(0))
       try Self.writePNG(from:part.url,to:file)
       converted.append(Converted(item:part.item,files:[file],notes:[:]))
      }
     }
    }catch{NSLog("Screenshot Note: batch item not converted: %@",String(describing:error));failure=Self.conversionFailure(error)}
   }
   DispatchQueue.main.async{
    guard let self else{return}
    var result:BatchResult
    if let failure{
     // Poškozené části se smažou, celé zůstanou pro další pokus.
     if failure == .internalError{self.removeParts(header,device:device)}
     for part in (failure == .checksumMismatch ? bad:[]){try? FileManager.default.removeItem(at:part.url)}
     try? FileManager.default.removeItem(at:directory)
     result=BatchResult(batchID:batchID,sessionID:nil,delivered:0,failure:failure)
    }else if !authorized(){
     // iPhone byl mezitím odebraný; nic se nedoručí.
     try? FileManager.default.removeItem(at:directory);self.removeParts(header,device:device)
     result=BatchResult(batchID:batchID,sessionID:nil,delivered:0,failure:.internalError)
    }else{
     result=self.commit(header,device:device,converted:converted,directory:directory)
    }
    for waiter in self.waiters.removeValue(forKey:key) ?? []{waiter(.batchResult(result))}
   }
  }
 }

 /// Zapíše záznamy a předá dávku ke kontrole; selhání zápisu je selhání doručení.
 /// Ověřená data, která nejde přečíst jako obrázek nebo video, opakování nespraví; plný disk ano.
 private static func conversionFailure(_ error:Error)->DeliveryFailure{
  // Plný disk hlásí AVFoundation často jen jako vnořenou chybu.
  var chain:NSError?=error as NSError
  while let current=chain{
   if current.domain == NSCocoaErrorDomain,current.code == CocoaError.fileWriteOutOfSpace.rawValue{return .diskFull}
   if current.domain == AVFoundationErrorDomain,current.code == AVError.diskFull.rawValue{return .diskFull}
   if current.domain == NSPOSIXErrorDomain,current.code == Int(ENOSPC){return .diskFull}
   chain=current.userInfo[NSUnderlyingErrorKey] as? NSError
  }
  let error=error as NSError
  if error.domain == NSCocoaErrorDomain,error.code == CocoaError.fileReadCorruptFile.rawValue{return .internalError}
  if error.domain == AVFoundationErrorDomain{return .internalError}
  return .diskFull
 }

 /// Méně než 200 MB volného místa bere Mac jako plný disk.
 static func lowOnSpace(_ url:URL)->Bool{
  let free=(try? url.resourceValues(forKeys:[.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
  return free.map{$0<200_000_000} ?? false
 }

 private func commit(_ header:BatchHeader,device:UUID,converted:[Converted],directory:URL)->BatchResult{
  let batchID=header.batchID
  if let stored=ledger.results[Self.resultKey(device,batchID)]{try? FileManager.default.removeItem(at:directory);return stored.result}
  // Cíl se rozhoduje až teď; relace mohla během přenosu skončit v koši.
  let targetID:LibraryID,notices:[DeliveryNotice]
  switch resolve(header.target){
  case .append(let id,let n):targetID=id;notices=n
  case .create(let id,_,_,_,let n):targetID=id;notices=n
  case .reject(let failure):
   try? FileManager.default.removeItem(at:directory);removeParts(header,device:device)
   return BatchResult(batchID:batchID,sessionID:nil,delivered:0,failure:failure)
  }
  let target=targetID.lowercased()
  var seen=Set(ledger.items[target] ?? [])
  var fresh:[Converted]=[],duplicates=0
  for entry in converted{
   if seen.insert(Self.itemKey(entry.item)).inserted{fresh.append(entry);continue}
   duplicates+=1
   for file in entry.files{try? FileManager.default.removeItem(at:file);for side in videoSidecars(file){try? FileManager.default.removeItem(at:side)}}
  }
  var resultNotices=notices
  if duplicates>0{resultNotices.append(.duplicatesSkipped)}
  if !header.missingItemIDs.isEmpty{resultNotices.append(.itemsMissingOnPhone)}
  let result=BatchResult(batchID:batchID,sessionID:targetID,delivered:fresh.count,skippedDuplicates:duplicates,notices:resultNotices)
  // Záznam se zapíše před předáním; když zápis selže, nic se nedoručí a iPhone to zkusí znovu.
  let previous=ledger
  let keys=fresh.map{Self.itemKey($0.item)}
  ledger.items[target]=Array(((ledger.items[target] ?? [])+keys).suffix(Self.maxKeysPerTarget))
  var used=ledger.used ?? [:];used[target]=now();ledger.used=used
  ledger.results[Self.resultKey(device,batchID)]=Ledger.Stored(result:result,at:now())
  prune()
  guard saveLedger() else{ledger=previous;try? FileManager.default.removeItem(at:directory);return BatchResult(batchID:batchID,sessionID:nil,delivered:0,failure:.diskFull)}
  let notes=fresh.reduce(into:[String:String]()){$0.merge($1.notes){a,_ in a}}
  if !fresh.isEmpty,!deliver(Delivery(device:device,batchID:batchID,target:header.target,files:fresh.flatMap(\.files),directory:directory,keys:keys.map{target+"\n"+$0},notes:notes)){
   ledger=previous;_ = saveLedger()
   try? FileManager.default.removeItem(at:directory)
   // Odložení ke kontrole selže hlavně na plném disku; iPhone dávku pošle znovu.
   return BatchResult(batchID:batchID,sessionID:nil,delivered:0,failure:Self.lowOnSpace(root) ? .diskFull:.internalError)
  }
  if fresh.isEmpty{try? FileManager.default.removeItem(at:directory)}
  removeParts(header,device:device)
  return result
 }

 /// Staré výsledky a otisky dlouho nepoužitých cílů pryč; záznam tak neroste bez konce.
 private func prune(){
  let results=now().addingTimeInterval(-Self.resultLifetime),targets=now().addingTimeInterval(-Self.targetLifetime)
  ledger.results=ledger.results.filter{$0.value.at>results}
  let used=ledger.used ?? [:]
  ledger.items=ledger.items.filter{(used[$0.key] ?? now())>targets}
  ledger.used=used.filter{$0.value>targets && ledger.items[$0.key] != nil}
 }

 private func saveLedger()->Bool{
  do{
   try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
   try JSONEncoder().encode(ledger).write(to:ledgerURL,options:.atomic)
   return true
  }catch{NSLog("Screenshot Note: batch ledger not saved: %@",error.localizedDescription);return false}
 }

 /// Opuštěné části a nepředané převody se po čase smažou.
 private func sweep(){
  let fm=FileManager.default,limit=now().addingTimeInterval(-Self.partLifetime)
  for url in (try? fm.contentsOfDirectory(at:partsRoot,includingPropertiesForKeys:[.contentModificationDateKey])) ?? []{
   if let date=(try? url.resourceValues(forKeys:[.contentModificationDateKey]))?.contentModificationDate,date<limit{try? fm.removeItem(at:url)}
  }
  // Nepředané převody jen po stejné době; z nepřesunuté složky může uživatel fotky ještě zachraňovat.
  for url in (try? fm.contentsOfDirectory(at:root,includingPropertiesForKeys:[.contentModificationDateKey])) ?? [] where url.lastPathComponent.hasPrefix("Ready-"){
   if let date=(try? url.resourceValues(forKeys:[.contentModificationDateKey]))?.contentModificationDate,date<limit{try? fm.removeItem(at:url)}
  }
 }

 private func removeParts(_ header:BatchHeader,device:UUID){for item in header.items{try? FileManager.default.removeItem(at:partURL(device,header.batchID,item))}}

 /// Rozpracovaná část podle zařízení, dávky, položky a otisku; jiný obsah začne od nuly.
 func partURL(_ device:UUID,_ batchID:UUID,_ item:ItemHeader)->URL{
  let key=Data((device.uuidString+batchID.uuidString+item.id).utf8)+item.sha256+withUnsafeBytes(of:item.byteCount.bigEndian){Data($0)}
  return partsRoot.appendingPathComponent(SHA256.hash(data:key).map{String(format:"%02x",$0)}.joined())
 }

 private func partSize(_ device:UUID,_ batchID:UUID,_ item:ItemHeader)->Int64{Self.size(partURL(device,batchID,item))}

 private static func size(_ url:URL)->Int64{((try? FileManager.default.attributesOfItem(atPath:url.path))?[.size] as? NSNumber)?.int64Value ?? 0}

 static func sha256(_ url:URL)->Data?{
  guard let handle=try? FileHandle(forReadingFrom:url) else{return nil}
  defer{try? handle.close()}
  var hasher=SHA256()
  while let chunk=try? handle.read(upToCount:1<<20),!chunk.isEmpty{hasher.update(data:chunk)}
  return Data(hasher.finalize())
 }

 /// PNG, JPEG i HEIC z Fotek; do relace jde vždy PNG, otočené podle EXIF.
 static func writePNG(from source:URL,to destination:URL)throws{
  guard let input=CGImageSourceCreateWithURL(source as CFURL,nil),let properties=CGImageSourceCopyPropertiesAtIndex(input,0,nil) as? [CFString:Any],
        let width=properties[kCGImagePropertyPixelWidth] as? Int,let height=properties[kCGImagePropertyPixelHeight] as? Int else{throw CocoaError(.fileReadCorruptFile)}
  let options:[CFString:Any]=[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:max(width,height),kCGImageSourceShouldCache:false]
  guard let image=CGImageSourceCreateThumbnailAtIndex(input,0,options as CFDictionary),
        let output=CGImageDestinationCreateWithURL(destination as CFURL,UTType.png.identifier as CFString,1,nil) else{throw CocoaError(.fileReadCorruptFile)}
  CGImageDestinationAddImage(output,image,nil)
  guard CGImageDestinationFinalize(output) else{throw CocoaError(.fileWriteUnknown)}
 }
}
