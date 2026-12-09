import AppKit
import CoreGraphics

/// Systémové snímání obrazovky; místní i vzdálený snímek jdou tudy.
enum ScreenCapture {
 /// Běžící snímky celého displeje; jen hlavní fronta.
 private static var running:[ObjectIdentifier:Process]=[:]

 /// Ukončí rozběhnuté snímky, třeba při ukončení appky.
 /// Proces, který po SIGTERM do 1 s neskončí, se ukončí natvrdo; appka po sobě nenechá běžící snímek.
 static func terminateAll(){
  let processes=running.values.filter(\.isRunning)
  running.removeAll()
  for process in processes{process.terminate()}
  let deadline=Date().addingTimeInterval(1)
  while processes.contains(where:\.isRunning),Date()<deadline{usleep(20_000)}
  for process in processes where process.isRunning{kill(process.processIdentifier,SIGKILL)}
 }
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

 /// Snímek celého displeje do souboru; `completion` běží jednou na hlavní frontě a hlásí, zda soubor vznikl.
 /// Zaseknutý proces se po `timeout` ukončí a snímek selže.
 static func captureDisplay(bounds:CGRect,to file:URL,timeout:TimeInterval=10,completion:@escaping (Bool)->Void){
  let process=process(arguments:regionArguments(bounds),file:file)
  var finished=false
  func finish(_ ok:Bool){
   guard !finished else{return}
   finished=true;completion(ok)
  }
  var timedOut=false
  let id=ObjectIdentifier(process)
  process.terminationHandler={p in
   DispatchQueue.main.async{
    running[id]=nil
    // Po vypršení limitu se soubor maže až po skutečném konci procesu, pozdní zápis tak nezůstane.
    if timedOut{try? FileManager.default.removeItem(at:file);finish(false);return}
    finish(p.terminationStatus == 0 && FileManager.default.fileExists(atPath:file.path))
   }
  }
  do{try process.run()}catch{DispatchQueue.main.async{finish(false)};return}
  running[id]=process
  func expire(){
   guard !finished,!timedOut,process.isRunning else{return}
   timedOut=true;process.terminate()
   // Proces, který nereaguje ani na SIGTERM, se ukončí natvrdo.
   DispatchQueue.main.asyncAfter(deadline:.now()+2){if process.isRunning{kill(process.processIdentifier,SIGKILL)}}
  }
  // Dva časovače: monotónní nezávisí na změně hodin, nástěnný počítá i spánek; platí dřívější.
  DispatchQueue.main.asyncAfter(deadline:.now()+timeout){expire()}
  DispatchQueue.main.asyncAfter(wallDeadline:.now()+timeout){expire()}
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
