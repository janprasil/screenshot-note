import AppKit

@testable import ScreenshotNoteKit

/// Stažení po uložení: požadavek během průchodu se zopakuje jen pro svou složku a relace se stahují od nejstarší.
@MainActor func refreshQueueTests() async throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-refresh-queue-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let c = cloudFixtureConnection()
  let folderA = UUID()
  let folderB = UUID()
  let older = UUID()
  let newer = UUID()
  let png = cloudFixturePNG()
  // Obě relace ve stejné sekundě; pořadí rozhodují zlomky.
  let created = [older: "2026-03-04T10:00:00.100Z", newer: "2026-03-04T10:00:00.900Z"]
  var lists: [UUID] = []
  var details: [UUID] = []
  var holder: CloudFolders?
  var nested = false
  var failB = false
  var clock = Date()
  func note(_ id: UUID) -> [String: Any] {
    [
      "id": id.uuidString, "title": id == older ? "Starší" : "Novější", "comment": "",
      "template": defaultMarkdownTemplate, "captions": ["Popisek"], "updated_at": "t1", "created_at": created[id]!,
      "trashed_at": NSNull(),
      "images": [["index": 1, "path": "/api/v1/sessions/" + id.uuidString.lowercased() + "/images/1"]],
    ]
  }
  let store = CloudFolders(
    file: root.appendingPathComponent("folders.json"), connection: { c }, localTopics: { [] },
    request: { _, path, _, _ in
      if path == "/api/v1/me" { return try cloudFixtureMe(c.ownerID!) }
      if path.contains("/images/") { return png }
      let data: Any
      if path == "/api/v1/folders" {
        data = [
          "data": [folderA, folderB].map {
            [
              "id": $0.uuidString, "name": $0 == folderA ? "A" : "B", "revision": "1", "description": "",
              "combined": false, "combined_file": "All.md", "markdown_template": NSNull(),
              "combined_template": NSNull(),
            ]
          }
        ]
      } else if path.contains("?") {
        let folder = path.contains(folderA.uuidString.lowercased()) ? folderA : folderB
        if !path.contains("state=trashed") { lists.append(folder) }
        if failB, folder == folderB { throw CloudFailure("down", status: 503, retryAfter: 120) }
        // Uložení snímku během průchodu: požadavek na složku B se nesmí ztratit.
        if nested, folder == folderA {
          nested = false
          await holder!.refresh(c, folders: [folderB])
        }
        // Server vrací nejnovější relaci první.
        let items =
          folder == folderB && !path.contains("state=trashed")
          ? [newer, older].map {
            [
              "id": $0.uuidString, "deleting": false, "updated_at": "t1", "created_at": created[$0]!,
              "trashed_at": NSNull(),
            ] as [String: Any]
          } : []
        data = ["data": items, "pagination": ["has_more": false]]
      } else {
        let id = path.contains(older.uuidString.lowercased()) ? older : newer
        details.append(id)
        data = ["data": note(id)]
      }
      return try JSONSerialization.data(withJSONObject: data)
    }, send: { _, _, _, _, _ in Data() }, now: { clock })
  holder = store
  await store.refresh(c)
  assert(store.lastError == nil && store.topics.count == 2)
  for topic in store.topics {
    try store.setFolder(topic, path: root.appendingPathComponent(topic.cloudFolderID == folderA ? "a" : "b").path)
  }
  lists = []
  details = []
  nested = true
  await store.refresh(c)
  // První průchod prošel obě složky, opakování jen složku B; detail relací šel od nejstarší.
  assert(
    store.lastError == nil && lists.first == folderA && lists.filter { $0 == folderA }.count == 1
      && lists.filter { $0 == folderB }.count == 2)
  assert(details == [older, newer])
  lists = []
  await store.refresh(c, folders: [folderB])
  assert(lists == [folderB])
  // 503 s Retry-After u složky B: B čeká na svůj odstup, složka A se stahuje dál.
  failB = true
  lists = []
  await store.refresh(c, folders: [folderB])
  assert(lists == [folderB] && store.lastError != nil)
  lists = []
  await store.refresh(c, folders: [folderB])
  assert(lists.isEmpty)
  lists = []
  await store.refresh(c, folders: [folderA])
  assert(lists == [folderA])
  // Plný průchod během čekání složku B přeskočí, ale chybu nesmaže.
  lists = []
  await store.refresh(c)
  assert(!lists.contains(folderB) && store.lastError != nil)
  failB = false
  clock = clock.addingTimeInterval(121)
  lists = []
  await store.refresh(c)
  assert(lists.filter { $0 == folderB }.count == 1 && store.lastError == nil)
  print(
    "PASS: refresh requested during a running pass reruns for its folder only; sessions download oldest first (sub-second); a failing folder waits for its Retry-After"
  )
}
