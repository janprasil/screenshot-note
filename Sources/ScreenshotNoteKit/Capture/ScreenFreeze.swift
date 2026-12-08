import AppKit
import UniformTypeIdentifiers

/// Snímky displejů pořízené před výběrem výřezu. Překryv výběru tak nezruší hover a podobné stavy stránky.
struct FrozenScreens {
 /// Rámec displeje v globálních bodech AppKit a jeho snímek v pixelech.
 let shots:[(frame:NSRect,image:CGImage)]

 /// Každý displej zvlášť přes `screencapture -R`; nil, když se kterýkoli snímek nepovede.
 static func capture(_ screens:[NSScreen],_ done:@escaping (FrozenScreens?)->Void) {
  let frames=screens.map(\.frame),primary=NSScreen.screens.first?.frame.height ?? 0
  DispatchQueue.global(qos:.userInitiated).async{
   let folder=fm.temporaryDirectory.appendingPathComponent("freeze-"+UUID().uuidString)
   defer{try? fm.removeItem(at:folder)}
   guard (try? fm.createDirectory(at:folder,withIntermediateDirectories:true)) != nil else{DispatchQueue.main.async{done(nil)};return}
   let jobs=frames.enumerated().map{index,frame->(Process,URL) in
    let file=folder.appendingPathComponent("\(index).png"),rect=quartzRect(frame,primaryHeight:primary)
    let process=Process();process.executableURL=URL(fileURLWithPath:"/usr/sbin/screencapture")
    process.arguments=["-x","-R",[rect.minX,rect.minY,rect.width,rect.height].map{String(Int($0))}.joined(separator:","),file.path]
    return (process,file)
   }
   // Displeje se snímají souběžně, aby zmrazení nezdrželo výběr.
   let started=jobs.map{(try? $0.0.run()) != nil}
   let images=zip(jobs,started).map{job,running->CGImage? in
    let (process,file)=job
    guard running else{return nil}
    process.waitUntilExit()
    guard process.terminationStatus==0,let source=CGImageSourceCreateWithURL(file as CFURL,nil) else{return nil}
    // Dekódovat hned, soubor se po návratu maže.
    return CGImageSourceCreateImageAtIndex(source,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary)
   }
   let result=images.allSatisfy{$0 != nil} ? FrozenScreens(shots:zip(frames,images.compactMap{$0}).map{($0,$1)}):nil
   DispatchQueue.main.async{done(result)}
  }
 }

 func image(for frame:NSRect)->CGImage?{shots.first{$0.frame==frame}?.image}

 /// Uloží výřez (globální body AppKit, v rámci jednoho displeje) jako PNG s DPI displeje, stejně jako `screencapture -R`.
 func crop(_ rect:NSRect,to file:URL)->Bool {
  // Celé body jako u `screencapture -R`, jinak nesedí poměr pixelů a bodů pro mapu elementů.
  let rect=rect.integral
  guard let shot=shots.max(by:{area($0.frame.intersection(rect))<area($1.frame.intersection(rect))}),area(shot.frame.intersection(rect))>0 else{return false}
  let local=shot.frame.intersection(rect),scale=CGFloat(shot.image.width)/shot.frame.width
  let pixels=CGRect(x:(local.minX-shot.frame.minX)*scale,y:(shot.frame.maxY-local.maxY)*scale,width:local.width*scale,height:local.height*scale).integral
  guard let cropped=shot.image.cropping(to:pixels),let out=CGImageDestinationCreateWithURL(file as CFURL,UTType.png.identifier as CFString,1,nil) else{return false}
  CGImageDestinationAddImage(out,cropped,[kCGImagePropertyDPIWidth:72*scale,kCGImagePropertyDPIHeight:72*scale] as CFDictionary)
  return CGImageDestinationFinalize(out)
 }

 private func area(_ rect:CGRect)->CGFloat{rect.isNull ? 0:rect.width*rect.height}
}
