import AppKit

@testable import ScreenshotNoteKit

/// Two team members save a session with the same title at the same minute: both download into one folder,
/// separate files and images, nothing overwritten, and a second sync changes nothing.
@MainActor func cloudSameTitleTests() async throws {
  for combined in [false, true] {
    let root = fm.temporaryDirectory.appendingPathComponent("sn-same-title-" + UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let previousIndex = SessionIndex.shared
    SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
    defer { SessionIndex.shared = previousIndex }
    let c = cloudFixtureConnection()
    let folderID = UUID()
    let notes = [UUID(), UUID()]
    let pngs = [
      notes[0]: [cloudFixturePNG(0.1), cloudFixturePNG(0.2)], notes[1]: [cloudFixturePNG(0.7), cloudFixturePNG(0.9)],
    ]
    let created = "2026-03-04T10:00:00Z"
    let store = CloudFolders(
      file: root.appendingPathComponent("folders.json"), connection: { c }, localTopics: { [] },
      request: { _, path, _, _ in
        if path == "/api/v1/me" { return try cloudFixtureMe(c.ownerID!) }
        let id = notes.first { path.contains($0.uuidString.lowercased()) }
        if let id, let range = path.range(of: "/images/") { return pngs[id]![Int(path[range.upperBound...])! - 1] }
        let data: Any
        if path == "/api/v1/folders" {
          data = [
            "data": [
              [
                "id": folderID.uuidString, "name": "Tým", "revision": "1", "description": "",
                "combined": combined, "combined_file": "All.md", "markdown_template": NSNull(),
                "combined_template": "# {folderName}\n\n{sessions}\n",
              ]
            ]
          ]
        } else if path.contains("?") {
          let items: [[String: Any]] =
            path.contains("state=trashed")
            ? []
            : notes.map { ["id": $0.uuidString, "deleting": false, "updated_at": "t1", "trashed_at": NSNull()] }
          data = ["data": items, "pagination": ["has_more": false]]
        } else {
          let id = id!
          data = [
            "data": [
              "id": id.uuidString, "title": "Stejná", "comment": "Text " + id.uuidString,
              "template": defaultMarkdownTemplate, "captions": ["A", "B"], "updated_at": "t1", "created_at": created,
              "trashed_at": NSNull(),
              "images": (1...2).map {
                ["index": $0, "path": "/api/v1/sessions/" + id.uuidString.lowercased() + "/images/\($0)"]
              },
            ]
          ]
        }
        return try JSONSerialization.data(withJSONObject: data)
      },
      send: { _, _, _, _, _ in throw CloudFailure("unexpected write", status: 500) })
    await store.refresh(c)
    let target = root.appendingPathComponent("cloud")
    try store.setFolder(store.topics[0], path: target.path)
    await store.refresh(c)
    assert(store.lastError == nil)
    func snapshot() throws -> [String: Data] {
      var files: [String: Data] = [:]
      for case let url as URL in fm.enumerator(at: target, includingPropertiesForKeys: nil)!
      where !url.hasDirectoryPath && !url.path.contains("/.") {
        files[url.path] = try Data(contentsOf: url)
      }
      return files
    }
    let found = try previousSessions(for: store.topics[0])
    let byNote = Dictionary(
      uniqueKeysWithValues: found.map { (UUID(uuidString: $0.target.session ?? "")!, $0) })
    assert(byNote.count == 2 && Set(found.flatMap(\.images)).count == 4)
    for id in notes {
      let images = byNote[id]!.images
      assert(images.count == 2)
      for (i, name) in images.enumerated() {
        let file = target.appendingPathComponent("assets").appendingPathComponent(name)
        let bytes = try Data(contentsOf: file)
        assert(bytes == pngs[id]![i])
      }
    }
    if !combined { assert(Set(found.map(\.target.path)).count == 2) }
    let first = try snapshot()
    await store.refresh(c)
    let second = try snapshot()
    assert(store.lastError == nil && second == first)
  }
  print(
    "PASS: two cloud sessions with the same title and time download to separate files and images in both folder modes; a second sync changes nothing"
  )
}
