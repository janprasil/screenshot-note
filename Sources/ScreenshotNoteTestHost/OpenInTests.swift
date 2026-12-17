import AppKit

@testable import ScreenshotNoteKit

/// Open in: Obsidian vault by path, comparing session titles and a title with a time.
@MainActor func openInTests() throws {
  let vaults = [
    (id: "a", path: "/Users/x/Notes"), (id: "b", path: "/Users/x/Notes/Work"), (id: "c", path: "/Users/x/Other"),
  ]
  assert(OpenIn.obsidianVault(containing: URL(fileURLWithPath: "/Users/x/Notes/Work/Bugs"), vaults: vaults)?.id == "b")
  assert(OpenIn.obsidianVault(containing: URL(fileURLWithPath: "/Users/x/Notes"), vaults: vaults)?.id == "a")
  assert(OpenIn.obsidianVault(containing: URL(fileURLWithPath: "/Users/x/NotesOld"), vaults: vaults) == nil)
  // Link: vault ID and file path relative to the vault, slashes and spaces encoded.
  let link = OpenIn.obsidianURL(
    vault: (id: "a b", root: "/Users/x/Notes"), file: URL(fileURLWithPath: "/Users/x/Notes/Work/Chyba č.md"))?
    .absoluteString
  assert(link == "obsidian://open?vault=a%20b&file=Work%2FChyba%20%C4%8D.md")
  assert(
    OpenIn.obsidianURL(vault: (id: "a", root: "/Users/x/Notes"), file: nil)?.absoluteString == "obsidian://open?vault=a"
  )
  // AI: an empty conversation in the folder; the path encoded including slashes, in single quotes in the Terminal script.
  let aiFolder = URL(fileURLWithPath: "/Users/x/Poznámky/It's")
  assert(
    OpenIn.aiURL(aiFolder, kind: .claudeDesktop)?.absoluteString
      == "claude://code/new?folder=%2FUsers%2Fx%2FPozn%C3%A1mky%2FIt%27s")
  assert(
    OpenIn.aiURL(aiFolder, kind: .codexDesktop)?.absoluteString
      == "codex://new?path=%2FUsers%2Fx%2FPozn%C3%A1mky%2FIt%27s")
  assert(OpenIn.aiURL(aiFolder, kind: .codexCLI) == nil)
  assert(
    OpenIn.terminalScript(aiFolder, command: "codex")
      == "#!/bin/zsh -l\ncd -- '/Users/x/Poznámky/It'\\''s' && exec codex\n")
  assert(OpenIn.ai.allSatisfy { $0.isAI } && !OpenIn.known.contains { $0.isAI })
  assert(
    OpenIn.known.first?.bundleID == OpenIn.obsidian && OpenIn.known.last == OpenIn.finder
      && OpenIn.installed.last == OpenIn.finder)
  assert(
    sessionTitleKey("  Chyba Přihlášení ") == sessionTitleKey("chyba prihlaseni") && sessionTitleKey("   ").isEmpty)
  let stamped = timestampedSessionTitle("Bug", at: Date(timeIntervalSince1970: 1_700_000_000))
  assert(
    stamped.hasPrefix("Bug · ") && stamped.count > "Bug · ".count
      && stamped != timestampedSessionTitle("Bug", at: Date(timeIntervalSince1970: 1_700_000_060)))
  // New session from the selected one: screenshots taken over from the session leave (by origin), those taken in the window stay even with the same content.
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  for name in ["old.png", "same.png", "new.png"] {
    try Data((name == "same.png" ? "old.png" : name).utf8).write(to: root.appendingPathComponent(name))
  }
  let target = PreviousSessionTarget(
    path: "/x/S.md", start: 0, length: 1, original: "", fingerprint: "f", imported: ["old.png": "1.png"])
  var draft = Draft(images: ["old.png", "same.png", "new.png"], comment: "", title: "Stará", previous: target)
  draft.origins = ["old.png": "/x/assets/1.png"]
  let composer = Composer(draft: draft, root: root)
  assert(composer.copiedFromSession == ["old.png"])
  composer.startNewSessionWithFreshImages(title: "Nová", copies: composer.copiedFromSession)
  assert(
    composer.draft.previous == nil && composer.draft.images == ["same.png", "new.png"] && composer.draft.title == "Nová"
      && composer.draft.origins == [:])
  assert(
    !fm.fileExists(atPath: root.appendingPathComponent("old.png").path)
      && fm.fileExists(atPath: root.appendingPathComponent("same.png").path))
  // An older draft without an origin map: the origin comes from the selected session's taken-over screenshots.
  let legacy = Draft(
    images: ["a.png", "b.png"], comment: "",
    previous: PreviousSessionTarget(
      path: "/x/S.md", start: 0, length: 1, original: "", fingerprint: "f", imported: ["a.png": "1.png"]))
  assert(legacy.origins == nil && legacy.imageOrigins == ["a.png": "/x/assets/1.png"])
  let decoded = try JSONDecoder().decode(Draft.self, from: Data(#"{"images":["a.png"],"comment":""}"#.utf8))
  assert(decoded.origins == nil && decoded.imageOrigins == [:])
}
