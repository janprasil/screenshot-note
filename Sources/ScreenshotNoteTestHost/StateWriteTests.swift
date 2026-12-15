import AppKit
@testable import ScreenshotNoteKit

/// Zápisy stavu přes bestEffort, hlášky chyb se zachovanými metadaty a jediné přidání snímku do konceptu.
@MainActor func stateWriteTests() throws {
 let root=fm.temporaryDirectory.appendingPathComponent("sn-state-"+UUID().uuidString)
 try fm.createDirectory(at:root,withIntermediateDirectories:true);defer{try? fm.removeItem(at:root)}
 // bestEffort: úspěch i selhání vrátí výsledek, chyba nepropadne.
 assert(bestEffort("ok"){try Data("x".utf8).write(to:root.appendingPathComponent("ok.txt"))})
 assert(!bestEffort("missing directory"){try Data("x".utf8).write(to:root.appendingPathComponent("missing/x.txt"),options:.atomic)})
 print("PASS: bestEffort state writes report failure to the caller and log it instead of dropping it silently")

 // Migrace starých značek: nezapsaný soubor nechá složku nedokončenou a další průchod ji dodělá.
 let previousIndex=SessionIndex.shared;SessionIndex.shared=SessionIndex(file:root.appendingPathComponent("index.json"));defer{SessionIndex.shared=previousIndex}
 let legacy=root.appendingPathComponent("legacy");try fm.createDirectory(at:legacy.appendingPathComponent("assets"),withIntermediateDirectories:true)
 try Data([5]).write(to:legacy.appendingPathComponent("assets/l1.png"))
 let (marked,_)=legacyMarkdown("LOCKED-ID","Zamčená","Text",["l1.png"]),markedFile=legacy.appendingPathComponent("Locked.md")
 try marked.write(to:markedFile,atomically:true,encoding:.utf8)
 try fm.setAttributes([.posixPermissions:0o555],ofItemAtPath:legacy.path)
 migrateLegacyMarkers(in:legacy)
 try fm.setAttributes([.posixPermissions:0o755],ofItemAtPath:legacy.path)
 let unmigrated=try String(contentsOf:markedFile,encoding:.utf8)
 assert(!SessionIndex.shared.isMigrated(legacy) && unmigrated.contains("<!-- screenshot-note:v1"),"failed write leaves the folder unmigrated")
 migrateLegacyMarkers(in:legacy)
 let migrated=try String(contentsOf:markedFile,encoding:.utf8)
 assert(SessionIndex.shared.isMigrated(legacy) && !migrated.contains("<!-- screenshot-note:") && SessionIndex.shared.records(file:markedFile).count==1,"retry migrates")
 print("PASS: a legacy marker migration whose write failed is retried on the next pass instead of being marked done")

 // Přeložená hláška nese Retry-After, důvod, detaily i příznak týmu původní chyby.
 var original=CloudFailure("raw",status:429,retryAfter:42,code:"folder_limit",reason:"why",malformedReason:true,details:Data("{\"a\":1}".utf8));original.team=true
 for (failure,message) in [(CloudFolders.friendly(original),L("Byl dosažen limit počtu cloudových složek.")),(original.withMessage("jiný text"),"jiný text")] {
  assert(failure.message==message && failure.status==429 && failure.retryAfter==42 && failure.code=="folder_limit" && failure.reason=="why" && failure.malformedReason && failure.details==original.details && failure.team,message)
 }
 var forbidden=CloudFailure("raw",status:403,retryAfter:5,code:"role_forbidden",details:Data("{}".utf8));forbidden.team=true
 for failure in [CloudFolders.friendly(forbidden),CloudFolders.friendlySubfolder(forbidden)] {
  assert(failure.status==403 && failure.code=="role_forbidden" && failure.retryAfter==5 && failure.details != nil && failure.team && failure.message != "raw")
 }
 let subfolder=CloudFolders.friendlySubfolder(CloudFailure("raw",status:409,retryAfter:7,code:"subfolder_conflict",details:Data("{}".utf8)))
 assert(subfolder.retryAfter==7 && subfolder.details != nil && subfolder.code=="subfolder_conflict" && subfolder.message != "raw")
 let delayed=original.withMessage("později",retryAfter:30);assert(delayed.retryAfter==30 && delayed.code=="folder_limit" && delayed.team && delayed.malformedReason)
 print("PASS: friendly cloud folder and subfolder messages keep Retry-After, reason, details and the team flag")

 // Přidání snímku: duplicita, lomítko a chybějící soubor se odmítnou; kontext a texty z akce Zkratek jen u přijatého.
 try Data([1]).write(to:root.appendingPathComponent("a.png"));try Data([1]).write(to:root.appendingPathComponent("b.png"))
 var draft=Draft(images:[],comment:"")
 try draft.appendShot("a.png",root:root,context:true,request:CaptureRequest(title:"Nový",note:"Chyba"))
 assert(draft.images==["a.png"] && draft.contexts==["a.png":"a.png.context.json"] && draft.title=="Nový" && draft.imageNotes==["a.png":"Chyba"])
 try fm.createDirectory(at:root.appendingPathComponent("dir.png"),withIntermediateDirectories:true)
 try fm.createSymbolicLink(at:root.appendingPathComponent("link.png"),withDestinationURL:root.appendingPathComponent("b.png"))
 for name in ["a.png","x/b.png","missing.png","","dir.png","link.png",".."] {
  let before=draft
  do{try draft.appendShot(name,root:root,context:true,request:CaptureRequest(title:"Jiný",note:"n"));assertionFailure("accepted \(name)")}catch{assert(error is ShotRejected)}
  assert(draft.images==before.images && draft.contexts==before.contexts && draft.title==before.title && draft.imageNotes==before.imageNotes,name)
 }
 try draft.appendShot("b.png",root:root,context:false,request:CaptureRequest(title:"Jiný"))
 assert(draft.images==["a.png","b.png"] && draft.contexts==["a.png":"a.png.context.json"] && draft.title=="Nový")
 print("PASS: Draft.appendShot is the one place a capture enters a draft: rejects duplicates, slashes, directories, symlinks and missing files, adds context and Shortcuts texts")
}
