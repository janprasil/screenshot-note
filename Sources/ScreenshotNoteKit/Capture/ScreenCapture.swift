import AppKit
import CoreGraphics

/// Systémové snímání obrazovky; místní i vzdálený snímek jdou tudy.
enum ScreenCapture {
 static func process(arguments:[String],file:URL)->Process{
  let process=Process()
  process.executableURL=URL(fileURLWithPath:"/usr/sbin/screencapture")
  process.arguments=["-x"]+arguments+[file.path]
  return process
 }

 /// Výřez v globálních bodech Quartz; celý displej se tak určí jednoznačně, na rozdíl od `-D`.
 static func regionArguments(_ bounds:CGRect)->[String]{
  ["-R",[bounds.minX,bounds.minY,bounds.width,bounds.height].map{String(Int($0.rounded()))}.joined(separator:",")]
 }

 /// Snímek celého displeje do souboru; `completion` běží na hlavní frontě a hlásí, zda soubor vznikl.
 static func captureDisplay(bounds:CGRect,to file:URL,completion:@escaping (Bool)->Void){
  let process=process(arguments:regionArguments(bounds),file:file)
  process.terminationHandler={p in
   let ok=p.terminationStatus == 0 && FileManager.default.fileExists(atPath:file.path)
   DispatchQueue.main.async{completion(ok)}
  }
  do{try process.run()}catch{DispatchQueue.main.async{completion(false)}}
 }

 /// Zmenšený JPEG obrázku, delší strana nejvýš `maxPixels`.
 static func thumbnail(of file:URL,maxPixels:Int)->Data?{
  guard let source=CGImageSourceCreateWithURL(file as CFURL,nil) else{return nil}
  let options:[CFString:Any]=[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:maxPixels,kCGImageSourceCreateThumbnailWithTransform:true]
  guard let image=CGImageSourceCreateThumbnailAtIndex(source,0,options as CFDictionary) else{return nil}
  let data=NSMutableData()
  guard let target=CGImageDestinationCreateWithData(data,"public.jpeg" as CFString,1,nil) else{return nil}
  CGImageDestinationAddImage(target,image,[kCGImageDestinationLossyCompressionQuality:0.6] as CFDictionary)
  return CGImageDestinationFinalize(target) ? data as Data:nil
 }
}
