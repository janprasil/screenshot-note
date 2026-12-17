import AppKit

@testable import ScreenshotNoteKit

/// Stop syncing a cloud folder on this Mac (#133): the cloud stays, a local folder takes over the local files.
@MainActor func stopSyncTests() async throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-stop-sync-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let language = AppLanguage.override
  AppLanguage.override = "cs"
  defer { AppLanguage.override = language }
  let c = cloudFixtureConnection()
  let owner = c.ownerID!
  let team = UUID()
  var local: [Topic] = []
  var sent: [String] = []
  var trashFailure: CloudFailure? = nil
  let store = CloudFolders(
    file: root.appendingPathComponent("folders.json"), connection: { c }, localTopics: { local },
    request: { _, _, _, _ in throw CloudFailure.invalid },
    send: { _, path, _, _, _ in
      sent.append(path)
      if let trashFailure { throw trashFailure }
      return try JSONSerialization.data(withJSONObject: ["data": ["ok": true]])
    }, storedLocal: { local }, saveLocal: { local = $0 })
  store.activate(c)
  let libraries = [CloudLibraryRef(id: team, kind: "team", name: "Studio", role: "member")]
  let personalID = UUID()
  let teamID = UUID()
  let personalDir = root.appendingPathComponent("Osobní")
  let teamDir = root.appendingPathComponent("Tým")
  var personal = CloudFolderRecord(id: personalID, name: "Výzkum", owner: owner, origin: c.endpoint, accountID: owner)
  personal.aiTitle = true
  personal.defaultTitle = "Rozhovor"
  var shared = CloudFolderRecord(id: teamID, name: "Podklady", owner: team, origin: c.endpoint, accountID: owner)
  shared.ownerKind = "team"
  var personalListed = true
  func catalog() throws { try store.accept((personalListed ? [personal] : []) + [shared], libraries: libraries) }
  try catalog()
  try fm.createDirectory(at: personalDir, withIntermediateDirectories: true)
  try fm.createDirectory(at: teamDir, withIntermediateDirectories: true)
  try store.setFolder(store.topics.first { $0.cloudFolderID == personalID }!, path: personalDir.path)
  try store.setFolder(store.topics.first { $0.cloudFolderID == teamID }!, path: teamDir.path)
  // A downloaded session in each folder: Markdown, xattr and the cloud index record.
  func downloaded(_ dir: URL, _ folder: UUID, _ folderOwner: UUID) throws -> UUID {
    let id = UUID()
    let file = dir.appendingPathComponent("Relace.md")
    try "# Relace\n\nText\n".write(to: file, atomically: true, encoding: .utf8)
    writeSessionTag(file, id.uuidString.lowercased())
    SessionIndex.shared.put(
      SessionRecord(
        id: id.uuidString.lowercased(), file: SessionIndex.key(file), start: 0, length: 16, hash: "",
        heading: "# Relace", title: "Relace", comment: "Text", template: defaultMarkdownTemplate, images: [],
        notes: [:], combined: false, footer: "", files: [:], seen: 1, base: SessionIndex.key(dir),
        folder: folder.uuidString.lowercased(), owner: folderOwner.uuidString.lowercased(), origin: c.endpoint))
    return id
  }
  let personalSession = try downloaded(personalDir, personalID, owner)
  let teamSession = try downloaded(teamDir, teamID, team)
  // A pending deletion from disk is dropped when stopping.
  if var record = SessionIndex.shared.all.first(where: { $0.id == personalSession.uuidString.lowercased() }) {
    record.missingSince = 1
    record.held = true
    SessionIndex.shared.put(record)
  }

  // Personal folder: a local copy with the same directory, the cloud unchanged, nothing is sent.
  let personalTopic = store.topics.first { $0.cloudFolderID == personalID }!
  let copy = try store.stopSync(personalTopic)!
  assert(
    copy.cloudFolderID == nil && copy.folder == personalDir.path && copy.formerCloudFolderID == personalID
      && copy.formerCloudOwnerID == owner && copy.detachedCopy == nil)
  assert(copy.aiTitle == nil && copy.defaultTitle == "Rozhovor" && copy.storageKind == "Jen na tomto Macu")
  assert(
    local.map(\.id) == [copy.id] && sent.isEmpty
      && fm.fileExists(atPath: personalDir.appendingPathComponent("Relace.md").path))
  assert(
    !store.topics.contains { $0.cloudFolderID == personalID }
      && store.records.first { $0.id == personalID }?.stopped == true
      && store.records.first { $0.id == personalID }?.folder == "")
  assert(
    store.isStopped(copy) && store.repairCandidates.isEmpty
      && !FolderDialogs.unmappedFolders(store).contains { $0.cloudFolderID == personalID })
  // The index and xattr stay for pairing by ID when turned back on; the held deletion is gone.
  let kept = SessionIndex.shared.all.first { $0.id == personalSession.uuidString.lowercased() }
  assert(
    kept?.isCloud == true && kept?.held == nil && kept?.missingSince == nil
      && readSessionTag(personalDir.appendingPathComponent("Relace.md")) == personalSession.uuidString.lowercased())
  // The next catalog load does not bring the folder back or ask for a directory.
  try catalog()
  assert(
    !store.topics.contains { $0.cloudFolderID == personalID } && store.isStopped(copy) && store.deletedRemotely.isEmpty)
  print(
    "PASS: stop syncing a personal folder: local copy keeps the directory, index and xattr; the cloud folder stays, is hidden on this Mac and is not offered for mapping or repair"
  )

  // Turning back on: the cloud folder returns as a reconnect candidate (paired by ID), not as a new one without a directory.
  try store.resumeStopped(copy)
  assert(
    store.topics.contains { $0.cloudFolderID == personalID } && store.repairCandidates.map(\.id) == [copy.id]
      && !FolderDialogs.unmappedFolders(store).contains { $0.cloudFolderID == personalID })
  // A cloud folder without a directory cannot be stopped (nothing to keep); a failed reconnect reverts the stop.
  do {
    try store.stopSync(store.topics.first { $0.cloudFolderID == personalID }!)
    assertionFailure("Folder without directory must not stop")
  } catch {}
  store.restopStopped(copy)
  assert(store.isStopped(copy) && store.repairCandidates.isEmpty)
  // Delete from the cloud too: a server error changes nothing, success removes only the cloud folder, local files stay.
  trashFailure = CloudFailure("down", status: 503)
  do {
    try await store.trashStopped(copy)
    assertionFailure("Failed trash must throw")
  } catch {}
  assert(store.isStopped(copy))
  trashFailure = nil
  sent.removeAll()
  try await store.trashStopped(copy)
  personalListed = false
  assert(
    sent == ["/api/v1/folders/" + personalID.uuidString.lowercased() + "/trash"]
      && !store.records.contains { $0.id == personalID } && local.contains { $0.id == copy.id }
      && fm.fileExists(atPath: personalDir.appendingPathComponent("Relace.md").path))
  // A deleted cloud folder: the local copy is no longer its copy; the next move to the cloud uploads all sessions.
  assert(
    local.first { $0.id == copy.id }.map { $0.formerCloudFolderID == nil && $0.formerCloudOwnerID == nil } == true
      && !store.isStopped(local.first { $0.id == copy.id }!))
  print(
    "PASS: re-enabling returns the cloud folder as a repair candidate; also deleting from the cloud trashes only the cloud folder and keeps local files"
  )

  // Team folder: a detached copy with the team name; a member cannot delete from the cloud.
  sent.removeAll()
  let teamTopic = store.topics.first { $0.cloudFolderID == teamID }!
  let teamCopy = try store.stopSync(teamTopic)!
  assert(
    teamCopy.detachedCopy == true && teamCopy.formerCloudOwnerName == "Studio" && teamCopy.formerCloudOwnerID == team
      && teamCopy.storageKind == "Odpojená kopie · Tým Studio" && teamCopy.storageSymbol == "person.2.slash")
  assert(
    !store.topics.contains { $0.cloudTeam == true } && store.isStopped(teamCopy) && store.repairCandidates.isEmpty
      && SessionIndex.shared.all.contains { $0.id == teamSession.uuidString.lowercased() && $0.isCloud })
  do {
    try await store.trashStopped(teamCopy)
    assertionFailure("Member must not trash a team folder")
  } catch {}
  assert(sent.isEmpty && store.isStopped(teamCopy))
  try catalog()
  assert(!store.topics.contains { $0.cloudTeam == true })
  // Returning to the team goes through reconnecting to the same team folder.
  try store.resumeStopped(teamCopy)
  assert(store.repairCandidates.map(\.id) == [teamCopy.id] && store.topics.contains { $0.cloudFolderID == teamID })
  // Another account of the same team does not get the first account's detached copy for connecting.
  let otherAccount = cloudFixtureConnection()
  store.activate(otherAccount)
  var sharedB = shared
  sharedB.accountID = otherAccount.ownerID
  try store.accept([sharedB], libraries: libraries)
  assert(store.repairCandidates.isEmpty)
  store.activate(c)
  store.restopStopped(teamCopy)
  assert(
    store.isStopped(teamCopy) && store.repairCandidates.isEmpty && !store.topics.contains { $0.cloudFolderID == teamID }
  )
  // Queue: a job and a session edit from a stopped folder are detected and not sent.
  assert(
    store.isStopped(folder: teamID, session: UUID()) && store.isStopped(folder: nil, session: teamSession)
      && !store.isStopped(folder: nil, session: UUID()) && !store.isStopped(folder: UUID(), session: teamSession))
  // Sign-out does not lose the stopped folder: after signing in it is not offered for connecting.
  store.activate(nil)
  try store.convertToLocal(owner: owner, origin: c.endpoint)
  store.activate(c)
  try catalog()
  assert(
    store.records.contains { $0.id == teamID && $0.account == owner && $0.stopped == true }
      && store.repairCandidates.isEmpty && !store.topics.contains { $0.cloudFolderID == teamID })
  print(
    "PASS: stop syncing a team folder keeps a detached copy named after the team; no cloud deletion; re-enabling targets the same team folder"
  )
  // Turning on sync of one folder cannot start a second time until the first finishes.
  MainActor.assumeIsolated {
    assert(
      FolderDialogs.begin(["folder-a"]) && !FolderDialogs.begin(["folder-a", "folder-b"])
        && FolderDialogs.working == ["folder-a"])
    FolderDialogs.end(["folder-a"])
    assert(FolderDialogs.working.isEmpty && FolderDialogs.begin(["folder-a"]))
    FolderDialogs.end(["folder-a"])
  }
  print("PASS: turning on sync of a folder runs once at a time and shows it as in progress")
  print(
    "PASS: stopped folders survive sign-out, are matched in the outbox by folder or session, and another account is never offered the detached copy"
  )

  // Unsent changes: a new session in the queue is saved into the local folder and does not go to the cloud; the plan to move into the folder is discarded.
  try await stopSyncQueueTests(root: root.appendingPathComponent("queue"))
}

@MainActor private func stopSyncQueueTests(root: URL) async throws {
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  let c = cloudFixtureConnection()
  let owner = c.ownerID!
  let folderID = UUID()
  let dir = root.appendingPathComponent("Cloud")
  try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  var local: [Topic] = []
  var sent: [String] = []
  let store = CloudFolders(
    file: root.appendingPathComponent("folders.json"), connection: { c }, localTopics: { local },
    request: { _, _, _, _ in throw CloudFailure.invalid },
    send: { _, path, _, _, _ in
      sent.append(path)
      return Data("{}".utf8)
    }, storedLocal: { local }, saveLocal: { local = $0 })
  store.activate(c)
  try store.accept([CloudFolderRecord(id: folderID, name: "Fronta", owner: owner, origin: c.endpoint, accountID: owner)]
  )
  try store.setFolder(store.topics[0], path: dir.path)
  let vault = CloudMemoryVault()
  vault.value = c
  let library = CloudLibrary(
    queue: root.appendingPathComponent("outbox"), vault: vault, endpoint: CloudEndpoint(c.endpoint)!)
  let work = root.appendingPathComponent("draft")
  try fm.createDirectory(at: work, withIntermediateDirectories: true)
  try cloudFixturePNG().write(to: work.appendingPathComponent("a.png"))
  let topic = store.topics[0]
  try library.enqueue(
    Draft(images: ["a.png"], comment: "Neodeslaný text", title: "Neodeslaná", topic: topic), root: work,
    folders: store.topics)
  // Another folder does not count.
  assert(
    library.folderQueue(folder: folderID, sessions: []).count == 1
      && library.folderQueue(folder: UUID(), sessions: []).isEmpty)
  // An unfinished move of a local folder into this cloud folder.
  let plans = root.appendingPathComponent("transfers")
  try fm.createDirectory(at: plans, withIntermediateDirectories: true)
  let source = Topic(
    id: "local-src", name: "Zdroj", detail: "", folder: root.appendingPathComponent("src").path, combined: false,
    combinedFile: "Notes.md")
  let plan: [String: Any] = [
    "source": try JSONSerialization.jsonObject(with: JSONEncoder().encode(source)),
    "target": try JSONSerialization.jsonObject(with: JSONEncoder().encode(topic)), "owner": owner.uuidString,
    "origin": c.endpoint, "entries": [],
  ]
  try JSONSerialization.data(withJSONObject: plan).write(to: plans.appendingPathComponent("plan.json"))
  try JSONSerialization.data(withJSONObject: ["x": 1]).write(to: plans.appendingPathComponent("other.json"))
  // Online dialog: the number of changes and the "Send Changes First" button; offline without it and without deleting from the cloud.
  var asked: [FolderDialogs.StopSyncPrompt] = []
  let result = await FolderDialogs.stopSync(
    topic, folders: store, library: library, transfers: FolderTransfers(directory: plans),
    ask: { prompt in
      asked.append(prompt)
      return (0, false)
    })
  assert(
    asked.count == 1 && asked[0].buttons.count == 3 && asked[0].sendFirst == 1
      && asked[0].info.contains("1 změna ještě není v cloudu") && asked[0].deleteOption != nil && asked[0].warning)
  let offline = FolderDialogs.stopSyncPrompt(topic, pending: 2, online: false)
  assert(
    offline.buttons.count == 2 && offline.sendFirst == nil && offline.deleteOption == nil
      && offline.info.contains("Mac je offline") && offline.info.contains("2 změny"))
  var teamTopic = topic
  teamTopic.cloudTeam = true
  teamTopic.cloudOwnerName = "Studio"
  let teamPrompt = FolderDialogs.stopSyncPrompt(teamTopic, pending: 0, online: true)
  assert(
    teamPrompt.deleteOption == nil && teamPrompt.buttons.count == 2 && teamPrompt.title.contains("Studio · Fronta")
      && teamPrompt.info.contains("odpojená kopie"))
  // Result: a local folder, an empty queue, the session saved in the directory, nothing sent, the plan discarded.
  let markdowns = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".md") }
  assert(
    result?.cloudFolderID == nil && result?.folder == dir.path
      && library.folderQueue(folder: folderID, sessions: []).isEmpty && library.pendingCount == 0)
  assert(
    markdowns.count == 1
      && (try? String(contentsOf: dir.appendingPathComponent(markdowns[0]), encoding: .utf8))?.contains(
        "Neodeslaný text") == true
      && sent.isEmpty)
  assert(
    !fm.fileExists(atPath: plans.appendingPathComponent("plan.json").path)
      && fm.fileExists(atPath: plans.appendingPathComponent("other.json").path))
  // After stopping, a new session can no longer go into the folder (stale draft); the queue rejects it.
  library.isStopped = { folder, session in store.isStopped(folder: folder, session: session) }
  do {
    try library.enqueue(
      Draft(images: ["a.png"], comment: "Pozdě", title: "Pozdě", topic: topic), root: work, folders: [topic])
    assertionFailure("Stopped folder must refuse uploads")
  } catch let failure as CloudFailure { assert(failure.local == .folderStopped) }
  // An item that cannot be saved locally is parked and does not stay in the queue.
  let late = try fm.contentsOfDirectory(at: root.appendingPathComponent("outbox"), includingPropertiesForKeys: nil)
    .filter { !$0.lastPathComponent.hasPrefix(".") }
  assert(late.isEmpty && library.parkedItems.isEmpty)
  library.isStopped = nil
  try library.enqueue(
    Draft(images: ["a.png"], comment: "Uvízlá", title: "Uvízlá", topic: topic), root: work, folders: [topic])
  let stuck = library.folderQueue(folder: folderID, sessions: [])
  assert(stuck.count == 1)
  try library.parkStopped(stuck[0])
  assert(
    library.folderQueue(folder: folderID, sessions: []).isEmpty && library.parkedItems.count == 1
      && library.parkedItems[0].reason?.contains("už nesynchronizuje") == true)
  // Cancelling the dialog changes nothing.
  var second = CloudFolderRecord(id: UUID(), name: "Druhá", owner: owner, origin: c.endpoint, accountID: owner)
  second.folder = ""
  try store.accept([store.records.first { $0.id == folderID }!, second])
  let other = store.topics.first { $0.cloudFolderID == second.id }!
  let cancelled = await FolderDialogs.stopSync(
    other, folders: store, library: library, transfers: FolderTransfers(directory: plans), ask: { _ in (1, false) })
  assert(cancelled == nil && store.topics.contains { $0.cloudFolderID == second.id })
  print(
    "PASS: stop syncing with unsent changes: dialog counts them, a queued new session is saved into the local folder and never uploaded, transfer plans into the folder are dropped, offline and team dialogs offer no cloud deletion"
  )
}
