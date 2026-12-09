import CryptoKit
import Foundation
import ImageIO
import ScreenshotNoteLink
import UniformTypeIdentifiers
@testable import ScreenshotNoteKit

private struct BatchTestError:LocalizedError{let message:String;var errorDescription:String?{message}}

/// Dávky z Fotek: navázání, otisk, převod na PNG, pořadí, výsledek opakované dávky, duplicity, trvalé záznamy.
func remoteBatchTests()async throws{
 func check(_ condition:Bool,_ message:String)throws{if !condition{throw BatchTestError(message:message)}}
 func image(width:Int,type:UTType)->Data{
  let context=CGContext(data:nil,width:width,height:10,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
  context.setFillColor(CGColor(red:1,green:0,blue:0,alpha:1));context.fill(CGRect(x:0,y:0,width:width,height:10))
  let data=NSMutableData(),dest=CGImageDestinationCreateWithData(data,type.identifier as CFString,1,nil)!
  CGImageDestinationAddImage(dest,context.makeImage()!,nil);_ = CGImageDestinationFinalize(dest)
  return data as Data
 }
 func width(_ url:URL)->Int?{
  guard let source=CGImageSourceCreateWithURL(url as CFURL,nil),let p=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any] else{return nil}
  return p[kCGImagePropertyPixelWidth] as? Int
 }
 func item(_ id:String,_ data:Data,_ ext:String,at seconds:TimeInterval,kind:ItemKind = .screenshot)->ItemHeader{
  ItemHeader(id:id,kind:kind,createdAt:Date(timeIntervalSince1970:seconds),byteCount:Int64(data.count),sha256:Data(SHA256.hash(data:data)),fileExtension:ext)
 }
 /// Odpověď na zprávu, nebo nil, když skončila bez odpovědi.
 func send(_ receiver:RemoteBatchReceiver,_ message:LinkMessage,body:Data=Data(),device:UUID)async->LinkMessage?{
  await withCheckedContinuation{c in DispatchQueue.main.async{
   var once=false
   _ = receiver.handle(message,body:body,device:device,reply:{if !once{once=true;c.resume(returning:$0)}},finished:{if !once{once=true;c.resume(returning:nil)}})
  }}
 }
 func result(_ reply:LinkMessage?)->BatchResult?{if case .batchResult(let r)=reply{return r};return nil}
 func upload(_ receiver:RemoteBatchReceiver,_ header:BatchHeader,_ data:[String:Data],device:UUID,from offsets:[String:Int64]=[:])async{
  for item in header.items{
   let body=data[item.id]!,start=Int(offsets[item.id] ?? 0)
   var offset=start
   while offset<body.count{
    let end=min(offset+7,body.count)
    _ = await send(receiver,.chunk(ChunkHeader(batchID:header.batchID,itemID:item.id,offset:Int64(offset))),body:body.subdata(in:offset..<end),device:device)
    offset=end
   }
  }
 }

 let root=FileManager.default.temporaryDirectory.appendingPathComponent("ScreenshotNote-BatchTest-"+UUID().uuidString)
 defer{try? FileManager.default.removeItem(at:root)}
 let phone=UUID(),target=SessionRef.existing(id:"session-1")
 var delivered:[RemoteBatchReceiver.Delivery]=[]
 var accepts=true
 func make()->RemoteBatchReceiver{
  let r=RemoteBatchReceiver(root:root)
  r.resolve={ref in if case .existing(let id)=ref,id == "gone"{return .reject(.unknownSession)};return .append(sessionID:"session-1",notices:[])}
  r.deliver={delivered.append($0);return accepts}
  return r
 }
 var receiver=make()

 // Dvě položky, PNG a JPEG; do relace jdou jako PNG seřazené podle data pořízení.
 let png=image(width:30,type:.png),jpg=image(width:20,type:.jpeg)
 let late=item("photo-late",png,"png",at:2000),early=item("photo-early",jpg,"jpg",at:1000)
 let first=BatchHeader(batchID:UUID(),target:target,items:[late,early])
 guard case .resume(let state)=await send(receiver,.batchBegin(first),device:phone) else{throw BatchTestError(message:"begin did not resume")}
 try check(state.received == ["photo-late":0,"photo-early":0],"fresh resume: \(state.received)")
 await upload(receiver,first,["photo-late":png,"photo-early":jpg],device:phone)
 let firstResult=result(await send(receiver,.batchEnd(batchID:first.batchID),device:phone))
 try check(firstResult?.failure == nil && firstResult?.delivered == 2 && firstResult?.sessionID == "session-1","first batch: \(String(describing:firstResult))")
 try check(delivered.count == 1 && delivered[0].files.map{width($0)} == [20,30],"order and PNG: \(delivered.map{$0.files.map{width($0)}})")
 try check(delivered[0].files.allSatisfy{(try? Data(contentsOf:$0).prefix(4)) == Data([0x89,0x50,0x4E,0x47])},"files are PNG")
 print("PASS: a batch from iPhone Photos arrives in chunks, passes its checksums and goes to review as PNGs ordered by capture time")

 // Opakovaná dávka dostane uložený výsledek i po restartu appky; nic se nedoručí znovu.
 receiver=make()
 try check(result(await send(receiver,.batchBegin(first),device:phone)) == firstResult && delivered.count == 1,"retried batch")
 // Stejné položky v nové dávce se přeskočí jako duplicity.
 let again=BatchHeader(batchID:UUID(),target:target,items:[late])
 _ = await send(receiver,.batchBegin(again),device:phone)
 await upload(receiver,again,["photo-late":png],device:phone)
 let dupe=result(await send(receiver,.batchEnd(batchID:again.batchID),device:phone))
 try check(dupe?.delivered == 0 && dupe?.skippedDuplicates == 1 && dupe?.notices == [.duplicatesSkipped] && delivered.count == 1,"duplicates: \(String(describing:dupe))")
 // Zahozená kontrola uvolní otisky; stejnou fotku pak jde poslat znovu.
 try check(delivered[0].keys.count == 2 && delivered[0].keys.allSatisfy{$0.hasPrefix("session-1\n")},"keys: \(delivered[0].keys)")
 receiver.release(delivered[0].keys)
 let resent=BatchHeader(batchID:UUID(),target:target,items:[late])
 _ = await send(receiver,.batchBegin(resent),device:phone)
 await upload(receiver,resent,["photo-late":png],device:phone)
 try check(result(await send(receiver,.batchEnd(batchID:resent.batchID),device:phone))?.delivered == 1 && delivered.count == 2,"released item delivered again")
 delivered.removeLast()
 print("PASS: a retried batch gets its stored result after a restart and items already delivered to the target are skipped as duplicates until their review is discarded")

 // Přerušený přenos naváže od přijatých bajtů.
 let more=image(width:40,type:.png),next=item("photo-next",more,"png",at:3000)
 let resumed=BatchHeader(batchID:UUID(),target:target,items:[next])
 _ = await send(receiver,.batchBegin(resumed),device:phone)
 _ = await send(receiver,.chunk(ChunkHeader(batchID:resumed.batchID,itemID:"photo-next",offset:0)),body:more.prefix(10),device:phone)
 receiver=make()
 guard case .resume(let half)=await send(receiver,.batchBegin(resumed),device:phone) else{throw BatchTestError(message:"no resume")}
 try check(half.received == ["photo-next":10],"resume offset: \(half.received)")
 // Mezera v zápisu dávku ukončí.
 try check(result(await send(receiver,.chunk(ChunkHeader(batchID:resumed.batchID,itemID:"photo-next",offset:20)),body:more.subdata(in:20..<30),device:phone))?.failure == .internalError,"gap rejected")
 _ = await send(receiver,.batchBegin(resumed),device:phone)
 await upload(receiver,resumed,["photo-next":more],device:phone,from:["photo-next":10])
 try check(result(await send(receiver,.batchEnd(batchID:resumed.batchID),device:phone))?.delivered == 1 && delivered.count == 2,"resumed batch delivered")
 print("PASS: an interrupted batch resumes from the bytes the Mac already has; a gap in the chunks ends the batch")

 // Poškozená data, zmizelý cíl, nepřevzetí ke kontrole a video zatím selžou bez záznamu.
 let broken=item("photo-broken",more,"png",at:4000)
 let bad=BatchHeader(batchID:UUID(),target:target,items:[broken])
 _ = await send(receiver,.batchBegin(bad),device:phone)
 await upload(receiver,bad,["photo-broken":png.prefix(more.count) + Data(count:max(0,more.count-png.count))],device:phone)
 try check(result(await send(receiver,.batchEnd(batchID:bad.batchID),device:phone))?.failure == .checksumMismatch,"checksum")
 try check(result(await send(receiver,.batchBegin(BatchHeader(batchID:UUID(),target:.existing(id:"gone"),items:[next])),device:phone))?.failure == .unknownSession,"gone target")
 accepts=false
 let refused=BatchHeader(batchID:UUID(),target:target,items:[item("photo-refused",more,"png",at:5000)])
 _ = await send(receiver,.batchBegin(refused),device:phone)
 await upload(receiver,refused,["photo-refused":more],device:phone)
 try check(result(await send(receiver,.batchEnd(batchID:refused.batchID),device:phone))?.failure == .internalError,"refused delivery")
 accepts=true
 guard case .resume=await send(receiver,.batchBegin(refused),device:phone) else{throw BatchTestError(message:"refused batch not retried")}
 try check(result(await send(receiver,.batchEnd(batchID:refused.batchID),device:phone))?.delivered == 1,"refused batch delivered on retry")
 let clip=Data(repeating:7,count:16)
 let video=BatchHeader(batchID:UUID(),target:target,items:[item("clip",clip,"mp4",at:6000,kind:.screenRecording)])
 _ = await send(receiver,.batchBegin(video),device:phone)
 await upload(receiver,video,["clip":clip],device:phone)
 try check(result(await send(receiver,.batchEnd(batchID:video.batchID),device:phone))?.failure == .internalError,"video not yet supported")
 print("PASS: a corrupted item, a vanished target or a delivery the Mac did not take fails the batch without recording it; the retry then delivers")
}
