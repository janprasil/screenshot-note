import AppKit
@testable import ScreenshotNoteKit

/// Otevřít v: trezor Obsidianu podle cesty, porovnání názvů relací a název s časem.
@MainActor func openInTests() throws {
 let vaults=[(id:"a",path:"/Users/x/Notes"),(id:"b",path:"/Users/x/Notes/Work"),(id:"c",path:"/Users/x/Other")]
 assert(OpenIn.obsidianVault(containing:URL(fileURLWithPath:"/Users/x/Notes/Work/Bugs"),vaults:vaults)?.id=="b")
 assert(OpenIn.obsidianVault(containing:URL(fileURLWithPath:"/Users/x/Notes"),vaults:vaults)?.id=="a")
 assert(OpenIn.obsidianVault(containing:URL(fileURLWithPath:"/Users/x/NotesOld"),vaults:vaults)==nil)
 // Odkaz: ID trezoru a cesta k souboru relativně k trezoru, lomítka a mezery zakódované.
 let link=OpenIn.obsidianURL(vault:(id:"a b",root:"/Users/x/Notes"),file:URL(fileURLWithPath:"/Users/x/Notes/Work/Chyba č.md"))?.absoluteString
 assert(link=="obsidian://open?vault=a%20b&file=Work%2FChyba%20%C4%8D.md")
 assert(OpenIn.obsidianURL(vault:(id:"a",root:"/Users/x/Notes"),file:nil)?.absoluteString=="obsidian://open?vault=a")
 assert(OpenIn.known.first?.bundleID==OpenIn.obsidian && OpenIn.known.last==OpenIn.finder && OpenIn.installed.last==OpenIn.finder)
 assert(sessionTitleKey("  Chyba Přihlášení ")==sessionTitleKey("chyba prihlaseni") && sessionTitleKey("   ").isEmpty)
 let stamped=timestampedSessionTitle("Bug",at:Date(timeIntervalSince1970:1_700_000_000))
 assert(stamped.hasPrefix("Bug · ") && stamped.count>"Bug · ".count && stamped != timestampedSessionTitle("Bug",at:Date(timeIntervalSince1970:1_700_000_060)))
 // Nová relace z vybrané: odejdou jen snímky převzaté z relace, pořízené v okně zůstanou (i shodné s relací).
 let root=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString);try fm.createDirectory(at:root,withIntermediateDirectories:true);defer{try? fm.removeItem(at:root)}
 for name in ["old.png","same.png","new.png"]{try Data(name.utf8).write(to:root.appendingPathComponent(name))}
 var target=PreviousSessionTarget(path:"/x/S.md",start:0,length:1,original:"",fingerprint:"f",imported:["old.png":"1.png","same.png":"2.png"]);target.matched=["same.png"]
 let composer=Composer(draft:Draft(images:["old.png","same.png","new.png"],comment:"",title:"Stará",previous:target),root:root)
 assert(composer.copiedFromSession==["old.png"])
 composer.startNewSessionWithFreshImages(title:"Nová",copies:composer.copiedFromSession)
 assert(composer.draft.previous==nil && composer.draft.images==["same.png","new.png"] && composer.draft.title=="Nová")
 assert(!fm.fileExists(atPath:root.appendingPathComponent("old.png").path) && fm.fileExists(atPath:root.appendingPathComponent("same.png").path))
 // Starý koncept bez pole `matched` se načte.
 let legacy=try JSONDecoder().decode(PreviousSessionTarget.self,from:Data(#"{"path":"/x.md","start":0,"length":1,"original":"","fingerprint":"f","imported":{"a.png":"1.png"}}"#.utf8))
 assert(legacy.matched==nil && legacy.imported==["a.png":"1.png"])
}
