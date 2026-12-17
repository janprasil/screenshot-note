import AppKit

@testable import ScreenshotNoteKit

/// Default session title: order folder → global → "Screenshot", an empty title for AI and sync with the server.
@MainActor func defaultTitleTests() async throws {
  let saved = UserDefaults.standard.string(forKey: DefaultTitle.key)
  let pending = UserDefaults.standard.dictionary(forKey: CloudFolders.pendingDefaultTitleKey)
  defer {
    if let saved {
      UserDefaults.standard.set(saved, forKey: DefaultTitle.key)
    } else {
      UserDefaults.standard.removeObject(forKey: DefaultTitle.key)
    }
    if let pending {
      UserDefaults.standard.set(pending, forKey: CloudFolders.pendingDefaultTitleKey)
    } else {
      UserDefaults.standard.removeObject(forKey: CloudFolders.pendingDefaultTitleKey)
    }
  }
  DefaultTitle.global = nil
  var plain = Topic(id: "t", name: "Místní", detail: "", folder: "/tmp", combined: false, combinedFile: "All.md")
  var ai = plain
  ai.aiTitle = true
  // The same rules as on the server.
  assert(
    validDefaultTitle("Bug") && !validDefaultTitle(" Bug") && !validDefaultTitle("") && !validDefaultTitle("a\nb")
      && !validDefaultTitle(String(repeating: "x", count: 101)) && validDefaultTitle("Tým 👩\u{200D}💻"))
  assert(DefaultTitle.resolve(plain) == builtInSessionTitle)
  DefaultTitle.global = "Globální"
  assert(DefaultTitle.resolve(plain) == "Globální" && DefaultTitle.resolve(nil) == "Globální")
  plain.defaultTitle = "Složka"
  assert(DefaultTitle.resolve(plain) == "Složka")
  DefaultTitle.global = "  neplatný"
  assert(DefaultTitle.global == "Globální")
  // To the cloud: the entered title; empty only for a new session in an AI folder, otherwise the default.
  assert(DefaultTitle.cloudTitle(" Můj\n", topic: ai, allowAI: true) == "Můj")
  assert(DefaultTitle.cloudTitle(nil, topic: ai, allowAI: true) == "")
  assert(DefaultTitle.cloudTitle("", topic: ai, allowAI: false) == "Globální")
  assert(DefaultTitle.cloudTitle("", topic: plain, allowAI: true) == "Složka")
  // Editing a session in an AI folder does not overwrite an empty title with "Screenshot".
  var draft = Draft(images: [], comment: "Text", title: "")
  draft.topic = ai
  assert(CloudLibrary.editFields(draft).title == "")
  draft.topic = plain
  assert(CloudLibrary.editFields(draft).title == "Složka")
  // A downloaded session without a title: both the file and the heading get the folder's default title.
  let created = ISO8601DateFormatter().date(from: "2026-11-23T10:00:00Z")!
  assert(
    readableSessionName("", created: created, fallback: "Složka").hasSuffix(" Složka")
      && readableSessionName("", created: created).hasSuffix(" Globální"))
  assert(
    readableSessionName("", created: created, fallback: "Bug/Issue").hasSuffix(" Bug_Issue")
      && !readableSessionName("", created: created, fallback: String(repeating: "é", count: 100)).contains("/")
      && readableSessionName("", created: created, fallback: String(repeating: "é", count: 100)).utf8.count <= 131)
  let note = RemoteNote(
    id: UUID(), title: "", comment: "Text", template: "# {title}\n\n{screenshots}\n\n{text}\n", captions: [], images: []
  )
  assert(
    cloudSessionBody(note, images: [], fallbackTitle: "Složka").hasPrefix("# Složka")
      && cloudSessionBody(note, images: []).hasPrefix("# Globální"))

  // Server: the folder's default title in the listing, PUT only for admins, the global value via /account/default-title.
  let root = fm.temporaryDirectory.appendingPathComponent("sn-default-title-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let c = cloudFixtureConnection()
  let owner = c.ownerID!
  let personal = UUID()
  let teamFolder = UUID()
  let team = UUID()
  var folderTitle: Any = NSNull()
  var account: Any = "Účet"
  var sent: [(String, String, [String: Any])] = []
  func folder(_ id: UUID, _ name: String, owner: UUID? = nil) -> [String: Any] {
    var value: [String: Any] = [
      "id": id.uuidString, "name": name, "revision": "1", "description": "", "combined": false,
      "combined_file": "All.md", "markdown_template": NSNull(), "combined_template": NSNull(),
      "default_title": id == personal ? folderTitle : NSNull(),
    ]
    if let owner {
      value["owner_id"] = owner.uuidString
      value["owner_kind"] = "team"
      value["owner_name"] = "Tým"
      value["role"] = "member"
    }
    return value
  }
  let store = CloudFolders(
    file: root.appendingPathComponent("folders.json"), connection: { c }, localTopics: { [] },
    request: { _, path, _, _ in
      if path == "/api/v1/me" {
        return try cloudFixtureMe(
          owner, teams: [["id": team.uuidString, "kind": "team", "name": "Tým", "role": "member"]])
      }
      if path == "/api/v1/folders" {
        return try JSONSerialization.data(withJSONObject: [
          "data": [folder(personal, "Osobní"), folder(teamFolder, "Týmová", owner: team)]
        ])
      }
      if path == "/api/v1/account/default-title" {
        return try JSONSerialization.data(withJSONObject: ["data": ["folder_id": NSNull(), "default_title": account]])
      }
      throw CloudFailure("404", status: 404, code: .notFound)
    },
    send: { _, path, method, _, body in
      let value = try JSONSerialization.jsonObject(with: body) as! [String: Any]
      sent.append((path, method, value))
      if path == "/api/v1/account/default-title" {
        account = value["default_title"] ?? NSNull()
        return try JSONSerialization.data(withJSONObject: ["data": ["folder_id": NSNull(), "default_title": account]])
      }
      folderTitle = value["default_title"] ?? NSNull()
      return try JSONSerialization.data(withJSONObject: [
        "data": ["folder_id": personal.uuidString.lowercased(), "default_title": folderTitle]
      ])
    }, pending: { _ in false })
  // Without a local change the server's global value applies.
  UserDefaults.standard.removeObject(forKey: CloudFolders.pendingDefaultTitleKey)
  await store.refresh(c)
  await store.syncDefaultTitle(c)
  assert(store.lastError == nil && DefaultTitle.global == "Účet" && sent.isEmpty)
  var topic = store.topics.first { $0.cloudFolderID == personal }!
  assert(topic.defaultTitle == nil)
  try await store.setDefaultTitle(topic, "Bug")
  assert(
    sent.count == 1 && sent[0].0 == "/api/v1/folders/" + personal.uuidString.lowercased() + "/default-title"
      && sent[0].1 == "PUT" && sent[0].2.count == 1 && sent[0].2["default_title"] as? String == "Bug")
  topic = store.topics.first { $0.cloudFolderID == personal }!
  assert(topic.defaultTitle == "Bug" && DefaultTitle.resolve(topic) == "Bug")
  // Reverting to inherited sends null.
  try await store.setDefaultTitle(topic, nil)
  assert(
    sent[1].2["default_title"] is NSNull && store.topics.first { $0.cloudFolderID == personal }!.defaultTitle == nil)
  // A team member does not change the folder's default title; nothing is sent.
  let member = store.topics.first { $0.cloudFolderID == teamFolder }!
  do {
    try await store.setDefaultTitle(member, "X")
    assertionFailure("Member changed default title")
  } catch let failure as CloudFailure { assert(failure.code == .roleForbidden) }
  assert(sent.count == 2)
  // A local change of the global title is sent to the server on sync.
  // A change for another account is not sent here and does not overwrite the server value.
  DefaultTitle.global = "Jiný"
  UserDefaults.standard.set(["https://other.invalid|x": "Jiný"], forKey: CloudFolders.pendingDefaultTitleKey)
  await store.syncDefaultTitle(c)
  assert(sent.count == 2 && CloudFolders.pendingDefaultTitle("https://other.invalid|x") == .some("Jiný"))
  // The account's pending value is sent even when another account changed the global value meanwhile.
  DefaultTitle.global = "Jiný účet"
  UserDefaults.standard.set(
    ["https://other.invalid|x": "Jiný", CloudFolders.accountKey(c): "Mac"], forKey: CloudFolders.pendingDefaultTitleKey)
  await store.syncDefaultTitle(c)
  assert(
    sent.last!.0 == "/api/v1/account/default-title" && sent.last!.2["default_title"] as? String == "Mac"
      && CloudFolders.pendingDefaultTitles == ["https://other.invalid|x": "Jiný"] && DefaultTitle.global == "Mac")
  print(
    "PASS: default title: folder → global → Screenshot, empty title only for AI folders, folder PUT for managers, account sync both ways"
  )
}

/// Upload: without a title in an AI folder an empty title goes and the Mac asks for an AI title right away; elsewhere the default title goes.
@MainActor func aiTitleUploadTests() async throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-ai-upload-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let saved = CloudTransport.shared.session
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [AcceptingUploadStub.self]
  let savedTransfer = CloudTransport.shared.transferSession
  CloudTransport.shared.session = URLSession(configuration: config)
  CloudTransport.shared.transferSession = CloudTransport.shared.session
  defer {
    CloudTransport.shared.session = saved
    CloudTransport.shared.transferSession = savedTransfer
  }
  let previousGlobal = UserDefaults.standard.string(forKey: DefaultTitle.key)
  defer {
    if let previousGlobal {
      UserDefaults.standard.set(previousGlobal, forKey: DefaultTitle.key)
    } else {
      UserDefaults.standard.removeObject(forKey: DefaultTitle.key)
    }
  }
  DefaultTitle.global = nil
  AcceptingUploadStub.manifests = []
  AcceptingUploadStub.aiTitleCalls = []
  let c = cloudFixtureConnection()
  AcceptingUploadStub.owner = c.ownerID!
  let vault = CloudMemoryVault()
  vault.value = c
  let library = CloudLibrary(
    queue: root.appendingPathComponent("outbox"), vault: vault, endpoint: CloudEndpoint(c.endpoint)!)
  var topic = Topic(id: "cloud", name: "AI", detail: "", folder: "", combined: false, combinedFile: "All.md")
  topic.cloudFolderID = UUID()
  topic.cloudOwnerID = c.ownerID
  topic.cloudOrigin = c.endpoint
  topic.aiTitle = true
  var plain = topic
  plain.aiTitle = nil
  plain.defaultTitle = "Bug"
  let draftRoot = root.appendingPathComponent("draft")
  try fm.createDirectory(at: draftRoot, withIntermediateDirectories: true)
  try cloudFixturePNG().write(to: draftRoot.appendingPathComponent("a.png"))
  var draft = Draft(images: ["a.png"], comment: "Text", title: "")
  draft.topic = topic
  let ai = try library.enqueue(draft, root: draftRoot, folders: [topic])
  draft.topic = plain
  let named = try library.enqueue(draft, root: draftRoot, folders: [plain])
  await library.sync()
  let titles = Dictionary(uniqueKeysWithValues: AcceptingUploadStub.manifests.map { ($0.0, $0.1["title"] as? String) })
  assert(
    titles[ai] == .some("") && titles[named] == .some("Bug") && AcceptingUploadStub.aiTitleCalls == [ai]
      && library.pendingCount == 0)
  print("PASS: AI title upload: empty title and immediate /ai-title only for AI folders, default title elsewhere")
}
