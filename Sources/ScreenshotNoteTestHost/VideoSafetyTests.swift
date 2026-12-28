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
  /// `data.video` of /me; nil = a web before ADR 0009.
  var limits: [String: Any]?
  static let limits: [String: Any] = [
    "max_bytes": 335_544_320, "part_bytes": 65_536, "max_duration_ms": 600_500, "max_side": 1920, "max_fps": 60,
    "max_frames": 30, "elements_max_bytes": 16_777_216, "elements_max_frames": 8000,
  ]
  /// Uploads in parts: `web/lib/video-upload.ts` and `video_upload_command` of the web.
  struct Upload {
    let id = UUID().uuidString.lowercased()
    var session: String, index: Int
    var sha256: String, bytes: Int, partBytes: Int
    var parts: [Int: Data] = [:]
    var state = "receiving"
    var count: Int { (bytes + partBytes - 1) / partBytes }
    var json: [String: Any] {
      [
        "id": id, "state": state, "part_bytes": partBytes, "parts": count, "received": parts.keys.sorted(),
        "expires_at": "2026-12-22T10:00:00Z",
      ]
    }
  }
  var uploads: [Upload] = []
  /// Images whose video the web shows as on its way.
  var pending = Set<String>()
  /// Answer instead of the web's own (`before`), or in place of the one it already acted on (`after`, a lost response).
  var before: (_ method: String, _ path: String) -> (Int, String)? = { _, _ in nil }
  var after: (_ method: String, _ path: String) -> (Int, String)? = { _, _ in nil }
  /// The web takes the next manifest, but its answer is lost; from then on it refuses another one, like the real one.
  var loseManifest = false
  var strictManifests = false
  var refusedManifests: [Data] = []
  /// How many times /complete answers that the check still runs.
  var verifying = 0
  /// Attachments the Mac downloaded, as "1/video".
  var downloads: [String] = []
  /// Every request that changes something, as "PUT 1/video".
  var requests: [String] = []
  var media: [String: Any] = ["duration_ms": 1000, "width": 640, "height": 400]
  var offline = false
  var clock = Date()
  final class Gate: @unchecked Sendable { var paused = false }
  let gate = Gate()
  private(set) var store: CloudFolders!
  private(set) var library: CloudLibrary!
  private(set) var topic: Topic!
  private(set) var restore: () -> Void = {}
  /// Local folders of the Mac, for a move to the cloud.
  var local: [Topic] = []
  var subfolders: [[String: Any]] = []
  private var tint: CGFloat = 0.1
  /// Background work of a finished scenario may still ask its web.
  private static var alive: [VideoCloud] = []

  init(root: URL, combined: Bool = false, mapped: Bool = true) async throws {
    self.root = root
    target = root.appendingPathComponent("cloud")
    shots = root.appendingPathComponent("shots")
    try fm.createDirectory(at: shots, withIntermediateDirectories: true)
    let previousIndex = SessionIndex.shared
    SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
    let uninstall = ReviewStub.install()
    defer { Self.alive.append(self) }
    restore = {
      uninstall()
      SessionIndex.shared = previousIndex
    }
    let c = c
    let folderID = UUID()
    // Discarding an item tells the web in the background, maybe after the test ended.
    ReviewStub.handler = { [weak self] in self?.answer($0, $1, $2) ?? (503, [:] as [String: Any]) }
    store = CloudFolders(
      file: root.appendingPathComponent("folders.json"), connection: { c }, localTopics: { [] },
      request: { [unowned self] _, path, _, _ in
        if path == "/api/v1/me" { return try self.me() }
        if path == "/api/v1/folders" {
          return try JSONSerialization.data(withJSONObject: [
            "data": [
              [
                "id": folderID.uuidString, "name": "Videa", "revision": "1", "combined": combined,
                "subfolders_revision": String(self.subfolders.count + 1), "subfolders": self.subfolders,
              ]
            ]
          ])
        }
        return try self.download(path)
      },
      send: { [unowned self] _, path, _, _, body in
        guard path.hasSuffix("/subfolders") else { throw CloudFailure("unexpected " + path, status: 400) }
        let sent = json(body)
        self.subfolders.append([
          "id": sent["id"]!, "folder_id": folderID.uuidString, "parent_id": sent["parent_id"] ?? NSNull(),
          "name": sent["name"]!, "revision": "1",
        ])
        var answer = self.subfolders.last!
        answer["subfolders_revision"] = String(self.subfolders.count + 1)
        return try JSONSerialization.data(withJSONObject: ["data": answer])
      }, pending: { _ in false }, storedLocal: { [unowned self] in self.local },
      saveLocal: { [unowned self] in self.local = $0 }, recycle: { try fm.removeItem(at: $0) })
    await store.refresh(c)
    if mapped { try store.setFolder(store.topics[0], path: target.path) }
    topic = store.topics[0]
    let vault = CloudMemoryVault()
    vault.value = c
    library = CloudLibrary(
      queue: root.appendingPathComponent("outbox"), vault: vault, endpoint: CloudEndpoint(c.endpoint)!,
      now: { [unowned self] in self.clock }, recycle: { try fm.removeItem(at: $0) })
    library.folderInfo = { [unowned self] in self.store.folderInfo($0) }
    library.isStopped = { [unowned self] in self.store.isStopped(folder: $0, session: $1) }
    library.onVideoStaysLocal = { _, _, _ in }
    library.savedVideo = { [unowned self] in self.store.savedVideo($0, image: $1) }
    library.videoWait = { _ in }
    library.encodingPause = { [gate] in gate.paused ? .lowPower : nil }
    store.outbox = library
  }
  private func answer(_ method: String, _ path: String, _ body: Data) -> (Int, Any) {
    let parts = path.split(separator: "/").map(String.init)
    if path == "/api/v1/me" { return (200, (try? me()) ?? Data()) }
    if parts.count >= 4, parts[2] == "sessions" {
      if method == "GET", parts.count != 9 {
        do { return (200, try download(path)) } catch {
          let failure = error as! CloudFailure
          return (failure.status, ["error": ["code": failure.code?.rawValue ?? "service_unavailable"]])
        }
      }
      if method != "GET" { requests.append(method + " " + parts.dropFirst(5).joined(separator: "/")) }
      func refused(_ answer: (Int, String)) -> (Int, Any) { (answer.0, ["error": ["code": answer.1]]) }
      if let answer = before(method, path) { return refused(answer) }
      if parts[4...].first == "pending-videos", parts.count == 6 {
        guard limits?["pending"] as? Bool == true else { return failure(404, "not_found") }
        if method == "PUT" { pending.insert(parts[5]) } else { pending.remove(parts[5]) }
        return (200, ["data": ["pending": method == "PUT"]])
      }
      if method == "PATCH", parts.count == 4 {
        manifests[parts[3]]?.merge(json(body)) { $1 }
        return (200, ["data": [:]])
      }
      let result = parts.count >= 8 ? chunk(method, parts, body, ReviewStub.headers[path] ?? [:]) : nil
      let answer = result ?? attachment(method, path, parts, body)
      return after(method, path).map(refused) ?? answer
    }
    guard parts.count >= 4, parts[2] == "uploads" else { return (404, ["error": ["code": "not_found"]]) }
    let id = parts[3]
    if parts.count == 4 && method == "PUT" {
      if strictManifests, let there = manifests[id], there as NSDictionary != json(body) as NSDictionary {
        refusedManifests.append(body)
        return (409, ["error": ["code": "job_conflict"]])
      }
      manifests[id] = json(body)
      if loseManifest {
        (loseManifest, strictManifests) = (false, true)
        order.append(id)
        return (503, ["error": ["code": "service_unavailable"]])
      }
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
  private func me() throws -> Data {
    var me = json(try cloudFixtureMe(c.ownerID!))["data"] as! [String: Any]
    if let limits { me["video"] = limits }
    return try JSONSerialization.data(withJSONObject: ["data": me])
  }
  private func failure(_ status: Int, _ code: String) -> (Int, Any) { (status, ["error": ["code": code]]) }
  private func attachment(_ method: String, _ path: String, _ parts: [String], _ body: Data) -> (Int, Any) {
    let slot = parts[3] + "/" + parts[5] + "/", kind = parts[6], headers = ReviewStub.headers[path] ?? [:]
    if method == "DELETE" {
      // Like the web: a position past the end is 404, an attachment that is not there is not an error.
      let count = (manifests[parts[3]]?["images"] as? [Any])?.count ?? 0
      guard (1...max(count, 1)).contains(Int(parts[5]) ?? 0), count > 0 else { return failure(404, "not_found") }
      if let bound = headers["x-video-sha256"], attachments[slot + "video"].map({ sessionFingerprint($0.0) }) != bound {
        return failure(409, "job_conflict")
      }
      return (200, ["data": ["deleted": attachments.removeValue(forKey: slot + kind) == nil ? 0 : 1]])
    }
    if let status = refuse(path) { return failure(status, "internal") }
    guard headers["x-bytes"] == String(body.count), headers["x-sha256"] == sessionFingerprint(body) else {
      return failure(400, "invalid_parameters")
    }
    if !["context", "har", "video"].contains(kind) {
      guard let bound = headers["x-video-sha256"] else { return failure(400, "invalid_parameters") }
      guard let video = attachments[slot + "video"]?.0, sessionFingerprint(video) == bound else {
        return failure(409, "job_conflict")
      }
    }
    let size = [media["width"] as! Int, media["height"] as! Int]
    if limits == nil, ["overlay", "annotations"].contains(kind) { return failure(404, "not_found") }
    if kind == "overlay" {
      guard body.count <= 4 << 20, let image = NSBitmapImageRep(data: body),
        [image.pixelsWide, image.pixelsHigh] == size
      else { return failure(400, "invalid_parameters") }
    } else if kind == "annotations" {
      guard let file = try? VideoAnnotations(data: body), [file.video.width, file.video.height] == size,
        file.clicks == nil || limits?["clicks"] as? Bool == true
      else {
        return failure(400, "invalid_parameters")
      }
    } else if kind == "video" {
      replaceVideo(slot, body, headers)
      return (200, ["data": ["confirmed": true]])
    }
    attachments[slot + kind] = (body, headers)
    return (200, ["data": ["confirmed": true]])
  }
  /// A new video takes everything bound to the previous one with it.
  private func replaceVideo(_ slot: String, _ mp4: Data, _ headers: [String: String]) {
    for key in attachments.keys where key.hasPrefix(slot) && !key.hasSuffix("/context") && !key.hasSuffix("/har") {
      attachments[key] = nil
    }
    attachments[slot + "video"] = (mp4, headers)
  }
  private func chunk(_ method: String, _ parts: [String], _ body: Data, _ headers: [String: String]) -> (Int, Any) {
    let session = parts[3], index = Int(parts[5])!, slot = "\(session)/\(index)/"
    guard limits != nil, parts[6] == "video", parts[7] == "uploads", order.contains(session) else {
      return failure(404, "not_found")
    }
    if parts.count == 8 {
      let request = json(body)
      guard let sha = request["sha256"] as? String, let bytes = request["bytes"] as? Int else {
        return failure(400, "invalid_parameters")
      }
      if let video = attachments[slot + "video"]?.0, sessionFingerprint(video) == sha {
        return (200, ["data": ["state": "confirmed"]])
      }
      if let open = uploads.first(where: {
        $0.session == session && $0.index == index && $0.sha256 == sha && $0.bytes == bytes
      }) {
        return (200, ["data": open.json])
      }
      uploads.removeAll { $0.session == session && $0.index == index }
      guard uploads.count < 3 else { return failure(429, "rate_limited") }
      let upload = Upload(
        session: session, index: index, sha256: sha, bytes: bytes, partBytes: limits!["part_bytes"] as! Int)
      uploads.append(upload)
      return (201, ["data": upload.json])
    }
    let found = uploads.firstIndex { $0.id == parts[8] && $0.session == session && $0.index == index }
    if method == "DELETE" {
      if let found { uploads.remove(at: found) }
      return (200, ["data": ["cancelled": true]])
    }
    guard let found else { return failure(404, "not_found") }
    if method == "GET" { return (200, ["data": uploads[found].json]) }
    if parts.count == 11, let part = Int(parts[10]) {
      let upload = uploads[found]
      let size = part < upload.count ? upload.partBytes : upload.bytes - (upload.count - 1) * upload.partBytes
      guard (1...upload.count).contains(part), headers["Content-Type"] == "application/octet-stream",
        headers["x-bytes"] == String(size), body.count == size
      else { return failure(400, "invalid_parameters") }
      guard headers["x-sha256"] == sessionFingerprint(body), upload.parts[part].map({ $0 == body }) != false else {
        return failure(409, "job_conflict")
      }
      uploads[found].parts[part] = body
      return (upload.parts[part] == nil ? 201 : 200, ["data": ["received": true]])
    }
    let upload = uploads[found]
    guard upload.parts.count == upload.count else { return failure(409, "upload_incomplete") }
    if verifying > 0 {
      verifying -= 1
      uploads[found].state = "verifying"
      return (202, ["data": uploads[found].json])
    }
    let mp4 = upload.parts.sorted { $0.key < $1.key }.reduce(into: Data()) { $0 += $1.value }
    uploads.remove(at: found)
    guard sessionFingerprint(mp4) == upload.sha256 else { return failure(422, "invalid_video") }
    replaceVideo(slot, mp4, [:])
    return (201, ["data": ["state": "confirmed"]])
  }
  /// Kind whose content arrives damaged.
  var corrupt: String?
  /// An image deleted on the web: the next ones move down with everything they have, also open uploads.
  func deleteFirstImage() {
    let id = order.last!
    var manifest = manifests[id]!
    manifest["images"] = Array((manifest["images"] as! [Any]).dropFirst())
    manifest["captions"] = Array((manifest["captions"] as! [Any]).dropFirst())
    manifests[id] = manifest
    func moved(_ key: String) -> String? {
      let parts = key.split(separator: "/").map(String.init)
      guard parts[0] == id, let index = Int(parts[1]) else { return key }
      return index == 1 ? nil : ([id, String(index - 1)] + parts.dropFirst(2)).joined(separator: "/")
    }
    images = Dictionary(uniqueKeysWithValues: images.compactMap { item in moved(item.key).map { ($0, item.value) } })
    attachments = Dictionary(
      uniqueKeysWithValues: attachments.compactMap { item in moved(item.key).map { ($0, item.value) } })
    uploads = uploads.compactMap { upload in
      guard upload.session == id else { return upload }
      var upload = upload
      upload.index -= 1
      return upload.index == 0 ? nil : upload
    }
  }
  /// The version of a session changes with every image and attachment, like updated_at on the web.
  private func version(_ id: String) -> String {
    "t\((manifests[id]?["images"] as? [Any])?.count ?? 0)"
      + sessionFingerprint(
        Data(
          (attachments.filter { $0.key.hasPrefix(id) }.map { $0.key + sessionFingerprint($0.value.0) }.sorted()
            + [manifests[id]?["comment"] as? String ?? ""]).joined().utf8))
  }
  private func download(_ path: String) throws -> Data {
    if offline { throw CloudFailure("down", status: 503) }
    let parts = path.split(separator: "/").map(String.init)
    if path.contains("?") {
      let bin = path.contains("state=trashed")
      return try JSONSerialization.data(withJSONObject: [
        "data": order.filter { trashed.contains($0) == bin }.map {
          [
            "id": $0, "updated_at": version($0), "trashed_at": bin ? "2026-12-21T11:00:00Z" as Any : NSNull(),
            "subfolder_id": manifests[$0]?["subfolder_id"] ?? NSNull(), "location_revision": "1",
          ]
        }, "pagination": ["has_more": false],
      ])
    }
    let id = parts[3]
    guard order.contains(id), let manifest = manifests[id] else {
      throw CloudFailure("gone", status: 404, code: .notFound)
    }
    if path.contains("/images/") { return images[id + "/" + parts[5]]! }
    if let corrupt, path.hasSuffix("/" + corrupt) { return Data([9]) }
    if path.contains("/attachments/") {
      downloads.append(parts[5] + "/" + parts[6])
      return attachments[id + "/" + parts[5] + "/" + parts[6]]!.0
    }
    let base = "/api/v1/sessions/" + id
    func files(_ index: Int) -> [[String: Any]] {
      attachments.filter { $0.key.hasPrefix(id + "/\(index)/") }.map { key, value in
        let kind = String(key.split(separator: "/").last!)
        let media: [String: Any] =
          kind == "video"
          ? self.media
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
        "images": list, "subfolder_id": manifest["subfolder_id"] ?? NSNull(), "location_revision": "1",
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
    await library.videoTask?.value
    return id.uuidString.lowercased()
  }
  /// The periodic pass: waiting videos of the outbox to their end.
  func tick(after seconds: TimeInterval = 0) async {
    clock = clock.addingTimeInterval(seconds)
    await library.sync()
    library.sendPendingVideos()
    await finishVideos()
  }
  /// Until nothing is being sent or computed; a paused encoder is not waited for.
  func finishVideos() async {
    while let task = library.videoTask ?? (gate.paused ? nil : library.encodeTask) { await task.value }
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
  func inCloud(
    _ name: String, combined: Bool = false, mapped: Bool = true, _ body: @MainActor (VideoCloud) async throws -> Void
  ) async throws {
    let web = try await VideoCloud(root: root.appendingPathComponent(name), combined: combined, mapped: mapped)
    defer { web.restore() }
    do { try await body(web) } catch { problems.append("\(name): \(error)") }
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
    // Its annotations cannot be drawn into the cloud version.
    try Data([1, 2, 3]).write(to: videoSidecars(jobVideo(directory, 1))[3])
    web.gate.paused = false
    await web.tick()
    expect(web.sent(id).contains("2/video"), "a bad video does not block the other one: \(web.sent(id))")
    expect(web.library.lastError != nil && web.library.pendingCount == 1, "a failed encoding is visible")
    for _ in 1...3 { await web.tick(after: 4000) }
    let item = web.parked("Broken")
    expect(item?.reason != nil, "after three failures the job is parked with a reason")
    if let item { try fm.removeItem(at: videoSidecars(jobVideo(item.url, 1))[3]) }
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

  // The web shows a video that is still being prepared here.
  for supported in [true, false] {
    try await inCloud("pending-\(supported)") { web in
      web.limits = VideoCloud.limits
      if supported { web.limits?["pending"] = true }
      web.gate.paused = true
      try web.item("a.png", hevc)
      try web.item("b.png", hevc)
      let id = try await web.save(["a.png", "b.png"], "Waiting", synced: false)
      let shas = web.library.videoJobs()[0].1.manifest.images.map(\.sha256)
      expect(web.pending == (supported ? Set(shas) : []), "announced after the commit: \(web.requests)")
      await web.library.sync()
      web.library.sendPendingVideos()
      await web.library.videoTask?.value
      expect(web.requests.filter { $0.hasPrefix("PUT ") }.count == (supported ? 2 : 0), "only once: \(web.requests)")
      web.before = { method, path in method == "POST" && path.contains("/1/video") ? (422, "invalid_video") : nil }
      web.gate.paused = false
      await web.tick()
      expect(web.sent(id).contains("2/video"), "the other one arrives: \(web.sent(id))")
      expect(!web.pending.contains(shas[0]), "a refused video is not announced any more: \(web.requests)")
      expect(
        web.requests.contains("DELETE " + shas[0]) == supported && !web.requests.contains("DELETE " + shas[1]),
        "only the refused one is taken back: \(web.requests)")
    }
  }
  try await inCloud("pending-stopped") { web in
    web.limits = VideoCloud.limits
    web.limits?["pending"] = true
    web.gate.paused = true
    try web.item("a.png", hevc)
    try await web.save(["a.png"], "Ended", synced: false)
    expect(web.pending.count == 1, "announced: \(web.requests)")
    web.library.isStopped = { _, _ in true }
    await web.tick()
    expect(web.pending.isEmpty, "stopped sync takes it back: \(web.requests)")
    web.gate.paused = false
  }
  // The video ends while the web is still answering its announcement.
  for refused in [true, false] {
    try await inCloud("pending-late-\(refused)") { web in
      web.limits = VideoCloud.limits
      web.limits?["pending"] = true
      web.gate.paused = true
      try web.item("a.png", hevc)
      web.before = { method, path in
        guard method == "PUT", path.contains("/pending-videos/") else { return nil }
        for (directory, _) in web.library.videoJobs() {
          if refused {
            web.library.refusedVideos["video:\(directory.lastPathComponent):1"] = "refused"
          } else {
            try? fm.removeItem(at: directory)
          }
        }
        return nil
      }
      try await web.save(["a.png"], "Late", synced: false)
      expect(web.requests.contains { $0.hasPrefix("PUT ") }, "announced: \(web.requests)")
      expect(web.pending.isEmpty, "the mark stays without a video (\(refused)): \(web.requests)")
      web.library.refusedVideos = [:]
      web.gate.paused = false
    }
  }
  finish("PASS: the web knows about a video on its way until it arrives, is refused or its sync stops")

  // Placing next to the downloaded image.
  try await inCloud("partial") { web in
    web.refuse = { $0.hasSuffix("/video") ? 503 : nil }
    try web.item("a.png", hevc, cloud: standard)
    let id = try await web.save(["a.png"], "Partial")
    await web.store.refresh(web.c)
    let record = SessionIndex.shared.cloud(UUID(uuidString: id)!, base: try Topics.checkedDestination(web.target.path))!
    let file = assetVideoFiles(web.target.appendingPathComponent("assets"), record.images[0])[0]
    // As if the app had ended while copying: the job does not know that the original is placed.
    try hevc.prefix(hevc.count / 2).write(to: file)
    try web.library.updateVideoJob(web.library.videoJobs()[0].0) { $0.originals = .keep }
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

  // Everything a job holds is saved, or the job stays.
  try await inCloud("several") { web in
    try web.item("a.png", standard)
    try web.item("b.png", hevc, cloud: standard, ms: 60_501)
    web.trashed = [try await web.save(["a.png", "b.png"], "Several")]
    await web.store.refresh(web.c)
    let got = try web.exported(web.parked("Several"))
    expect(got.count == 2 && got.contains(hevc) && got.contains(standard), "sent videos are saved too: \(got.count)")
    expect(web.parked("Several") == nil, "a completely saved job is gone")
  }
  try await inCloud("signedout") { web in
    let policies = CloudContextPolicies.defaults
    CloudContextPolicies.defaults = UserDefaults(suiteName: "sn-test-" + UUID().uuidString)!
    defer { CloudContextPolicies.defaults = policies }
    var policy = ContextPolicy()
    policy.includeBodies = true
    CloudContextPolicies.set(policy, for: web.topic.cloudFolderID!)
    web.gate.paused = true
    try web.item("a.png", hevc, cloud: standard)
    try web.item("b.png", hevc)
    for name in ["a.png", "b.png"] {
      let sides = contextSidecars(web.shots.appendingPathComponent(name))
      try Data(#"{"format":"screenshot-note-context","version":1,"page":{"url":"https://app.test/x"}}"#.utf8).write(
        to: sides[0])
      try Data(#"{"log":{"entries":[{"request":{"postData":{"text":"body"}}}]}}"#.utf8).write(to: sides[1])
    }
    let id = try await web.save(["a.png", "b.png"], "Left", synced: false)
    expect(web.sent(id).contains("1/video") && web.sent(id).contains("2/har"), "the ready video is sent")
    web.library.connection = nil
    let item = web.parked("Left")
    // One of its files is gone: the rest is saved and the job stays.
    let lost = item!.url.appendingPathComponent("local/1.png.mp4")
    try? fm.moveItem(at: lost, to: web.root.appendingPathComponent("lost"))
    expect((try? web.exported(item)) == nil && web.parked("Left") != nil, "an incomplete save keeps the job")
    try? fm.moveItem(at: web.root.appendingPathComponent("lost"), to: lost)
    let folder = web.root.appendingPathComponent("saved")
    try web.library.saveParkedLocally(item!, to: folder)
    let names = try fm.contentsOfDirectory(atPath: folder.appendingPathComponent("assets").path)
    expect(
      web.videos(folder).count == 2 && web.videos(folder).contains(hevc)
        && names.filter { $0.hasSuffix(".context.json") }.count == 2
        && names.filter { name in
          name.hasSuffix(".har")
            && (try? String(contentsOf: folder.appendingPathComponent("assets/" + name), encoding: .utf8))?.contains(
              "postData") == true
        }.count == 2,
      "both videos and the page context are saved: \(names)")
    web.gate.paused = false
  }
  finish(
    "PASS: Save Locally returns all videos and page context of a job, also those already sent; otherwise the job stays")

  // One outcome for a video the web rejects.
  try await inCloud("rejected") { web in
    var told: [String] = []
    web.library.onVideoStaysLocal = { index, title, _ in told.append("\(title) \(index)") }
    web.refuse = { $0.hasSuffix("/video") ? 400 : nil }
    try web.item("a.png", hevc, cloud: standard)
    try await web.save(["a.png"], "Live")
    try web.item("b.png", standard)
    try await web.save(["b.png"], "Plain")
    await web.tick(after: 4000)
    try web.item("c.png", hevc)
    try await web.save(["c.png"], "Later")
    await web.tick(after: 4000)
    for _ in 1...2 { await web.store.refresh(web.c) }
    let placed = web.videos(web.target)
    expect(
      placed.count == 3 && placed.filter { $0 == hevc }.count == 2 && placed.contains(standard),
      "rejected videos lie next to their notes: \(placed.count)")
    expect(
      web.library.parkedItems.isEmpty && told.sorted() == ["Later 1", "Live 1", "Plain 1"]
        && web.library.videoJobs().allSatisfy { $0.1.heldVideos == [1] } && web.library.videoJobs().count == 3,
      "with a message and a marker: \(told) \(web.library.parkedItems.map(\.title))")
    // A crash while its original was being put aside left some of the files.
    try web.item("e.png", standard)
    try web.library.enqueue(
      Draft(images: ["e.png"], comment: "", title: "Interrupted", topic: web.topic), root: web.shots,
      folders: [web.topic])
    let half = videoSidecars(jobVideo(web.library.jobs()[0].0, 1))
    try fm.createDirectory(at: half[1], withIntermediateDirectories: true)
    try Data([1]).write(to: half[1].appendingPathComponent("1.png"))
    await web.tick(after: 4000)
    for _ in 1...2 { await web.store.refresh(web.c) }
    expect(
      web.library.jobs().isEmpty && web.videos(web.target).count == 4 && told.last == "Interrupted 1",
      "an interrupted rejection is finished: \(web.library.lastError ?? "")")
    try web.item("d.png", standard)
    try await web.save(["d.png"], "Only", synced: false)
    await web.tick(after: 4000)
    expect(try web.exported(web.parked("Only")) == [standard], "without a folder the only copy is parked")
  }
  finish(
    "PASS: a video rejected by the web ends the same way whenever it was encoded: next to its note, with a marker and a message"
  )

  // Adding to a note edited by hand.
  try await inCloud("edited") { web in
    try cloudFixturePNG(0.95).write(to: web.shots.appendingPathComponent("p.png"))
    let id = UUID(uuidString: try await web.save(["p.png"], "Edited"))!
    await web.store.refresh(web.c)
    let base = try Topics.checkedDestination(web.target.path)
    let record = SessionIndex.shared.cloud(id, base: base)!
    let note = URL(fileURLWithPath: record.file)
    let own = try String(contentsOf: note, encoding: .utf8) + "\nmy own line\n"
    try own.write(to: note, atomically: true, encoding: .utf8)
    try web.item("v.png", hevc, cloud: standard)
    try web.library.enqueue(
      Draft(images: ["p.png", "v.png"], comment: "", title: "Edited", topic: web.topic), root: web.shots, sessionID: id,
      folders: [web.topic], base: record.shas!)
    await web.library.sync()
    for pass in 1...2 {
      await web.store.refresh(web.c)
      let copy = note.deletingPathExtension().path + "_cloud.md"
      let images = try fm.contentsOfDirectory(atPath: web.target.appendingPathComponent("assets").path).filter {
        $0.hasSuffix(".png")
      }
      expect(
        web.videos(web.target) == [hevc] && web.library.parkedItems.isEmpty && images.count == 2,
        "the added original is placed, pass \(pass): \(web.videos(web.target).map(\.count)) \(images)")
      expect(try String(contentsOf: note, encoding: .utf8) == own, "the edited note is not touched")
      expect((try? String(contentsOfFile: copy, encoding: .utf8))?.contains("[![Video") == true, "the copy links it")
    }
  }
  finish("PASS: a video added to a note edited by hand is placed next to its image and linked from the cloud copy")

  // Leftovers in the outbox.
  try await inCloud("move", mapped: false) { web in
    try web.item("a.png", hevc, cloud: standard, ms: 60_501)
    try web.library.enqueue(
      Draft(images: ["a.png"], comment: "", title: "Move", topic: web.topic), root: web.shots, folders: [web.topic],
      filesStay: true)
    await web.tick()
    for _ in 1...2 { await web.store.refresh(web.c) }
    expect(web.library.videoJobs().first?.1.heldVideos == [1], "an unfinished folder move keeps its marker")
    try web.store.setFolder(web.store.topics[0], path: web.target.path)
    await web.store.refresh(web.c)
    expect(web.library.videoJobs().count == 1, "the marker stays with the session")
    web.order = []
    for _ in 1...2 { await web.store.refresh(web.c) }
    expect(web.library.videoJobs().isEmpty, "and leaves with it")
  }
  // A local folder with recordings in subfolders (#233): every original stays with its note.
  try await inCloud("transfer", mapped: false) { web in
    let notes = web.root.appendingPathComponent("notes")
    let source = Topic(
      id: "local-videos", name: "Videa", detail: "", folder: notes.path, combined: false, combinedFile: "All.md")
    web.local = [source]
    let long = hevc + Data([0, 0, 0, 8]) + Data("free".utf8)
    try web.item("long.png", long, ms: 60_501)
    try web.item("short.png", hevc)
    for (name, subfolder) in [("long", "Bugs"), ("short", "Bugs/Detail")] {
      try fm.createDirectory(at: notes.appendingPathComponent(subfolder), withIntermediateDirectories: true)
      var draft = Draft(images: [name + ".png"], comment: "", title: name, topic: source)
      draft.subfolder = subfolder
      try finishSession(draft, root: web.shots, folders: [source])
    }
    var told: [String] = []
    web.library.onVideoStaysLocal = { _, title, _ in told.append(title) }
    let transfers = FolderTransfers(directory: web.root.appendingPathComponent("plans"))
    let done = try await transfers.move(source, to: web.topic, library: web.library, folders: web.store)
    expect(done && web.subfolders.count == 2, "the folder moves with its subfolders: \(web.subfolders)")
    await web.tick()
    for _ in 1...2 { await web.store.refresh(web.c) }
    @MainActor func id(_ title: String) -> String {
      web.manifests.first { $0.value["title"] as? String == title }?.key ?? ""
    }
    expect(web.sent(id("short")).contains("1/video"), "the short one is sent: \(web.sent(id("short")))")
    expect(told == ["long"] && web.sent(id("long")).isEmpty, "the long one stays with a message: \(told)")
    let bugs = notes.appendingPathComponent("Bugs")
    expect(
      web.videos(bugs.appendingPathComponent("Detail")) == [hevc] && web.videos(bugs).count == 2
        && web.videos(bugs).contains(long), "originals stay as recorded: \(web.videos(notes).map(\.count))")
    // Moved on the web to the root.
    for title in ["long", "short"] { web.manifests[id(title)]?["subfolder_id"] = nil }
    for _ in 1...2 { await web.store.refresh(web.c) }
    let assets = notes.appendingPathComponent("assets")
    expect(
      web.videos(bugs).isEmpty && web.videos(assets).count == 2 && web.videos(assets).contains(long)
        && web.videos(assets).contains(hevc) && web.store.lastError == nil,
      "originals go with their notes: \(web.videos(assets).map(\.count)) \(web.store.lastError ?? "")")
  }
  try await inCloud("unreadablejob") { web in
    try web.item("a.png", hevc, cloud: standard, ms: 60_501)
    try await web.save(["a.png"], "Unreadable")
    let directory = web.library.videoJobs()[0].0
    try Data("{".utf8).write(to: directory.appendingPathComponent("job.json"))
    await web.store.refresh(web.c)
    expect(
      web.library.legacyPendingCount == 1 && web.videos(directory).contains(hevc),
      "an unreadable job is counted and kept")
  }
  try await inCloud("crash") { web in
    try web.item("a.png", hevc, cloud: standard)
    try await web.save(["a.png"], "Crash")
    let directory = web.library.videoJobs()[0].0
    let before = web.root.appendingPathComponent("before")
    try fm.copyItem(at: directory, to: before)
    // Left by a crash while copying, and somebody else's hidden folder.
    let assets = web.target.appendingPathComponent("assets")
    let ours = assets.appendingPathComponent(".\(directory.lastPathComponent)-1/x.mp4")
    let foreign = assets.appendingPathComponent(".\(UUID().uuidString)/y")
    for file in [ours, foreign] {
      try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data([1]).write(to: file)
    }
    await web.store.refresh(web.c)
    expect(
      !fm.fileExists(atPath: ours.path) && fm.fileExists(atPath: foreign.path),
      "only the app's own unfinished copy goes")
    // A crash after placing, before the job was cleaned up.
    try fm.moveItem(at: before, to: directory)
    try web.library.updateVideoJob(directory) { $0.originals = .onDisk }
    await web.store.refresh(web.c)
    expect(
      web.videos(web.library.queue).isEmpty && web.videos(web.target) == [hevc], "a placed original is not kept twice")
  }
  try await inCloud("volume") { web in
    try web.item("a.png", hevc, cloud: standard, ms: 60_501)
    await web.store.refresh(web.c)
    try cloudFixturePNG(0.95).write(to: web.shots.appendingPathComponent("p.png"))
    try await web.save(["p.png"], "First")
    await web.store.refresh(web.c)
    try await web.save(["a.png"], "Waiting")
    try fm.moveItem(at: web.target, to: web.root.appendingPathComponent("away"))
    await web.store.refresh(web.c)
    expect(web.library.waitingOriginals == 1, "an original waiting for its folder is shown")
    try fm.moveItem(at: web.root.appendingPathComponent("away"), to: web.target)
    await web.store.refresh(web.c)
    expect(web.library.waitingOriginals == 0 && web.videos(web.target) == [hevc], "until it is placed")
  }
  finish(
    "PASS: markers survive an unfinished folder move, unreadable video jobs are counted, a crash leaves no second copy and a waiting original is shown"
  )

  try await keptRecordingTests(root: root.appendingPathComponent("kept"), small: small, expect: expect)
  finish(
    "PASS: a recording that cannot be added to a note is kept and shown; quitting waits for it; what a crash left becomes an unsaved note"
  )

  try await recordingFailureTests(root: root, expect: expect)
  finish(
    "PASS: a failed writer stops the recording with a message and keeps the playable video; a crash leaves a readable original; the last frame of the cloud version is not lost"
  )
}

@MainActor private func keptRecordingTests(root: URL, small: RecordingResult, expect: (Bool, String) -> Void)
  async throws
{
  let hevc = try Data(contentsOf: small.video)
  let app = AppDelegate()
  let recordings = root.appendingPathComponent("recordings")
  try fm.createDirectory(at: recordings, withIntermediateDirectories: true)
  var shown: [URL] = []
  func deliver(_ storage: URL) throws {
    var result = small
    result.cloud = nil
    result.video = recordings.appendingPathComponent(UUID().uuidString + ".mp4")
    try fm.copyItem(at: small.video, to: result.video)
    shown = []
    app.deliverRecording(.success(result), storage: storage, recordings: recordings) { video, _ in shown.append(video) }
  }
  func kept(_ what: String) {
    expect(shown.count == 1 && (try? Data(contentsOf: shown[0])) == hevc, "\(what): the video is kept and shown")
  }
  let broken = root.appendingPathComponent("broken")
  let missing = root.appendingPathComponent("missing")
  for folder in [broken, missing] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
  try Data("{".utf8).write(to: broken.appendingPathComponent("draft.json"))
  try stage(Draft(images: ["gone.png"], comment: ""), root: missing)
  try deliver(broken)
  kept("unreadable draft")
  try deliver(missing)
  kept("missing image")
  let open = root.appendingPathComponent("open")
  try fm.createDirectory(at: open, withIntermediateDirectories: true)
  app.composer = Composer(draft: Draft(images: [], comment: ""), root: open)
  try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: open.path)
  try deliver(broken)
  try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: open.path)
  app.composer = nil
  kept("folder that cannot be written")

  // Quitting: the recording is finished and delivered first.
  var replies: [Bool] = []
  app.replyToQuit = { replies.append($0) }
  app.recording.state = .finishing
  expect(app.applicationShouldTerminate(NSApplication.shared) == .terminateLater, "quitting waits for the recording")
  // A command from the CLI or Shortcuts meanwhile.
  var refused: CaptureOutcome?
  app.capture(full: true) { refused = $0 }
  expect(refused == .busy && app.isBusy, "a command is refused while quitting waits")
  app.recording.state = .idle
  try deliver(broken)
  kept("quitting")
  expect(replies == [true], "and goes on after the delivery: \(replies)")
  app.recordingMac = ["app": ["name": "Left"]]
  try deliver(broken)
  expect(replies.count == 1, "only once")

  // Leftovers on the next launch: a failed delivery, a crash while recording and a broken file.
  let left = root.appendingPathComponent("left")
  let unsaved = root.appendingPathComponent("unsaved")
  try fm.createDirectory(at: left, withIntermediateDirectories: true)
  try fm.moveItem(at: shown[0].deletingLastPathComponent(), to: left.appendingPathComponent(UUID().uuidString))
  let crashed = try await syntheticRecorder(
    root.appendingPathComponent("live.mp4"), cloud: root.appendingPathComponent("live.cloud.mp4"), width: 640,
    height: 400, frames: 100, rate: 4)
  try await Task.sleep(nanoseconds: 300_000_000)
  let name = UUID().uuidString
  for kind in [".mp4", ".cloud.mp4"] {
    try fm.copyItem(at: root.appendingPathComponent("live" + kind), to: left.appendingPathComponent(name + kind))
  }
  _ = try await crashed.finish()
  let live = try Data(contentsOf: left.appendingPathComponent(name + ".mp4"))
  let bad = UUID().uuidString + ".mp4"
  try Data([0, 0, 0, 8]).write(to: left.appendingPathComponent(bad))
  // Only the cloud version of this one can be played.
  let damaged = UUID().uuidString
  try Data([0, 0, 0, 8]).write(to: left.appendingPathComponent(damaged + ".mp4"))
  try live.write(to: left.appendingPathComponent(damaged + ".cloud.mp4"))
  // Finder showed the folder to the user, who put own files there.
  let holding = try fm.contentsOfDirectory(at: left, includingPropertiesForKeys: nil).first {
    $0.pathExtension.isEmpty
  }!
  let own =
    ["0.mp4", "note.txt"].map { holding.appendingPathComponent($0) }
    + ["clip.x.mp4", "clip.y.mp4"].map { left.appendingPathComponent($0) }
  for file in own { try live.write(to: file) }
  var trashed: [String] = []
  let found = app.recoverRecordings(from: left, into: unsaved) {
    trashed.append($0.lastPathComponent)
    try fm.removeItem(at: $0)
  }
  let notes = app.unsavedQuickSessions(in: unsaved)
  let videos = notes.flatMap { note in
    note.draft.images.compactMap { image -> Data? in
      let sides = videoSidecars(note.root.appendingPathComponent(image))
      return readVideoInfo(sides[1]) == nil ? nil : try? Data(contentsOf: sides[0])
    }
  }
  expect(
    found.notes == 3 && videos.count == 3 && videos.contains(hevc) && videos.contains(live),
    "leftovers become unsaved notes: \(found) \(videos.map(\.count))")
  let apps = notes.flatMap { note in
    note.draft.contexts?.values.compactMap { file -> String? in
      let mac = (try? Data(contentsOf: note.root.appendingPathComponent(file))).map { json($0)["mac"] }
      return ((mac as? [String: Any])?["app"] as? [String: String])?["name"]
    } ?? []
  }
  expect(apps == ["Left"], "the Mac part waits for the folder of the note: \(apps)")
  expect(
    found.unreadable == 1 && Set(trashed) == [bad, damaged + ".mp4"],
    "a file that cannot be played goes to the Trash, also an original next to its cloud version: \(trashed)")
  let remaining = try fm.subpathsOfDirectory(atPath: left.path).sorted()
  expect(
    remaining
      == [
        holding.lastPathComponent, holding.lastPathComponent + "/0.mp4",
        holding.lastPathComponent + "/note.txt", "clip.x.mp4", "clip.y.mp4",
      ].sorted(),
    "files of the user stay: \(remaining)")
  let again = app.recoverRecordings(from: left, into: unsaved) { _ in }
  expect(again == (0, 0, 0), "and nothing is offered twice: \(again)")
  try live.write(to: left.appendingPathComponent(UUID().uuidString + ".mp4"))
  let blocked = root.appendingPathComponent("blocked")
  try Data().write(to: blocked)
  let failed = app.recoverRecordings(from: left, into: blocked) { _ in }
  expect(failed == (0, 0, 1), "a recording that cannot be restored now is counted and kept: \(failed)")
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
  // The source has the size of the output: on a virtual Mac scaling runs on the CPU and is slower than the encoder,
  // which then never gets busy.
  let encoder = try CloudVideoEncoder(output: output("busy.mp4"), width: 1920, height: 1080, realTime: true)
  let dark = pixelBuffer(width: 1920, height: 1080, luma: 40)
  var count = 0
  while try encoder.isReady(), count < 900 {
    try encoder.append(dark, at: CMTime(value: CMTimeValue(count), timescale: 30))
    count += 1
  }
  expect(count < 900, "the encoder gets busy")
  try encoder.append(
    pixelBuffer(width: 1920, height: 1080, luma: 220), at: CMTime(value: CMTimeValue(count), timescale: 30))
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
