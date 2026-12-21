import AVFoundation
import AppKit

@testable import ScreenshotNoteKit

/// A web that takes attachments one by one, a synced folder and an outbox, all in `root`.
@MainActor final class VideoCloud {
  let c = cloudFixtureConnection()
  let root: URL, target: URL, shots: URL
  var manifests: [String: [String: Any]] = [:]
  var images: [String: Data] = [:]
  var attachments: [String: (Data, [String: String])] = [:]
  var order: [String] = []
  var trashed = Set<String>()
  /// Status the web answers instead of taking an attachment.
  var refuse: (_ path: String) -> Int? = { _ in nil }
  var offline = false
  var clock = Date()
  final class Gate: @unchecked Sendable { var paused = false }
  let gate = Gate()
  private(set) var store: CloudFolders!
  private(set) var library: CloudLibrary!
  private(set) var topic: Topic!
  private(set) var restore: () -> Void = {}
  private var local: [Topic] = []
  private var tint: CGFloat = 0.1

  init(root: URL, combined: Bool = false) async throws {
    self.root = root
    target = root.appendingPathComponent("cloud")
    shots = root.appendingPathComponent("shots")
    try fm.createDirectory(at: shots, withIntermediateDirectories: true)
    let previousIndex = SessionIndex.shared
    SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
    let uninstall = ReviewStub.install()
    restore = {
      uninstall()
      SessionIndex.shared = previousIndex
    }
    let c = c
    let folderID = UUID()
    ReviewStub.handler = { [unowned self] in self.answer($0, $1, $2) }
    store = CloudFolders(
      file: root.appendingPathComponent("folders.json"), connection: { c }, localTopics: { [] },
      request: { [unowned self] _, path, _, _ in
        if path == "/api/v1/me" { return try cloudFixtureMe(c.ownerID!) }
        if path == "/api/v1/folders" {
          return try JSONSerialization.data(withJSONObject: [
            "data": [["id": folderID.uuidString, "name": "Videa", "revision": "1", "combined": combined]]
          ])
        }
        return try self.download(path)
      }, pending: { _ in false }, storedLocal: { [unowned self] in self.local },
      saveLocal: { [unowned self] in self.local = $0 }, recycle: { try fm.removeItem(at: $0) })
    await store.refresh(c)
    try store.setFolder(store.topics[0], path: target.path)
    topic = store.topics[0]
    let vault = CloudMemoryVault()
    vault.value = c
    library = CloudLibrary(
      queue: root.appendingPathComponent("outbox"), vault: vault, endpoint: CloudEndpoint(c.endpoint)!,
      now: { [unowned self] in self.clock }, recycle: { try fm.removeItem(at: $0) })
    library.folderInfo = { [unowned self] in self.store.folderInfo($0) }
    library.isStopped = { [unowned self] in self.store.isStopped(folder: $0, session: $1) }
    library.onVideoStaysLocal = { _, _ in }
    library.encodingPaused = { [gate] in gate.paused }
    store.outbox = library
  }
  private func answer(_ method: String, _ path: String, _ body: Data) -> (Int, Any) {
    let parts = path.split(separator: "/").map(String.init)
    if path == "/api/v1/me" { return (200, ["data": ["id": c.ownerID!.uuidString]]) }
    if parts.count == 7, parts[2] == "sessions", parts[4] == "attachments", method == "PUT" {
      if let status = refuse(path) { return (status, ["error": ["code": "internal"]]) }
      attachments[parts[3] + "/" + parts[5] + "/" + parts[6]] = (body, ReviewStub.headers[path] ?? [:])
      return (200, ["data": ["confirmed": true]])
    }
    guard parts.count >= 4, parts[2] == "uploads" else { return (404, ["error": ["code": "not_found"]]) }
    let id = parts[3]
    if parts.count == 4 && method == "PUT" {
      manifests[id] = json(body)
      if !order.contains(id) { order.append(id) }
    }
    if parts.count == 6 {
      images[id + "/" + parts[5]] = body
      return (200, ["data": [:]])
    }
    let done = parts.last == "commit"
    let count = (manifests[id]?["images"] as? [Any])?.count ?? 1
    return (
      200,
      [
        "data": [
          "session_id": id, "state": done ? "committed" : "uploading",
          "manifest_digest": sessionFingerprint(Data(id.utf8)), "confirmed_indices": done ? Array(1...count) : [],
        ]
      ]
    )
  }
  /// The version of a session changes with every attachment, like updated_at on the web.
  private func version(_ id: String) -> String { "t\(attachments.keys.filter { $0.hasPrefix(id) }.count)" }
  private func download(_ path: String) throws -> Data {
    if offline { throw CloudFailure("down", status: 503) }
    let parts = path.split(separator: "/").map(String.init)
    if path.contains("?") {
      let bin = path.contains("state=trashed")
      return try JSONSerialization.data(withJSONObject: [
        "data": order.filter { trashed.contains($0) == bin }.map {
          ["id": $0, "updated_at": version($0), "trashed_at": bin ? "2026-12-21T11:00:00Z" as Any : NSNull()]
        }, "pagination": ["has_more": false],
      ])
    }
    let id = parts[3]
    guard order.contains(id), let manifest = manifests[id] else {
      throw CloudFailure("gone", status: 404, code: .notFound)
    }
    if path.contains("/images/") { return images[id + "/" + parts[5]]! }
    if path.contains("/attachments/") { return attachments[id + "/" + parts[5] + "/" + parts[6]]!.0 }
    let base = "/api/v1/sessions/" + id
    func files(_ index: Int) -> [[String: Any]] {
      attachments.filter { $0.key.hasPrefix(id + "/\(index)/") }.map { key, value in
        let kind = String(key.split(separator: "/").last!)
        let media: [String: Any] =
          kind == "video"
          ? ["duration_ms": 1000, "width": 640, "height": 400]
          : ["timestamp_ms": Int(value.1["x-timestamp-ms"] ?? "") ?? 0]
        return [
          "kind": kind, "bytes": value.0.count, "sha256": sessionFingerprint(value.0),
          "path": base + "/attachments/\(index)/" + kind, "media": media,
        ]
      }
    }
    let list = (1...(manifest["images"] as! [Any]).count).map { index -> [String: Any] in
      ["index": index, "path": base + "/images/\(index)", "attachments": files(index)]
    }
    return try JSONSerialization.data(withJSONObject: [
      "data": [
        "id": id, "title": manifest["title"]!, "comment": manifest["comment"]!, "template": manifest["template"]!,
        "captions": manifest["captions"]!, "updated_at": version(id), "created_at": "2026-12-21T10:00:00Z",
        "images": list,
      ]
    ])
  }
  /// A video item in the draft folder; `cloud` = its cloud version.
  func item(_ name: String, _ mp4: Data, cloud: Data? = nil, ms: Int = 1000, frames: Int = 1) throws {
    let poster = shots.appendingPathComponent(name)
    tint += 0.05
    try cloudFixturePNG(tint).write(to: poster)
    let sides = videoSidecars(poster)
    try mp4.write(to: sides[0])
    try fm.createDirectory(at: sides[1], withIntermediateDirectories: true)
    for index in 1...frames { try cloudFixturePNG(0.9).write(to: sides[1].appendingPathComponent("\(index).png")) }
    try JSONEncoder().encode(
      VideoInfo(
        durationMs: ms, width: 640, height: 400, frames: (1...frames).map { .init(file: "\($0).png", ms: $0 * 10) })
    ).write(to: sides[1].appendingPathComponent("video.json"))
    if let cloud {
      try fm.createDirectory(
        at: videoCloudVersion(poster).deletingLastPathComponent(), withIntermediateDirectories: true)
      try cloud.write(to: videoCloudVersion(poster))
    }
  }
  /// Saves a session and uploads it; `synced`: into the folder with a directory on this Mac.
  @discardableResult func save(_ names: [String], _ title: String, synced: Bool = true) async throws -> String {
    var topic = topic!
    if !synced { topic.folder = "" }
    let id = try library.enqueue(
      Draft(images: names, comment: "", title: title, topic: topic), root: shots, folders: [topic])
    await library.sync()
    return id.uuidString.lowercased()
  }
  /// The periodic pass: waiting videos of the outbox to their end.
  func tick(after seconds: TimeInterval = 0) async {
    clock = clock.addingTimeInterval(seconds)
    await library.sync()
    await library.videoTask?.value
  }
  func sent(_ id: String) -> [String] {
    attachments.keys.filter { $0.hasPrefix(id) }.map { String($0.dropFirst(id.count + 1)) }.sorted()
  }
  /// Contents of the videos anywhere under a directory.
  func videos(_ directory: URL) -> [Data] {
    (fm.enumerator(at: directory, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
      .filter { $0.pathExtension == "mp4" }.compactMap { try? Data(contentsOf: $0) }
  }
  func parked(_ title: String) -> CloudLibrary.ParkedItem? { library.parkedItems.first { $0.title == title } }
  /// Save Locally of a parked item returns its videos.
  func exported(_ item: CloudLibrary.ParkedItem?) throws -> [Data] {
    guard let item else { return [] }
    let folder = root.appendingPathComponent("export-" + UUID().uuidString)
    try library.saveParkedLocally(item, to: folder)
    return videos(folder)
  }
}

/// The only copy of a recording is never lost and never disappears from view.
@MainActor func videoSafetyTests(root: URL, recorded: RecordingResult, small: RecordingResult) async throws {
  var problems: [String] = []
  func expect(_ condition: Bool, _ message: String) { if !condition { problems.append(message) } }
  func finish(_ line: String) {
    assert(problems.isEmpty, "\n" + problems.joined(separator: "\n"))
    print(line)
  }
  let hevc = try Data(contentsOf: small.video)
  let standard = try Data(contentsOf: recorded.cloud!)
  func inCloud(_ name: String, combined: Bool = false, _ body: @MainActor (VideoCloud) async throws -> Void)
    async throws
  {
    let web = try await VideoCloud(root: root.appendingPathComponent(name), combined: combined)
    defer { web.restore() }
    try await body(web)
  }

  // A session that is never downloaded.
  try await inCloud("stop") { web in
    try web.item("a.png", hevc, cloud: standard, ms: 60_501)
    try await web.save(["a.png"], "Stopped")
    web.offline = true
    await web.store.refresh(web.c)
    let local = await FolderDialogs.stopSync(
      web.topic, folders: web.store, library: web.library,
      transfers: FolderTransfers(directory: web.root.appendingPathComponent("plans")), ask: { _ in (0, false) })
    expect(
      local != nil && web.videos(web.target) == [hevc],
      "stopped sync leaves the original in the folder: \(web.videos(web.target).map(\.count))")
  }
  try await inCloud("trash") { web in
    try web.item("a.png", hevc, cloud: standard, ms: 60_501)
    let id = try await web.save(["a.png"], "Trashed")
    web.trashed = [id]
    await web.store.refresh(web.c)
    let item = web.parked("Trashed")
    expect(item?.reason != nil, "a session trashed before its download is parked with a reason")
    expect(try web.exported(item) == [hevc], "its original is saved from Parked")
  }
  try await inCloud("detach") { web in
    try web.item("a.png", hevc, cloud: standard, ms: 60_501)
    try await web.save(["a.png"], "Detached")
    try web.store.detach(web.topic)
    await web.store.refresh(web.c)
    expect(try web.exported(web.parked("Detached")) == [hevc], "a disconnected folder parks the original")
  }
  try await inCloud("account") { web in
    try web.item("a.png", hevc, cloud: standard, ms: 60_501)
    try await web.save(["a.png"], "Signed out")
    web.library.connection = nil
    let item = web.parked("Signed out")
    expect(item?.stranded == true, "after signing out the original is visible")
    expect(try web.exported(item) == [hevc], "and can be saved")
  }
  finish(
    "PASS: an original whose session is never downloaded goes to the folder when sync stops, otherwise to Parked")

  // Failed encoding and sending in a folder without a directory on this Mac.
  try await inCloud("nowhere") { web in
    web.gate.paused = true
    try web.item("bad.png", hevc)
    try web.item("good.png", hevc)
    let id = try await web.save(["bad.png", "good.png"], "Broken", synced: false)
    let (directory, _) = web.library.videoJobs()[0]
    let bad = videoSidecars(jobVideo(directory, 1))[0]
    try Data([0, 0, 0, 8]).write(to: bad)
    web.gate.paused = false
    await web.tick()
    expect(web.sent(id).contains("2/video"), "a bad video does not block the other one: \(web.sent(id))")
    expect(web.library.lastError != nil && web.library.pendingCount == 1, "a failed encoding is visible")
    for _ in 1...3 { await web.tick(after: 4000) }
    let item = web.parked("Broken")
    expect(item?.reason != nil, "after three failures the job is parked with a reason")
    expect(try web.exported(item).contains(hevc) == true, "its videos are saved from Parked")
  }
  try await inCloud("server") { web in
    var tries = 0
    web.refuse = { path in
      guard path.hasSuffix("/video") else { return nil }
      tries += 1
      return 503
    }
    try web.item("a.png", hevc)
    let id = try await web.save(["a.png"], "Busy", synced: false)
    await web.tick()
    let first = tries
    expect(first == 1 && web.library.lastError != nil && web.library.pendingCount == 1, "a server error is visible")
    await web.tick()
    expect(tries == first, "a server error backs off: \(tries)")
    web.refuse = { _ in nil }
    await web.tick(after: 4000)
    expect(
      web.sent(id).contains("1/video") && web.library.pendingCount == 0 && web.library.parkedItems.isEmpty,
      "it is sent after the back-off: \(web.sent(id))")
  }
  finish(
    "PASS: a waiting video that cannot be encoded is parked after three attempts without blocking the others; server errors back off and stay visible"
  )

  // Placing next to the downloaded image.
  try await inCloud("partial") { web in
    web.refuse = { $0.hasSuffix("/video") ? 503 : nil }
    try web.item("a.png", hevc, cloud: standard)
    let id = try await web.save(["a.png"], "Partial")
    await web.store.refresh(web.c)
    let record = SessionIndex.shared.cloud(UUID(uuidString: id)!, base: try Topics.checkedDestination(web.target.path))!
    let file = assetVideoFiles(web.target.appendingPathComponent("assets"), record.images[0])[0]
    try hevc.prefix(hevc.count / 2).write(to: file)
    web.refuse = { _ in nil }
    await web.tick(after: 4000)
    await web.store.refresh(web.c)
    await web.store.refresh(web.c)
    expect(
      try web.exported(web.parked("Partial")) == [hevc] && web.videos(web.target) == [hevc.prefix(hevc.count / 2)],
      "another file under the video's name neither replaces nor deletes the original")
  }
  try await inCloud("combined", combined: true) { web in
    try web.item("a.png", hevc, cloud: standard, ms: 60_501)
    try await web.save(["a.png"], "Combined")
    for pass in 1...2 {
      await web.store.refresh(web.c)
      let text =
        (try? String(contentsOf: web.target.appendingPathComponent(web.topic.combinedFile), encoding: .utf8)) ?? ""
      expect(
        web.videos(web.target) == [hevc] && text.contains("[![Video") && web.library.parkedItems.isEmpty,
        "a combined file links the original, pass \(pass): \(text)")
    }
  }
  try await inCloud("unreadable") { web in
    try web.item("a.png", hevc, cloud: standard, ms: 60_501)
    try await web.save(["a.png"], "Locked")
    guard let local = web.library.videoJobs().first?.0.appendingPathComponent("local") else {
      return expect(false, "the original waits in the job")
    }
    try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: local.path)
    await web.store.refresh(web.c)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: local.path)
    expect(web.store.lastError != nil, "an unreadable original is reported")
    web.clock = web.clock.addingTimeInterval(4000)
    await web.store.refresh(web.c)
    expect(web.videos(web.target) == [hevc], "and placed once it can be read")
  }
  finish("PASS: an unreadable or partly copied original is neither deleted nor taken for done")

  // Marker for the upload that comes with the web's new limits.
  try await inCloud("marker") { web in
    try web.item("a.png", hevc, cloud: standard, ms: 60_501)
    try web.item("b.png", hevc, cloud: standard)
    let id = try await web.save(["b.png", "a.png"], "Held")
    await web.store.refresh(web.c)
    await web.store.refresh(web.c)
    // As after a relaunch: from the disk only.
    let vault = CloudMemoryVault()
    vault.value = web.c
    let later = CloudLibrary(queue: web.library.queue, vault: vault, endpoint: CloudEndpoint(web.c.endpoint)!)
    guard let (directory, job) = later.videoJobs().first else { return expect(false, "a held video leaves a marker") }
    let files = try fm.contentsOfDirectory(atPath: directory.path)
    expect(
      job.sessionID.uuidString.lowercased() == id && job.heldVideos == [2] && job.originals == .onDisk
        && files == ["job.json"] && later.pendingCount == 0, "session and item, without files: \(files) \(job)")
    let base = try Topics.checkedDestination(web.target.path)
    let record = SessionIndex.shared.cloud(job.sessionID, base: base)!
    let position = record.shas!.firstIndex(of: job.manifest.images[1].sha256)!
    let original = assetVideoFiles(web.target.appendingPathComponent("assets"), record.images[position])[0]
    expect((try? Data(contentsOf: original)) == hevc, "the original is found by the image's hash")
    web.order = []
    await web.store.refresh(web.c)
    await web.store.refresh(web.c)
    expect(later.videoJobs().isEmpty, "the marker leaves with its session")
  }
  finish("PASS: a video the web did not take leaves a marker with its session and item until the session is gone")

  // Outbox of an older version of the app, purge of a trashed session.
  try await inCloud("version") { web in
    try web.item("a.png", hevc)
    web.library.connection = web.c
    try web.library.enqueue(
      Draft(images: ["a.png"], comment: "", title: "New", topic: web.topic), root: web.shots, folders: [web.topic])
    try cloudFixturePNG(0.95).write(to: web.shots.appendingPathComponent("plain.png"))
    try web.library.enqueue(
      Draft(images: ["plain.png"], comment: "", title: "Plain", topic: web.topic), root: web.shots,
      folders: [web.topic])
    let versions = Dictionary(
      uniqueKeysWithValues: web.library.jobs().map { ($0.1.manifest.title, $0.1.schemaVersion) })
    expect(versions == ["New": 2, "Plain": 1], "an older app refuses only jobs with originals: \(versions)")
  }
  try await inCloud("purge") { web in
    try web.item("a.png", hevc, cloud: standard, ms: 60_501)
    let id = try await web.save(["a.png"], "Purged")
    await web.store.refresh(web.c)
    web.trashed = [id]
    await web.store.refresh(web.c)
    let trash = web.target.appendingPathComponent(".trash/assets")
    expect(web.videos(trash) == [hevc], "the original goes to .trash with its poster")
    web.order = []
    await web.store.refresh(web.c)
    let left = (try? fm.contentsOfDirectory(atPath: trash.path)) ?? []
    expect(left.isEmpty, "a purged session leaves nothing in .trash: \(left)")
  }
  finish(
    "PASS: an older app refuses an outbox job with originals and leaves it alone; purging a session takes its original along"
  )

  try await recordingFailureTests(root: root, expect: expect)
  finish(
    "PASS: a failed writer stops the recording with a message and keeps the playable video; a crash leaves a readable original; the last frame of the cloud version is not lost"
  )
}

@MainActor private func recordingFailureTests(root: URL, expect: (Bool, String) -> Void) async throws {
  func output(_ name: String) -> URL { root.appendingPathComponent(name) }
  var reported = 0
  // The original's writer fails in the middle, the cloud version is healthy.
  let broken = try? await syntheticRecording(
    output("broken.mp4"), cloud: output("broken.cloud.mp4"), width: 640, height: 400, frames: 240, rate: 60,
    breakAt: 120, onFailure: { _ in reported += 1 })
  try await Task.sleep(nanoseconds: 100_000_000)
  expect(reported == 1, "the failure is reported once: \(reported)")
  expect(broken?.failure != nil, "the result says that the recording is incomplete")
  if let broken {
    let facts = try VideoFacts(broken.video)
    expect(facts.seconds > 1.5, "the cloud file is kept instead: \(facts)")
    let poster = output("broken.png")
    try storeRecording(broken, poster: poster)
    expect(readVideoInfo(videoSidecars(poster)[1])?.width == Int(facts.size.0), "with its own size")
  } else {
    expect(false, "a playable video is kept")
  }
  // A crash: the original so far is readable; a finished file has a normal index.
  let crashed = try await syntheticRecorder(
    output("crash.mp4"), cloud: output("crash.cloud.mp4"), width: 640, height: 400, frames: 100, rate: 4)
  try await Task.sleep(nanoseconds: 300_000_000)
  try fm.copyItem(at: output("crash.mp4"), to: output("left.mp4"))
  let left = AVURLAsset(url: output("left.mp4")).tracks(withMediaType: .video).first?.timeRange.duration.seconds ?? 0
  expect(left > 9, "a crash leaves a readable original: \(left)")
  let whole = try await crashed.finish()
  for file in [whole.video, whole.cloud!] {
    let boxes = try topBoxes(file)
    expect(boxes.contains("moov") && !boxes.contains("moof"), "no fragments in a finished file: \(boxes)")
  }
  // The encoder of the cloud version is busy when the last change comes.
  let encoder = try CloudVideoEncoder(output: output("busy.mp4"), width: 3840, height: 2160, realTime: true)
  let dark = pixelBuffer(width: 3840, height: 2160, luma: 40)
  var count = 0
  while try encoder.isReady(), count < 900 {
    try encoder.append(dark, at: CMTime(value: CMTimeValue(count), timescale: 30))
    count += 1
  }
  expect(count < 900, "the encoder gets busy")
  try encoder.append(
    pixelBuffer(width: 3840, height: 2160, luma: 220), at: CMTime(value: CMTimeValue(count), timescale: 30))
  try await encoder.finish(at: CMTime(value: CMTimeValue(count + 1), timescale: 30))
  let reader = AVAssetImageGenerator(asset: AVURLAsset(url: output("busy.mp4")))
  reader.requestedTimeToleranceBefore = .zero
  reader.requestedTimeToleranceAfter = .zero
  let last = try reader.copyCGImage(
    at: CMTime(value: CMTimeValue(count * 2 + 1), timescale: 60), actualTime: nil)
  var pixel = [UInt8](repeating: 0, count: 4)
  CGContext(
    data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.draw(last, in: CGRect(x: 0, y: 0, width: 1, height: 1))
  expect(pixel[0] > 150, "the last frame is written after the wait: \(pixel[0])")
  // A key frame that cannot be written does not take the video down.
  var framed = try await syntheticRecording(
    output("frames.mp4"), cloud: nil, width: 640, height: 400, frames: 30, rate: 30)
  // Wider than PNG encoding takes.
  let wide = CGImage(
    width: 2_000_000, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8_000_000,
    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
    provider: CGDataProvider(data: Data(count: 8_000_000) as CFData)!, decode: nil, shouldInterpolate: false,
    intent: .defaultIntent)!
  framed.frames.append((ms: 900, image: wide))
  let poster = output("frames.png")
  try? storeRecording(framed, poster: poster)
  expect(
    fm.fileExists(atPath: videoSidecars(poster)[0].path)
      && readVideoInfo(videoSidecars(poster)[1])?.frames.count == framed.frames.count - 1,
    "a failed key frame keeps the video")
}

/// Names of the top-level boxes of an MP4.
private func topBoxes(_ url: URL) throws -> [String] {
  let data = try Data(contentsOf: url)
  var names: [String] = []
  var at = 0
  while at + 16 <= data.count {
    func number(_ range: Range<Int>) -> Int { data[range].reduce(0) { $0 << 8 | Int($1) } }
    names.append(String(decoding: data[at + 4..<at + 8], as: UTF8.self))
    let size = number(at..<at + 4)
    let length = size == 1 ? number(at + 8..<at + 16) : size
    guard length >= 8 else { break }
    at += length
  }
  return names
}
