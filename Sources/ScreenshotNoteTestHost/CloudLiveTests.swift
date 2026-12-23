import AVFoundation
import AppKit

@testable import ScreenshotNoteKit

/// The Mac side of `tests/mac-cloud.integration.mjs` in the web repo: a real web with its own Supabase instead of stubs.
/// That test creates the folders "Transfer" and "Media", runs this suite and then checks what arrived.
@MainActor func cloudLiveTests() async throws {
  func check(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw BrowserBridgeError(message: message()) }
  }
  let env = ProcessInfo.processInfo.environment
  guard let raw = env["SCREENSHOT_NOTE_TEST_URL"], let endpoint = CloudEndpoint(raw),
    ["127.0.0.1", "localhost"].contains(endpoint.url.host ?? ""),
    let token = env["SCREENSHOT_NOTE_TEST_TOKEN"], CloudConnection.validToken(token),
    let owner = env["SCREENSHOT_NOTE_TEST_OWNER"].flatMap(UUID.init(uuidString:))
  else { throw CloudFailure.invalid }
  let device = UUID()
  let connection = CloudConnection(
    endpoint: raw, token: token, id: device, comparisonCode: "AABBCCDD",
    verificationURI: raw + "/pair-device/" + device.uuidString.lowercased(), expiresAt: "2099-01-01T00:00:00Z",
    ownerID: owner)

  let root = fm.temporaryDirectory.appendingPathComponent("sn-live-" + UUID().uuidString)
  let shots = root.appendingPathComponent("shots"), notes = root.appendingPathComponent("notes")
  try fm.createDirectory(at: shots, withIntermediateDirectories: true)
  let suite = "sn-test-" + UUID().uuidString
  let previous = (SessionIndex.shared, CloudContextPolicies.defaults)
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  CloudContextPolicies.defaults = UserDefaults(suiteName: suite)!
  defer {
    CloudContextPolicies.defaults.removePersistentDomain(forName: suite)
    (SessionIndex.shared, CloudContextPolicies.defaults) = previous
    try? fm.removeItem(at: root)
  }

  let vault = CloudMemoryVault()
  vault.value = connection
  var clock = Date()
  var local = [
    Topic(id: "live", name: "Notes", detail: "", folder: notes.path, combined: false, combinedFile: "All.md")
  ]
  let library = CloudLibrary(
    queue: root.appendingPathComponent("outbox"), vault: vault, endpoint: endpoint, now: { clock },
    recycle: { try fm.removeItem(at: $0) })
  let store = CloudFolders(
    file: root.appendingPathComponent("folders.json"), connection: { connection }, localTopics: { local },
    pending: { library.hasPending($0) }, storedLocal: { local }, saveLocal: { local = $0 },
    recycle: { try fm.removeItem(at: $0) })
  library.folderInfo = { store.folderInfo($0) }
  library.isStopped = { store.isStopped(folder: $0, session: $1) }
  library.savedVideo = { store.savedVideo($0, image: $1) }
  store.outbox = library
  func refresh() async throws {
    await store.refresh(connection)
    try check(store.lastError == nil, store.lastError ?? "")
  }
  /// Uploads until nothing waits; every pass is later than the back-off after a failure.
  func drain() async throws {
    for _ in 1...10 {
      await library.sync()
      library.sendPendingVideos()
      while let task = library.videoTask ?? library.encodeTask { await task.value }
      if library.pendingCount == 0 { return }
      clock = clock.addingTimeInterval(4000)
    }
    throw BrowserBridgeError(message: "still waiting: \(library.lastError ?? "")")
  }
  try await refresh()
  func folder(_ name: String) throws -> Topic {
    guard let topic = store.topics.first(where: { $0.name == name }) else { throw CloudFailure.invalid }
    return topic
  }

  // A local folder with subfolders moves to the web and the sync afterwards leaves the disk alone.
  func note(_ title: String, in subfolder: String? = nil, red: CGFloat) throws {
    try cloudFixturePNG(red).write(to: shots.appendingPathComponent("s.png"))
    var draft = Draft(images: ["s.png"], comment: title + " text", title: title, topic: local[0])
    draft.subfolder = subfolder
    try finishSession(draft, root: shots, folders: [local[0]])
  }
  try note("Same", red: 0.1)
  try note("Same", in: "Bugs", red: 0.2)
  try note("Second", in: "Bugs", red: 0.3)
  try note("Deep", in: "Bugs/Úkoly", red: 0.4)
  try fm.createDirectory(at: notes.appendingPathComponent("Empty"), withIntermediateDirectories: true)
  try fm.createDirectory(at: notes.appendingPathComponent("Foreign"), withIntermediateDirectories: true)
  try Data("Not a note".utf8).write(to: notes.appendingPathComponent("Foreign/file.txt"))
  func snapshot() -> [String: String] {
    var result: [String: String] = [:]
    for path in (fm.enumerator(atPath: notes.path)?.allObjects as? [String]) ?? [] {
      result[path] = fileHash(notes.appendingPathComponent(path)) ?? "directory"
    }
    return result
  }
  let before = snapshot()
  let moved = try await FolderTransfers(directory: root.appendingPathComponent("transfers")).move(
    local[0], to: folder("Transfer"), library: library, folders: store, ask: nil)
  try check(moved, "the transfer did not finish: \(library.lastError ?? "")")
  for _ in 1...2 { try await refresh() }
  let after = snapshot()
  let changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
  try check(changed.isEmpty, "the sync changed \(changed)")
  print("PASS: live web: a moved folder with subfolders keeps every file on the disk after two syncs")

  // Two real recordings with annotations, clicks and steps; the annotations of one change, of the other go away.
  let media = root.appendingPathComponent("media")
  try store.setFolder(folder("Media"), path: media.path)
  let topic = try folder("Media")
  CloudContextPolicies.set(ContextPolicy(), for: topic.cloudFolderID!)
  let recording = try await syntheticRecording(
    root.appendingPathComponent("v.mp4"), cloud: root.appendingPathComponent("v.cloud.mp4"), width: 640, height: 400,
    frames: 60, rate: 30)
  guard let cloudVersion = recording.cloud else { throw CloudFailure.invalid }
  let length = Int((try VideoFacts(cloudVersion).seconds * 1000).rounded())
  let picture = NSBitmapImageRep(
    cgImage: try drawnLayer(CGSize(width: 640, height: 400)) {
      $0.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
      $0.fill(CGRect(x: 0, y: 200, width: 320, height: 200))
    }
  ).representation(using: .png, properties: [:])!
  func layer(_ comments: [String]) -> VideoLayerFiles {
    VideoLayerFiles(
      overlay: comments.isEmpty ? nil : picture,
      annotations: VideoAnnotations(
        video: .init(width: 640, height: 400, durationMs: length),
        annotations: comments.enumerated().map {
          .init(
            number: $0.offset + 1, kind: .rectangle, comment: $0.element, rect: [0, 0, 320, 200],
            visible: [[0, length]])
        }, clicks: [.init(t: 500, x: 160, y: 100, button: .left), .init(t: 900, x: 480, y: 300, button: .right)]))
  }
  let steps = macSteps(
    [
      RecordedStep(t: 0, app: "Safari"),
      RecordedStep(
        t: 500, app: "Safari", click: .init(t: 500, x: 160, y: 100, button: .left),
        target: ClickTarget(role: "button", name: "Save changes")),
    ], names: true)!
  func record(_ title: String) async throws -> UUID {
    let poster = shots.appendingPathComponent(title + ".png"), sides = videoSidecars(poster)
    try cloudFixturePNG(0.5).write(to: poster)
    try fm.copyItem(at: recording.video, to: sides[0])
    try fm.createDirectory(at: sides[1], withIntermediateDirectories: true)
    try cloudFixturePNG(0.9).write(to: sides[1].appendingPathComponent("1.png"))
    try JSONEncoder().encode(
      VideoInfo(durationMs: length, width: 640, height: 400, frames: [.init(file: "1.png", ms: 500)])
    ).write(to: sides[1].appendingPathComponent("video.json"))
    try fm.createDirectory(
      at: videoCloudVersion(poster).deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.copyItem(at: cloudVersion, to: videoCloudVersion(poster))
    try layer(["First"]).write(to: videoLayer(poster))
    try CaptureContextFiles.combining(nil, mac: ["app": ["name": "Safari"], "steps": steps], text: false)!.write(
      besides: poster)
    let id = try library.enqueue(
      Draft(images: [title + ".png"], comment: "", title: title, topic: topic), root: shots, folders: [topic])
    try await drain()
    for _ in 1...2 { try await refresh() }
    return id
  }
  func edit(_ id: UUID, _ title: String, _ comments: [String]) async throws {
    let work = root.appendingPathComponent("work-" + title)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    guard let session = try previousSessions(for: topic).first(where: { $0.title == title }) else {
      throw BrowserBridgeError(message: "\(title) was not downloaded")
    }
    let draft = try workingDraft(from: session, topic: topic, root: work)
    let poster = work.appendingPathComponent(draft.images[0])
    let there = try VideoLayerFiles.read(videoLayer(poster))
    try check(
      there?.annotations?.annotations.compactMap(\.comment) == ["First"] && there?.annotations?.clicks?.count == 2,
      "\(title): the reopened layer is \(String(describing: there?.annotations))")
    try (comments.isEmpty ? VideoLayerFiles() : layer(comments)).write(to: videoLayer(poster))
    // The editor leaves its document next to the poster; without one a missing layer is not an edit.
    try JSONEncoder().encode(
      AnnotationDocument(base: Data(), marks: [], crop: NSRect(x: 0, y: 0, width: 640, height: 400))
    )
    .write(to: annotationSidecar(poster))
    guard let record = SessionIndex.shared.cloud(id, base: try Topics.checkedDestination(media.path)) else {
      throw CloudFailure.invalid
    }
    let (data, _) = try await URLSession.shared.data(
      for: {
        var request = URLRequest(
          url: endpoint.url.appendingPathComponent("api/v1/sessions/" + id.uuidString.lowercased()))
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
      }())
    let revision = (json(data)["data"] as? [String: Any])?["revision"] as? String
    try library.enqueueEdit(
      draft, root: work, sessionID: id, base: record.shas ?? [], original: CloudLibrary.editFields(draft),
      revision: revision ?? "1")
    try await drain()
    for _ in 1...2 { try await refresh() }
  }
  try await edit(record("Edited"), "Edited", ["First", "Second"])
  try await edit(record("Cleared"), "Cleared", [])
  print("PASS: live web: annotations of an uploaded video change and go away, clicks and steps go with the video")

  // Text of the picture and the app, once with every switch on and once with the Mac parts off.
  let image = textPNG(["Recognised line"])
  let mac: [String: Any] = ["app": ["name": "Xcode", "window": "App.swift"]]
  let wait = ImageText.saveWait
  // The first recognition of a process loads the models.
  ImageText.saveWait = 60
  defer { ImageText.saveWait = wait }
  for (title, on) in [("Context on", true), ("Context off", false)] {
    let file = shots.appendingPathComponent(title + ".png")
    try image.write(to: file)
    try CaptureContextFiles.combining(nil, mac: mac, text: true)!.write(besides: file)
    var policy = ContextPolicy()
    (policy.includeApp, policy.includeImageText) = (on, on)
    CloudContextPolicies.set(policy, for: topic.cloudFolderID!)
    _ = try library.enqueue(
      Draft(images: [title + ".png"], comment: "", title: title, topic: topic), root: shots, folders: [topic])
    try await drain()
  }
  try check(library.parkedItems.isEmpty, "parked: \(library.parkedItems.map(\.title))")
  print("PASS: live web: the Mac context goes out only with the switches of its folder")
}
