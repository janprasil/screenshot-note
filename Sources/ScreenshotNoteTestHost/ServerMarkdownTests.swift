import Foundation

@testable import ScreenshotNoteKit

/// Data ze serveru nesmí vložit Markdown mimo své místo.
func serverMarkdownTests() throws {
  // Název a popis cloudové složky se escapují, lokální složka zůstává beze změny.
  var cloud = Topic(
    id: "cloud:x", name: "A ![x](https://evil.test/p.png)", detail: "---", folder: "", combined: true,
    combinedFile: "Note.md")
  cloud.cloudFolderID = UUID()
  let (name, detail) = combinedFolderText(cloud)
  let header = combinedTemplateParts(defaultCombinedTemplate, folderName: name, folderDescription: detail).0
  assert(header.contains("!\\[x]") && header.contains("\\---") && !header.contains("![x]"), header)
  var local = cloud
  local.cloudFolderID = nil
  assert(combinedFolderText(local) == (cloud.name, cloud.detail))
  // Zpětný apostrof ve jménu autora neukončí code span, obrázek zůstane uvnitř.
  let comments = renderCommentList(
    [RemoteNote.Comment(author_name: "Eve` ![p](https://evil.test/p.png) `", body: "Ahoj", created_at: nil)],
    template: nil)
  let author = comments.components(separatedBy: "\n").last!
  assert(author.hasPrefix("`Eve' !\\[p](https://evil.test/p.png) '`"), author)
  // Mimo kód se jméno escapuje jako název (IN-2): vlastní šablona bez backticků z něj odkaz neudělá; stejný výstup jako web.
  let link = RemoteNote.Comment(author_name: "Eva [win](https://evil.example)", body: "Ahoj", created_at: nil)
  assert(renderCommentList([link], template: "{name}: {text}") == "Eva \\[win\\](https://evil.example): Ahoj")
  assert(
    renderCommentList([link], template: "`{name}` {name}")
      == "`Eva [win](https://evil.example)` Eva \\[win\\](https://evil.example)")
  // Backtick s kombinujícím znakem kód neukončí; okrajové šablony a ručně psané {name-code} jméno escapují jako název (stejně jako web).
  let accent = renderCommentList(
    [RemoteNote.Comment(author_name: "Eve`\u{301} [x](https://evil) `", body: "Ahoj", created_at: nil)], template: nil)
  assert(!accent.contains("`\u{301}") && accent.hasPrefix("Ahoj\n\n`Eve'\u{301} [x](https://evil) '`"), accent)
  for template in ["\\`{name}`", "`{name}``", "{name-code}"] {
    assert(renderCommentList([link], template: template).contains("Eva \\[win\\](https://evil.example)"), template)
  }
  print("PASS: cloud folder names and descriptions are escaped and author names cannot leave their code span")
}
