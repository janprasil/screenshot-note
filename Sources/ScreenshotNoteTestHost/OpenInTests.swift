import AppKit
@testable import ScreenshotNoteKit

/// Otevřít v: trezor Obsidianu podle cesty, porovnání názvů relací a název s časem.
func openInTests() throws {
 let vaults=[(id:"a",path:"/Users/x/Notes"),(id:"b",path:"/Users/x/Notes/Work"),(id:"c",path:"/Users/x/Other")]
 assert(OpenIn.obsidianVault(containing:URL(fileURLWithPath:"/Users/x/Notes/Work/Bugs"),vaults:vaults)=="b")
 assert(OpenIn.obsidianVault(containing:URL(fileURLWithPath:"/Users/x/Notes"),vaults:vaults)=="a")
 assert(OpenIn.obsidianVault(containing:URL(fileURLWithPath:"/Users/x/NotesOld"),vaults:vaults)==nil)
 assert(OpenIn.known.first?.bundleID==OpenIn.obsidian && OpenIn.known.last==OpenIn.finder && OpenIn.installed.last==OpenIn.finder)
 assert(sessionTitleKey("  Chyba Přihlášení ")==sessionTitleKey("chyba prihlaseni") && sessionTitleKey("   ").isEmpty)
 let stamped=timestampedSessionTitle("Bug",at:Date(timeIntervalSince1970:1_700_000_000))
 assert(stamped.hasPrefix("Bug · ") && stamped.count>"Bug · ".count && stamped != timestampedSessionTitle("Bug",at:Date(timeIntervalSince1970:1_700_000_060)))
}
