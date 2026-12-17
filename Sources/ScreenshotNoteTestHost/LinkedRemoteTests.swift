import Foundation

@testable import ScreenshotNoteKit

/// A web link to a session in a folder without a local directory: the folder from the server, a temporary copy based on the server,
/// after mapping a directory the folder is "synced", and an unknown folder stays unknown.
@MainActor func linkedRemoteTests() async throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-linked-remote-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let c = cloudFixtureConnection()
  let owner = c.ownerID!
  let folderID = UUID()
  let otherFolder = UUID()
  let session = UUID()
  let foreign = UUID()
  let png = cloudFixturePNG(0.3)
  let second = cloudFixturePNG(0.7)
  let path = "/api/v1/sessions/" + session.uuidString.lowercased()
  func detail(_ id: UUID, folder: UUID, author: UUID?) -> [String: Any] {
    let base = "/api/v1/sessions/" + id.uuidString.lowercased()
    return [
      "id": id.uuidString, "title": "Fakturace !\\[x]", "comment": "Text !\\[y]", "template": defaultMarkdownTemplate,
      "captions": ["První !\\[z]", ""], "revision": 7, "folder_id": folder.uuidString,
      "author": author.map { ["id": $0.uuidString, "name": "A"] } ?? NSNull(), "updated_at": "t1",
      "created_at": "2026-01-01T10:00:00Z",
      "images": [["index": 1, "path": base + "/images/1"], ["index": 2, "path": base + "/images/2"]],
    ]
  }
  let store = CloudFolders(
    file: root.appendingPathComponent("folders.json"), connection: { c }, localTopics: { [] },
    request: { _, requested, _, _ in
      if requested == "/api/v1/me" { return try cloudFixtureMe(owner) }
      if requested == "/api/v1/folders" {
        return try JSONSerialization.data(withJSONObject: [
          "data": [
            ["id": folderID.uuidString, "name": "Web", "revision": "1", "combined": false, "combined_file": "All.md"]
          ]
        ])
      }
      if requested.hasSuffix("/images/1") { return png }
      if requested.hasSuffix("/images/2") { return second }
      if requested == path {
        return try JSONSerialization.data(withJSONObject: ["data": detail(session, folder: folderID, author: owner)])
      }
      if requested.contains(foreign.uuidString.lowercased()) {
        return try JSONSerialization.data(withJSONObject: ["data": detail(foreign, folder: otherFolder, author: nil)])
      }
      if requested.contains("?") {
        return try JSONSerialization.data(withJSONObject: ["data": [], "pagination": ["has_more": false]])
      }
      throw CloudFailure("missing", status: 404)
    }, send: { _, _, _, _, _ in throw CloudFailure.invalid }, storedLocal: { [] }, saveLocal: { _ in })
  store.activate(c)
  await store.refresh(c)
  guard case .unmapped(let topic, let title) = try await store.linkedFolder(of: session) else {
    throw CloudFailure("linked folder of an unmapped bucket")
  }
  assert(topic.cloudFolderID == folderID, "folder id")
  assert(topic.folder.isEmpty, "unmapped folder")
  // The API returns raw text (the web escapes nothing): a literal !\[ stays.
  assert(title == "Fakturace !\\[x]", "title \(title)")
  // A folder the app does not know is not offered.
  guard case .unknown = try await store.linkedFolder(of: foreign) else { throw CloudFailure("unknown folder") }
  let temp = root.appendingPathComponent("temp")
  try fm.createDirectory(at: temp, withIntermediateDirectories: true)
  let draft = try await store.temporaryCopy(session, topic: topic, root: temp, queuedEdit: { _ in nil })
  assert(
    draft.images.count == 2 && draft.title == "Fakturace !\\[x]" && draft.comment == "Text !\\[y]"
      && draft.imageNotes?[draft.images[0]] == "První !\\[z]" && draft.imageNotes?[draft.images[1]] == nil)
  let firstBytes = try Data(contentsOf: temp.appendingPathComponent(draft.images[0]))
  assert(firstBytes == png, "server bytes are kept for the append base")
  assert(
    draft.remote?.shas == [sessionFingerprint(png), sessionFingerprint(second)] && draft.remote?.revision == "7"
      && draft.remote?.mayChange == true)
  assert(
    draft.remote?.original
      == CloudLibrary.CloudEdit.Fields(
        title: "Fakturace !\\[x]", comment: "Text !\\[y]", captions: ["První !\\[z]", ""]))
  assert(draft.previous?.session == session.uuidString.lowercased())
  // A draft from the temporary folder survives saving to disk and crash recovery: it has no local file but is not "gone".
  try stage(draft, root: temp)
  let restored = try readDraft(temp)
  assert(restored.remote == draft.remote)
  guard case .current = resolveDraftTarget(restored, folders: store) else {
    throw CloudFailure("temporary draft resolved as stale")
  }
  // Saving as a new session (gone target) also forgets the server base.
  let detached = try applyStaleChoice(restored, keep: true, root: temp)
  assert(detached.remote == nil && detached.previous == nil)
  // A pending text edit from the queue takes precedence over the server version.
  let queued = CloudLibrary.CloudEdit.Fields(title: "Nový", comment: "Upraveno", captions: ["A", "B"])
  let edited = try await store.temporaryCopy(
    session, topic: topic, root: temp, queuedEdit: { $0 == session ? queued : nil })
  assert(
    edited.title == "Nový" && edited.comment == "Upraveno" && edited.cloudBase == queued
      && edited.imageNotes?[edited.images[1]] == "B")
  // After mapping a directory the folder is synced and the link waits for the session download.
  try store.setFolder(topic, path: root.appendingPathComponent("Web").path)
  guard case .synced = try await store.linkedFolder(of: session) else { throw CloudFailure("mapped folder") }
  print("PASS: web link to an unsynced bucket finds the folder and opens a temporary copy with the server base")
}
