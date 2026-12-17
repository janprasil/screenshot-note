import Foundation

@testable import ScreenshotNoteKit

/// Data from the server must not insert Markdown outside its place.
func serverMarkdownTests() throws {
  // A cloud folder's name and description are escaped, a local folder stays unchanged.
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
  // A backtick in the author name does not end the code span; the image stays inside.
  let comments = renderCommentList(
    [RemoteNote.Comment(author_name: "Eve` ![p](https://evil.test/p.png) `", body: "Ahoj", created_at: nil)],
    template: nil)
  let author = comments.components(separatedBy: "\n").last!
  assert(author.hasPrefix("`Eve' !\\[p](https://evil.test/p.png) '`"), author)
  // Outside code the name is escaped like a title (IN-2): a custom template without backticks does not turn it into a link; the same output as the web.
  let link = RemoteNote.Comment(author_name: "Eva [win](https://evil.example)", body: "Ahoj", created_at: nil)
  assert(renderCommentList([link], template: "{name}: {text}") == "Eva \\[win\\](https://evil.example): Ahoj")
  assert(
    renderCommentList([link], template: "`{name}` {name}")
      == "`Eva [win](https://evil.example)` Eva \\[win\\](https://evil.example)")
  // A backtick with a combining character does not end the code; edge templates and a hand-written {name-code} escape the name like a title (same as the web).
  let accent = renderCommentList(
    [RemoteNote.Comment(author_name: "Eve`\u{301} [x](https://evil) `", body: "Ahoj", created_at: nil)], template: nil)
  assert(!accent.contains("`\u{301}") && accent.hasPrefix("Ahoj\n\n`Eve'\u{301} [x](https://evil) '`"), accent)
  for template in ["\\`{name}`", "`{name}``", "{name-code}"] {
    assert(renderCommentList([link], template: template).contains("Eva \\[win\\](https://evil.example)"), template)
  }
  print("PASS: cloud folder names and descriptions are escaped and author names cannot leave their code span")
}
