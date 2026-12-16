import AppKit

@testable import ScreenshotNoteKit

/// AI název složky: čtení a zápis přes /ai-title, uložený stav, starší server a role v týmu.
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
  // Pole limitu knihovny z novějšího serveru přepisují výchozí odpověď.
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
      // Uložení nastavení složky vrací tvar bez ai_title.
      var value = folder(personal, "Přejmenovaná")
      value["revision"] = "2"
      value.removeValue(forKey: "ai_title")
      return try JSONSerialization.data(withJSONObject: ["data": value])
    }, pending: { _ in false })
  // Starší server pole nezná: nastavení není a čtení hlásí nepodporovaný server.
  await store.refresh(c)
  assert(store.lastError == nil)
  let old = store.topics.first { $0.cloudFolderID == personal }!
  assert(old.aiTitle == nil)
  do {
    _ = try await store.aiTitle(old)
    assertionFailure("Legacy server accepted")
  } catch let failure as CloudFailure {
    assert(failure.status == 404 && failure.message == L("Server zatím AI názvy relací nepodporuje."))
  }
  // Nový server: výchozí vypnuto, zapnutí pošle i verzi potvrzeného textu a uloží se.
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
  // Uložení ostatních nastavení stav nepřepíše, i když ho odpověď nenese.
  topic = store.topics.first { $0.cloudFolderID == personal }!
  topic.name = "Přejmenovaná"
  let saved = try await store.update(topic)
  assert(saved.aiTitle == true)
  // Chyby serveru: bez tarifu srozumitelná hláška a stav se nezmění.
  putStatus = CloudFailure("402", status: 402, code: .planRequired)
  do {
    _ = try await store.aiTitle(saved, enable: false)
    assertionFailure("Plan error ignored")
  } catch let failure as CloudFailure {
    assert(
      failure.code == .planRequired
        && failure.message == L("AI názvy relací potřebují aktivní cloudový tarif nebo zkušební období."))
  }
  assert(store.topics.first { $0.cloudFolderID == personal }!.aiTitle == true)
  for code in [CloudErrorCode.aiDisabled, .aiNoticeOutdated] {
    putStatus = CloudFailure("409", status: 409, code: code)
    do {
      _ = try await store.aiTitle(saved, enable: true)
      assertionFailure("\(code) ignored")
    } catch let failure as CloudFailure { assert(failure.code == code && failure.message != "409") }
  }
  // Vypnutí verzi textu neposílá.
  putStatus = nil
  _ = try await store.aiTitle(saved, enable: false)
  let off = try JSONSerialization.jsonObject(with: sent.last!.2) as! [String: Any]
  assert(off.count == 1 && off["enabled"] as? Bool == false)
  // Člen týmu nastavení čte, ale nezmění; požadavek se vůbec nepošle.
  putStatus = nil
  let count = sent.count
  let member = store.topics.first { $0.cloudFolderID == teamFolder }!
  assert(member.aiTitle == false && !member.canManageCloudFolder)
  do {
    _ = try await store.aiTitle(member, enable: true)
    assertionFailure("Member changed AI title")
  } catch let failure as CloudFailure { assert(failure.code == .roleForbidden) }
  assert(sent.count == count)
  // Knihovna bez AI v tarifu: server hlásí limit 1 a used 1, Mac odpověď přijme a ukáže hlášku o tarifu.
  limits = [
    "plan": true, "used": 1, "limit": 1, "library_limit": 0, "remaining": 0, "scope": "team",
    "resets_at": "2027-01-01T00:00:00Z",
  ]
  let zero = try await store.aiTitle(member)
  assert(
    zero.library_limit == 0 && !zero.includedInPlan && zero.left == 0
      && TopicSettings.aiTitleQuota(zero) == L("Tarif AI názvy nezahrnuje."))
  print(
    "PASS: AI title folder setting round-trip: legacy server hidden, off by default, PUT {enabled,notice} persisted, kept on folder save, plan error, member cannot change"
  )
}

/// Dekódování limitu AI názvů: starší server bez polí knihovny, osobní a týmový limit, nulový limit.
@MainActor func aiTitleSettingDecodingTests() throws {
  func decode(_ json: String) throws -> CloudFolders.AITitleSetting {
    try JSONDecoder().decode(CloudFolders.AITitleSetting.self, from: Data(json.utf8))
  }
  let old = try decode(#"{"folder_id":"x","enabled":true,"can_change":true,"plan":true,"used":7,"limit":1000}"#)
  assert(old.library_limit == nil && old.remaining == nil && old.scope == nil && old.resetDate == nil)
  assert(old.libraryLimit == 1000 && old.left == 993 && old.includedInPlan && old.available == nil && !old.shared)
  assert(TopicSettings.aiTitleQuota(old) == LF("Tento měsíc zbývá %ld z %ld AI názvů.", 993, 1000))
  let personal = try decode(
    #"{"enabled":false,"can_change":true,"plan":true,"used":20,"limit":300,"library_limit":300,"remaining":280,"scope":"personal","resets_at":"2027-01-01T00:00:00Z","available":true}"#
  )
  assert(
    personal.libraryLimit == 300 && personal.left == 280 && personal.includedInPlan && personal.available == true
      && !personal.shared)
  assert(personal.resetDate == Date(timeIntervalSince1970: 1_798_761_600))
  let personalText = TopicSettings.aiTitleQuota(personal)
  assert(
    personalText.hasPrefix(LF("Tento měsíc zbývá %ld z %ld AI názvů.", 280, 300))
      && personalText.count > LF("Tento měsíc zbývá %ld z %ld AI názvů.", 280, 300).count)
  let team = try decode(
    #"{"enabled":true,"can_change":false,"plan":true,"used":1200,"limit":3000,"library_limit":3000,"remaining":1800,"scope":"team","resets_at":"bad"}"#
  )
  assert(team.shared && team.left == 1800 && team.resetDate == nil)
  assert(
    TopicSettings.aiTitleQuota(team)
      == LF("Týmu tento měsíc zbývá %ld z %ld AI názvů, sdílí je všichni členové.", 1800, 3000))
  // Nulový limit: server kvůli starším Macům posílá limit 1 a used 1; bez tarifu jiná hláška než s tarifem.
  let zero = try decode(
    #"{"enabled":false,"can_change":true,"plan":false,"used":1,"limit":1,"library_limit":0,"remaining":0,"scope":"personal","resets_at":"2027-01-01T00:00:00Z"}"#
  )
  assert(zero.libraryLimit == 0 && zero.left == 0 && !zero.includedInPlan)
  assert(TopicSettings.aiTitleQuota(zero) == L("AI názvy potřebují aktivní cloudový tarif nebo zkušební období."))
  let excluded = try decode(
    #"{"enabled":true,"can_change":true,"plan":true,"used":1,"limit":1,"library_limit":0,"remaining":0,"scope":"team"}"#
  )
  assert(TopicSettings.aiTitleQuota(excluded) == L("Tarif AI názvy nezahrnuje."))
  // Globálně vypnuté AI má přednost před limitem.
  let disabled = try decode(
    #"{"enabled":false,"can_change":true,"plan":true,"used":0,"limit":100,"library_limit":100,"remaining":100,"scope":"personal","available":false}"#
  )
  assert(TopicSettings.aiTitleQuota(disabled) == L("AI názvy relací zatím nejsou dostupné."))
  // Přepínač: nulový limit a vypnuto nejde zapnout, zapnuté jde vypnout, nenačtené nastavení se chová jako dřív.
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
