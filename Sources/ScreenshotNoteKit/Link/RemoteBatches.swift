import CryptoKit
import Foundation
import ImageIO
import ScreenshotNoteLink
import UniformTypeIdentifiers

/// Příjem dávek z Fotek iPhonu: části po kouscích s navázáním, otisk před předáním, výsledky a otisky položek na disku.
/// Ověřené snímky jdou ke kontrole na Macu; samy se nikdy neuloží ani nenahrají.
final class RemoteBatchReceiver {
 /// Ověřená dávka připravená ke kontrole; soubory PNG seřazené podle data pořízení.
 struct Delivery{let device:UUID;let batchID:UUID;let target:SessionRef;let files:[URL];let directory:URL}
 /// Trvalé záznamy: otisky položek po cílech a výsledky dávek po zařízeních.
 struct Ledger:Codable{
  struct Stored:Codable{var result:BatchResult;var at:Date}
  var items:[String:[String]]=[:]
  var results:[String:Stored]=[:]
 }

 /// Předá ověřenou dávku ke kontrole; false = nepovedlo se a dávka se nezapíše jako doručená.
 var deliver:(Delivery)->Bool={_ in false}
 /// Rozhodnutí o cíli podle aktuální knihovny Macu.
 var resolve:(SessionRef)->DeliveryDecision={_ in .reject(.unknownSession)}
 var now:()->Date=Date.init

 let root:URL
 private var open:[UUID:BatchHeader]=[:]
 private(set) var ledger=Ledger()
 /// Výsledky starší než tohle se zahodí; iPhone dávku zkouší znovu nejvýš pár dní.
 static let resultLifetime:TimeInterval=30*24*3600
 static let maxKeysPerTarget=5000

 init(root:URL){
  self.root=root
  if let data=try? Data(contentsOf:ledgerURL),let saved=try? JSONDecoder().decode(Ledger.self,from:data){ledger=saved}
 }

 private var ledgerURL:URL{root.appendingPathComponent("ledger.json")}
 private var partsRoot:URL{root.appendingPathComponent("Parts",isDirectory:true)}

 /// Zpracuje zprávu dávky; ostatní zprávy vrátí false. `reply` posílá odpověď, `finished` končí bez ní.
 func handle(_ message:LinkMessage,body:Data,device:UUID,reply:@escaping (LinkMessage)->Void,finished:@escaping ()->Void)->Bool{
  switch message{
  case .batchBegin(let header):reply(begin(header,device:device))
  case .chunk(let chunk):if let failure=write(chunk,body:body,device:device){reply(failure)}else{finished()}
  case .batchEnd(let batchID):end(batchID,device:device,reply:reply)
  default:return false
  }
  return true
 }

 private static func failed(_ batchID:UUID,_ failure:DeliveryFailure)->LinkMessage{.batchResult(BatchResult(batchID:batchID,sessionID:nil,delivered:0,failure:failure))}
 private static func resultKey(_ device:UUID,_ batchID:UUID)->String{device.uuidString+"/"+batchID.uuidString}
 private static func itemKey(_ item:ItemHeader)->String{item.id+"|"+item.sha256.base64EncodedString()}

 private func begin(_ header:BatchHeader,device:UUID)->LinkMessage{
  guard header.isValid else{return Self.failed(header.batchID,.internalError)}
  // Už doručená dávka dostane uložený výsledek; nic se nezdvojí.
  if let stored=ledger.results[Self.resultKey(device,header.batchID)]{return .batchResult(stored.result)}
  if case .reject(let failure)=resolve(header.target){return Self.failed(header.batchID,failure)}
  open[device]=header
  var received:[String:Int64]=[:]
  for item in header.items{received[item.id]=min(partSize(device,header.batchID,item),item.byteCount)}
  return .resume(ResumeState(batchID:header.batchID,received:received))
 }

 /// Jen souvislý zápis v rámci ohlášené velikosti; jinak dávka končí chybou.
 private func write(_ chunk:ChunkHeader,body:Data,device:UUID)->LinkMessage?{
  guard let header=open[device],header.batchID == chunk.batchID,let item=header.items.first(where:{$0.id == chunk.itemID}) else{return Self.failed(chunk.batchID,.internalError)}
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

 /// Otisky se počítají mimo hlavní vlákno; o cíli se rozhodne až po nich.
 private func end(_ batchID:UUID,device:UUID,reply:@escaping (LinkMessage)->Void){
  guard let header=open.removeValue(forKey:device),header.batchID == batchID else{reply(Self.failed(batchID,.internalError));return}
  let parts=header.items.map{(item:$0,url:partURL(device,batchID,$0))}
  DispatchQueue.global(qos:.utility).async{[weak self] in
   let intact=parts.allSatisfy{part in Self.size(part.url) == part.item.byteCount && Self.sha256(part.url) == part.item.sha256}
   DispatchQueue.main.async{
    guard let self else{return}
    guard intact else{
     for part in parts{try? FileManager.default.removeItem(at:part.url)}
     reply(Self.failed(batchID,.checksumMismatch));return
    }
    reply(.batchResult(self.commit(header,device:device)))
   }
  }
 }

 /// Převede položky, zapíše záznamy a předá dávku ke kontrole; selhání zápisu je selhání doručení.
 func commit(_ header:BatchHeader,device:UUID)->BatchResult{
  let batchID=header.batchID
  // Cíl se rozhoduje až teď; relace mohla během přenosu skončit v koši.
  let decision=resolve(header.target)
  let targetID:LibraryID,notices:[DeliveryNotice]
  switch decision{
  case .append(let id,let n):targetID=id;notices=n
  case .create(let id,_,_,_,let n):targetID=id;notices=n
  case .reject(let failure):return BatchResult(batchID:batchID,sessionID:nil,delivered:0,failure:failure)
  }
  // Záznamy záznamů obrazovky (převod a dělení videa) přijdou v další části; do té doby dávka s videem selže celá.
  guard !header.items.contains(where:{$0.kind == .screenRecording}) else{return BatchResult(batchID:batchID,sessionID:nil,delivered:0,failure:.internalError)}
  let key=targetID.lowercased()
  var seen=Set(ledger.items[key] ?? [])
  var fresh:[ItemHeader]=[],duplicates=0
  for item in header.items.sorted(by:{$0.createdAt<$1.createdAt}){
   if seen.insert(Self.itemKey(item)).inserted{fresh.append(item)}else{duplicates+=1}
  }
  let directory=root.appendingPathComponent("Ready-"+UUID().uuidString,isDirectory:true)
  var files:[URL]=[]
  do{
   try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
   for (index,item) in fresh.enumerated(){
    let file=directory.appendingPathComponent(String(format:"%04d",index)+".png")
    try Self.writePNG(from:partURL(device,batchID,item),to:file)
    files.append(file)
   }
  }catch{
   try? FileManager.default.removeItem(at:directory)
   return BatchResult(batchID:batchID,sessionID:nil,delivered:0,failure:.diskFull)
  }
  var resultNotices=notices
  if duplicates>0{resultNotices.append(.duplicatesSkipped)}
  if !header.missingItemIDs.isEmpty{resultNotices.append(.itemsMissingOnPhone)}
  let result=BatchResult(batchID:batchID,sessionID:targetID,delivered:fresh.count,skippedDuplicates:duplicates,notices:resultNotices)
  // Záznam se zapíše před předáním; když zápis selže, nic se nedoručí a iPhone to zkusí znovu.
  let previous=ledger
  var keys=ledger.items[key] ?? []
  keys.append(contentsOf:fresh.map(Self.itemKey))
  ledger.items[key]=Array(keys.suffix(Self.maxKeysPerTarget))
  ledger.results[Self.resultKey(device,batchID)]=Ledger.Stored(result:result,at:now())
  let limit=now().addingTimeInterval(-Self.resultLifetime)
  ledger.results=ledger.results.filter{$0.value.at>limit}
  guard saveLedger() else{ledger=previous;try? FileManager.default.removeItem(at:directory);return BatchResult(batchID:batchID,sessionID:nil,delivered:0,failure:.diskFull)}
  if !files.isEmpty,!deliver(Delivery(device:device,batchID:batchID,target:header.target,files:files,directory:directory)){
   ledger=previous;_ = saveLedger()
   try? FileManager.default.removeItem(at:directory)
   return BatchResult(batchID:batchID,sessionID:nil,delivered:0,failure:.internalError)
  }
  if files.isEmpty{try? FileManager.default.removeItem(at:directory)}
  for item in header.items{try? FileManager.default.removeItem(at:partURL(device,batchID,item))}
  return result
 }

 private func saveLedger()->Bool{
  do{
   try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
   try JSONEncoder().encode(ledger).write(to:ledgerURL,options:.atomic)
   return true
  }catch{NSLog("Screenshot Note: batch ledger not saved: %@",error.localizedDescription);return false}
 }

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

 /// PNG, JPEG i HEIC z Fotek; do relace jde vždy PNG.
 static func writePNG(from source:URL,to destination:URL)throws{
  guard let input=CGImageSourceCreateWithURL(source as CFURL,nil),let image=CGImageSourceCreateImageAtIndex(input,0,[kCGImageSourceShouldCache:false] as CFDictionary),
        let output=CGImageDestinationCreateWithURL(destination as CFURL,UTType.png.identifier as CFString,1,nil) else{throw CocoaError(.fileReadCorruptFile)}
  CGImageDestinationAddImage(output,image,nil)
  guard CGImageDestinationFinalize(output) else{throw CocoaError(.fileWriteUnknown)}
 }
}
