import AppKit

@testable import ScreenshotNoteKit

/// Folder AI title: read and write via /ai-title, saved state, older server and team roles.
@MainActor func aiTitleFolderTests() async throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-ai-title-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let c = cloudFixtureConnection()
  let owner = c.ownerID!
  let personal = UUID()
  let teamFolder = UUID()
  let team = UUID()
  var serverEnabled = false
  var legacy = true
  var plan = true
  var putStatus: CloudFailure? = nil
  // Library limit fields from a newer server override the default response.
  var limits: [String: Any] = [:]
  var sent: [(String, String, Data)] = []
  let file = root.appendingPathComponent("folders.json")
  func folder(_ id: UUID, _ name: String, owner: UUID? = nil, role: String? = nil) -> [String: Any] {
    var value: [String: Any] = [
      "id": id.uuidString, "name": name, "revision": "1", "description": "", "combined": false,
      "combined_file": "All.md", "markdown_template": NSNull(), "combined_template": NSNull(),
    ]
    if let owner {
      value["owner_id"] = owner.uuidString
      value["owner_kind"] = "team"
      value["owner_name"] = "Tým"
      value["role"] = role ?? "member"
    }
    if !legacy { value["ai_title"] = id == personal ? serverEnabled : false }
    return value
  }
  func setting() -> Data {
    try! JSONSerialization.data(withJSONObject: [
      "data": [
        "folder_id": personal.uuidString.lowercased(), "enabled": serverEnabled, "can_change": true, "plan": plan,
        "used": 7, "limit": 1000,
      ].merging(limits) { $1 }
    ])
  }
  let store = CloudFolders(
    file: file, connection: { c }, localTopics: { [] },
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
      if path.hasSuffix("/ai-title") {
        if legacy { throw CloudFailure("404", status: 404) }
        return setting()
      }
      throw CloudFailure("404", status: 404, code: .notFound)
    },
    send: { _, path, method, _, body in
      sent.append((path, method, body))
      if path.hasSuffix("/ai-title") {
        if let putStatus { throw putStatus }
        let value = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        serverEnabled = value["enabled"] as! Bool
        return setting()
      }
      // Saving folder settings returns the shape without ai_title.
      var value = folder(personal, "Přejmenovaná")
      value["revision"] = "2"
      value.removeValue(forKey: "ai_title")
      return try JSONSerialization.data(withJSONObject: ["data": value])
    }, pending: { _ in false })
  // An older server does not know the field: no setting, and reading reports an unsupported server.
  await store.refresh(c)
  assert(store.lastError == nil)
  let old = store.topics.first { $0.cloudFolderID == personal }!
  assert(old.aiTitle == nil)
  do {
    _ = try await store.aiTitle(old)
    assertionFailure("Legacy server accepted")
  } catch let failure as CloudFailure {
    assert(failure.status == 404 && failure.message == L("cloud.folders.serverNotSupportAi"))
  }
  // New server: off by default; turning it on also sends the confirmed text version and is saved.
  legacy = false
  await store.refresh(c)
  var topic = store.topics.first { $0.cloudFolderID == personal }!
  assert(topic.aiTitle == false)
  let read = try await store.aiTitle(topic)
  assert(
    read == CloudFolders.AITitleSetting(enabled: false, can_change: true, plan: true, used: 7, limit: 1000)
      && sent.isEmpty)
  let on = try await store.aiTitle(topic, enable: true)
  let body = try JSONSerialization.jsonObject(with: sent[0].2) as! [String: Any]
  assert(
    on.enabled && sent[0].0 == "/api/v1/folders/" + personal.uuidString.lowercased() + "/ai-title" && sent[0].1 == "PUT"
      && body.count == 2 && body["enabled"] as? Bool == true && body["notice"] as? String == "google-cloud-eu-3")
  assert(store.topics.first { $0.cloudFolderID == personal }!.aiTitle == true)
  let reloaded = CloudFolders(file: file, connection: { c }, localTopics: { [] })
  reloaded.activate(c)
  assert(reloaded.topics.first { $0.cloudFolderID == personal }!.aiTitle == true)
  // Saving the other settings does not overwrite the state, even when the response lacks it.
  topic = store.topics.first { $0.cloudFolderID == personal }!
  topic.name = "Přejmenovaná"
  let saved = try await store.update(topic)
  assert(saved.aiTitle == true)
  // Server errors: without a plan a clear message, and the state does not change.
  putStatus = CloudFailure("402", status: 402, code: .planRequired)
  do {
    _ = try await store.aiTitle(saved, enable: false)
    assertionFailure("Plan error ignored")
  } catch let failure as CloudFailure {
    assert(
      failure.code == .planRequired
        && failure.message == L("cloud.folders.aiSessionTitlesNeed"))
  }
  assert(store.topics.first { $0.cloudFolderID == personal }!.aiTitle == true)
  for code in [CloudErrorCode.aiDisabled, .aiNoticeOutdated] {
    putStatus = CloudFailure("409", status: 409, code: code)
    do {
      _ = try await store.aiTitle(saved, enable: true)
      assertionFailure("\(code) ignored")
    } catch let failure as CloudFailure { assert(failure.code == code && failure.message != "409") }
  }
  // Turning it off does not send the text version.
  putStatus = nil
  _ = try await store.aiTitle(saved, enable: false)
  let off = try JSONSerialization.jsonObject(with: sent.last!.2) as! [String: Any]
  assert(off.count == 1 && off["enabled"] as? Bool == false)
  // A team member reads the setting but cannot change it; no request is sent at all.
  putStatus = nil
  let count = sent.count
  let member = store.topics.first { $0.cloudFolderID == teamFolder }!
  assert(member.aiTitle == false && !member.canManageCloudFolder)
  do {
    _ = try await store.aiTitle(member, enable: true)
    assertionFailure("Member changed AI title")
  } catch let failure as CloudFailure { assert(failure.code == .roleForbidden) }
  assert(sent.count == count)
  // Library without AI in its plan: the server reports limit 1 and used 1, the Mac accepts the response and shows the plan message.
  limits = [
    "plan": true, "used": 1, "limit": 1, "library_limit": 0, "remaining": 0, "scope": "team",
    "resets_at": "2027-01-01T00:00:00Z",
  ]
  let zero = try await store.aiTitle(member)
  assert(
    zero.library_limit == 0 && !zero.includedInPlan && zero.left == 0
      && TopicSettings.aiTitleQuota(zero) == L("folders.settings.titles.planDoesntIncludeAi"))
  print(
    "PASS: AI title folder setting round-trip: legacy server hidden, off by default, PUT {enabled,notice} persisted, kept on folder save, plan error, member cannot change"
  )
}

/// Decoding the AI title limit: older server without library fields, personal and team limit, zero limit.
@MainActor func aiTitleSettingDecodingTests() throws {
  func decode(_ json: String) throws -> CloudFolders.AITitleSetting {
    try JSONDecoder().decode(CloudFolders.AITitleSetting.self, from: Data(json.utf8))
  }
  let old = try decode(#"{"folder_id":"x","enabled":true,"can_change":true,"plan":true,"used":7,"limit":1000}"#)
  assert(old.library_limit == nil && old.remaining == nil && old.scope == nil && old.resetDate == nil)
  assert(old.libraryLimit == 1000 && old.left == 993 && old.includedInPlan && old.available == nil && !old.shared)
  assert(TopicSettings.aiTitleQuota(old) == LF("folders.settings.titles.aiTitlesLeftMonth", 993, 1000))
  let personal = try decode(
    #"{"enabled":false,"can_change":true,"plan":true,"used":20,"limit":300,"library_limit":300,"remaining":280,"scope":"personal","resets_at":"2027-01-01T00:00:00Z","available":true}"#
  )
  assert(
    personal.libraryLimit == 300 && personal.left == 280 && personal.includedInPlan && personal.available == true
      && !personal.shared)
  assert(personal.resetDate == Date(timeIntervalSince1970: 1_798_761_600))
  let personalText = TopicSettings.aiTitleQuota(personal)
  assert(
    personalText.hasPrefix(LF("folders.settings.titles.aiTitlesLeftMonth", 280, 300))
      && personalText.count > LF("folders.settings.titles.aiTitlesLeftMonth", 280, 300).count)
  let team = try decode(
    #"{"enabled":true,"can_change":false,"plan":true,"used":1200,"limit":3000,"library_limit":3000,"remaining":1800,"scope":"team","resets_at":"bad"}"#
  )
  assert(team.shared && team.left == 1800 && team.resetDate == nil)
  assert(
    TopicSettings.aiTitleQuota(team)
      == LF("folders.settings.titles.teamAiTitlesLeft", 1800, 3000))
  // Zero limit: the server sends limit 1 and used 1 for older Macs; without a plan a different message than with one.
  let zero = try decode(
    #"{"enabled":false,"can_change":true,"plan":false,"used":1,"limit":1,"library_limit":0,"remaining":0,"scope":"personal","resets_at":"2027-01-01T00:00:00Z"}"#
  )
  assert(zero.libraryLimit == 0 && zero.left == 0 && !zero.includedInPlan)
  assert(TopicSettings.aiTitleQuota(zero) == L("folders.settings.aiTitlesNeedActive"))
  let excluded = try decode(
    #"{"enabled":true,"can_change":true,"plan":true,"used":1,"limit":1,"library_limit":0,"remaining":0,"scope":"team"}"#
  )
  assert(TopicSettings.aiTitleQuota(excluded) == L("folders.settings.titles.planDoesntIncludeAi"))
  // AI disabled globally takes precedence over the limit.
  let disabled = try decode(
    #"{"enabled":false,"can_change":true,"plan":true,"used":0,"limit":100,"library_limit":100,"remaining":100,"scope":"personal","available":false}"#
  )
  assert(TopicSettings.aiTitleQuota(disabled) == L("common.aiSessionTitlesArent"))
  // Toggle: with a zero limit an off setting cannot be turned on, an on setting can be turned off, an unloaded setting behaves as before.
  let toggle = TopicSettings.aiTitleToggleEnabled
  assert(!toggle(true, false, true, false, zero) && toggle(true, false, true, true, zero))
  assert(
    toggle(true, false, true, false, nil) && !toggle(true, false, false, false, nil)
      && toggle(true, false, false, true, nil))
  assert(
    !toggle(true, false, true, false, disabled) && toggle(true, false, true, false, personal)
      && !toggle(false, false, true, false, personal) && !toggle(true, true, true, false, personal))
  print(
    "PASS: AI title library limit decoding: old payload, personal and team quota text, reset date, zero limit unavailable, toggle rule"
  )
}
