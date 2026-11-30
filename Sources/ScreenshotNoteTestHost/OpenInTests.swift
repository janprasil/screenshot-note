import AppKit
@testable import ScreenshotNoteKit

/// Otevřít v: trezor Obsidianu podle cesty, porovnání názvů relací a název s časem.
func openInTests() throws {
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
}
