import AVFoundation
import AppKit

@testable import ScreenshotNoteKit

/// A recording through the real recorder from generated frames; the timestamps end now, like frames from the stream.
/// The picture moves every frame and turns bright in the middle.
func syntheticRecording(
  _ output: URL, cloud: URL?, width: Int, height: Int, frames: Int, rate: Int
) async throws -> RecordingResult {
  let recorder = try ScreenRecorder(output: output, cloudOutput: cloud, width: width, height: height)
  let start =
    CMClockGetTime(CMClockGetHostTimeClock()) - CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(rate))
  for index in 0..<frames {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(
      nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &made)
    let pixels = made!
    CVPixelBufferLockBaseAddress(pixels, [])
    let row = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
    let luma = CVPixelBufferGetBaseAddressOfPlane(pixels, 0)!
    memset(luma, index < frames / 2 ? 40 : 200, row * height)
    for y in 0..<min(height, 16) { memset(luma + y * row + index * 2 % (width / 2), 235, 32) }
    memset(
      CVPixelBufferGetBaseAddressOfPlane(pixels, 1)!, 128,
      CVPixelBufferGetBytesPerRowOfPlane(pixels, 1) * CVPixelBufferGetHeightOfPlane(pixels, 1))
    CVPixelBufferUnlockBaseAddress(pixels, [])
    var format: CMVideoFormatDescription?
    CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
    var timing = CMSampleTimingInfo(
      duration: .invalid,
      presentationTimeStamp: start + CMTime(value: CMTimeValue(index), timescale: CMTimeScale(rate)),
      decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    CMSampleBufferCreateReadyWithImageBuffer(
      allocator: nil, imageBuffer: pixels, formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &sample)
    recorder.record(sample!)
    try await Task.sleep(nanoseconds: 4_000_000)
  }
  return try await recorder.finish()
}
private struct VideoFacts {
  var codec: FourCharCode
  var size: (Int, Int)
  var fps: Float
  var audio: Bool
  var seconds: Double
  /// H.264 profile_idc from avcC (100 = High).
  var profile: UInt8?
  /// The index (`moov`) lies before the data.
  var faststart: Bool
  init(_ url: URL) throws {
    let asset = AVURLAsset(url: url)
    let track = asset.tracks(withMediaType: .video)[0]
    let format = track.formatDescriptions[0] as! CMFormatDescription
    codec = CMFormatDescriptionGetMediaSubType(format)
    size = (Int(track.naturalSize.width), Int(track.naturalSize.height))
    fps = track.nominalFrameRate
    audio = !asset.tracks(withMediaType: .audio).isEmpty
    seconds = asset.duration.seconds
    let atoms =
      CMFormatDescriptionGetExtension(
        format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
    profile = (atoms?["avcC"] as? Data).map { $0[$0.startIndex + 1] }
    let data = try Data(contentsOf: url)
    faststart = data.range(of: Data("moov".utf8))!.lowerBound < data.range(of: Data("mdat".utf8))!.lowerBound
  }
}

/// ADR 0009: original in HEVC, cloud version made at the same time or later in the background, limits of both.
@MainActor func videoQualityTests() async throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-quality-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }

  // Frame rate: 60 on Apple Silicon, 30 on Intel and above 9,000,000 px when a cloud version is made too.
  func fps(_ width: Int, _ height: Int, _ cloud: Bool, _ silicon: Bool) -> Int32 {
    RecordingLimits.captureFPS(width: width, height: height, cloud: cloud, appleSilicon: silicon)
  }
  assert(
    fps(3024, 1964, true, true) == 60 && fps(5120, 2880, true, true) == 30 && fps(5120, 2880, false, true) == 60
      && fps(3000, 3000, true, true) == 60 && fps(3002, 3000, true, true) == 30 && fps(1280, 720, false, false) == 30
      && fps(1280, 720, true, false) == 30)
  // Key frames: 12 up to four minutes, then one per 20 s, never above 30.
  assert(
    [1000, 60_000, 240_000, 240_001, 400_000, 600_000, 600_500].map(RecordingLimits.frames) == [
      12, 12, 12, 13, 20, 30, 30,
    ])
  // Background encoding waits in Low Power Mode, on a hot Mac and on battery under 20 %.
  func paused(_ low: Bool, _ thermal: ProcessInfo.ThermalState, _ battery: Int?) -> Bool {
    backgroundEncodingPaused(lowPower: low, thermal: thermal, battery: battery)
  }
  assert(
    !paused(false, .nominal, nil) && !paused(false, .fair, 20) && paused(true, .nominal, nil)
      && paused(false, .serious, nil) && paused(false, .critical, 100) && paused(false, .nominal, 19))
  print(
    "PASS: capture frame rate by Mac, size and cloud version, key frame count by length, background encoding pauses")

  // Both videos from the same frames.
  let recorded = try await syntheticRecording(
    root.appendingPathComponent("a.mp4"), cloud: root.appendingPathComponent("a.cloud.mp4"), width: 3024, height: 1964,
    frames: 90, rate: 60)
  let original = try VideoFacts(recorded.video)
  let cloud = try VideoFacts(recorded.cloud!)
  assert(
    original.codec == kCMVideoCodecType_HEVC && original.size == (3024, 1964) && original.fps > 40 && !original.audio
      && recorded.width == 3024 && recorded.poster.width == 3024, "\(original)")
  assert(
    cloud.codec == kCMVideoCodecType_H264 && cloud.profile == 100 && cloud.size == (1920, 1246) && cloud.fps < 31
      && cloud.fps > 20 && !cloud.audio && cloud.faststart, "\(cloud)")
  assert(abs(cloud.seconds - original.seconds) < 0.1, "\(cloud.seconds) \(original.seconds)")
  assert(
    recorded.frames.count == 2 && recorded.frames.allSatisfy { $0.image.width == 1920 },
    "\(recorded.frames.map(\.ms))")
  assert(needsCloudVersion(recorded.video) && !needsCloudVersion(recorded.cloud!))
  // The cloud encoder cannot start: the original is recorded all the same.
  let alone = try await syntheticRecording(
    root.appendingPathComponent("b.mp4"), cloud: root.appendingPathComponent("missing/b.mp4"), width: 640, height: 400,
    frames: 30, rate: 30)
  let survivor = try VideoFacts(alone.video)
  assert(alone.cloud == nil && survivor.codec == kCMVideoCodecType_HEVC && survivor.size == (640, 400))
  print(
    "PASS: recording makes the HEVC original in full size and an H.264 High cloud version up to 1920 px and 30 fps with the index first; a failed cloud encoder keeps the original"
  )

  // The same cloud version later from the file; it waits while paused and leaves nothing behind after an error.
  let later = root.appendingPathComponent("later.mp4")
  final class Pause: @unchecked Sendable { var left = 3, asked = 0 }
  let pause = Pause()
  try await encodeCloudVideo(
    recorded.video, to: later,
    paused: {
      pause.asked += 1
      pause.left -= 1
      return pause.left >= 0
    }, pauseCheck: 1_000_000)
  let computed = try VideoFacts(later)
  assert(
    pause.asked >= 4 && computed.codec == kCMVideoCodecType_H264 && computed.size == (1920, 1246) && computed.fps < 31
      && computed.faststart && abs(computed.seconds - original.seconds) < 0.1, "\(pause.asked) \(computed)")
  let broken = root.appendingPathComponent("broken.mp4")
  try Data([0, 0, 0, 8]).write(to: broken)
  var failed = false
  do { try await encodeCloudVideo(broken, to: later, paused: { false }) } catch { failed = true }
  assert(failed)
  print(
    "PASS: a cloud version computed later from the file matches the live one, waits while paused, fails on a bad file")

  // Element positions in cloud pixels: the same states as the contract at the times it keeps.
  let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("tests/fixtures/video-quality")
  let localSidecar = try Data(contentsOf: fixtures.appendingPathComponent("local-sidecar.json"))
  let scaled = cloudElements(localSidecar, from: (3024, 1964), to: (1920, 1246))!
  func states(_ data: Data) -> [Int: [String: [Int]]] {
    var result: [Int: [String: [Int]]] = [:]
    var state: [String: [Int]] = [:]
    var segment = -1
    for frame in json(data)["frames"] as! [[String: Any]] {
      if frame["segment"] as! Int != segment { state = [:] }
      segment = frame["segment"] as! Int
      state.merge(frame["set"] as! [String: [Int]]) { $1 }
      for key in frame["gone"] as? [String] ?? [] { state[key] = nil }
      result[frame["t"] as! Int] = state
    }
    return result
  }
  let ours = states(scaled)
  let contract = states(try Data(contentsOf: fixtures.appendingPathComponent("cloud-sidecar.json")))
  assert(contract.allSatisfy { ours[$0.key] == $0.value }, "\(ours)\n\(contract)")
  assert(
    (json(scaled)["video"] as? [String: Int]) == ["width": 1920, "height": 1246, "durationMs": 4000]
      && (try? VideoElementSidecar(data: scaled)) != nil)
  let same = cloudElements(localSidecar, from: (1920, 1246), to: (1920, 1246))
  let tooBig = cloudElements(Data(count: VideoElementLimits.bytes + 1), from: (10, 10), to: (10, 10))
  let hostile = cloudElements(
    Data(
      #"{"video":{},"frames":[{"t":0,"segment":0,"set":{"e1":[9223372036854775807,0,9223372036854775807,1]}}]}"#.utf8),
    from: (0, 10), to: (10, 10))
  let overflow = cloudElements(
    Data(
      #"{"video":{},"frames":[{"t":0,"segment":0,"set":{"e1":[9223372036854775807,0,9223372036854775807,1]}}]}"#.utf8),
    from: (20, 20), to: (10, 10))
  assert(same == localSidecar && tooBig == nil && hostile == nil && overflow == nil)
  print(
    "PASS: element positions are rescaled to the cloud version like the ADR 0009 fixture and stay within the web's limits"
  )

  try await videoQualityUploadTests(root: root, recorded: recorded, small: alone)
}

/// What goes to a web that takes only H.264 up to 1920 px, 60.5 s, 16 MiB and 12 key frames, and where the original ends.
@MainActor private func videoQualityUploadTests(root: URL, recorded: RecordingResult, small: RecordingResult)
  async throws
{
  let previousIndex = SessionIndex.shared
  SessionIndex.shared = SessionIndex(file: root.appendingPathComponent("index.json"))
  defer { SessionIndex.shared = previousIndex }
  let restore = ReviewStub.install()
  defer { restore() }
  let vault = CloudMemoryVault()
  let c = cloudFixtureConnection()
  vault.value = c
  let folderID = UUID()
  // Server: keeps manifests, images and attachments and serves them to the folder download below.
  var manifests: [String: [String: Any]] = [:]
  var images: [String: Data] = [:]
  var attachments: [String: (Data, [String: String])] = [:]
  var order: [String] = []
  ReviewStub.handler = { method, path, body in
    let parts = path.split(separator: "/").map(String.init)
    if path == "/api/v1/me" { return (200, ["data": ["id": c.ownerID!.uuidString]]) }
    if parts.count == 7, parts[2] == "sessions", parts[4] == "attachments", method == "PUT" {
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
  let store = CloudFolders(
    file: root.appendingPathComponent("folders.json"), connection: { c }, localTopics: { [] },
    request: { _, path, _, _ in
      if path == "/api/v1/me" { return try cloudFixtureMe(c.ownerID!) }
      let parts = path.split(separator: "/").map(String.init)
      if path == "/api/v1/folders" {
        return try JSONSerialization.data(withJSONObject: [
          "data": [["id": folderID.uuidString, "name": "Videa", "revision": "1", "combined": false]]
        ])
      }
      // The version of a session changes with every attachment, like updated_at on the web.
      func version(_ id: String) -> String { "t\(attachments.keys.filter { $0.hasPrefix(id) }.count)" }
      if path.contains("?") {
        let list = path.contains("state=trashed") ? [] : order
        return try JSONSerialization.data(withJSONObject: [
          "data": list.map { ["id": $0, "updated_at": version($0), "trashed_at": NSNull()] },
          "pagination": ["has_more": false],
        ])
      }
      if path.contains("/images/") { return images[parts[3] + "/" + parts[5]]! }
      if path.contains("/attachments/") { return attachments[parts[3] + "/" + parts[5] + "/" + parts[6]]!.0 }
      let id = parts[3]
      let manifest = manifests[id]!
      return try JSONSerialization.data(withJSONObject: [
        "data": [
          "id": id, "title": manifest["title"]!, "comment": manifest["comment"]!, "template": manifest["template"]!,
          "captions": manifest["captions"]!, "updated_at": version(id), "created_at": "2026-12-21T10:00:00Z",
          "images": (1...(manifest["images"] as! [Any]).count).map { index -> [String: Any] in
            let base = "/api/v1/sessions/" + id
            return [
              "index": index, "path": base + "/images/\(index)",
              "attachments": attachments.filter { $0.key.hasPrefix(id + "/\(index)/") }.map { key, value in
                let kind = String(key.split(separator: "/").last!)
                return [
                  "kind": kind, "bytes": value.0.count, "sha256": sessionFingerprint(value.0),
                  "path": base + "/attachments/\(index)/" + kind,
                  "media": kind == "video"
                    ? ["duration_ms": 1000, "width": 640, "height": 400]
                    : ["timestamp_ms": Int(value.1["x-timestamp-ms"] ?? "") ?? 0],
                ] as [String: Any]
              },
            ]
          },
        ]
      ])
    }, pending: { _ in false })
  await store.refresh(c)
  let target = root.appendingPathComponent("cloud")
  try store.setFolder(store.topics[0], path: target.path)
  let topic = store.topics[0]

  let shots = root.appendingPathComponent("shots")
  try fm.createDirectory(at: shots, withIntermediateDirectories: true)
  var tint: CGFloat = 0.1
  /// A video item in the draft; `cloud` = its cloud version.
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
  let library = CloudLibrary(
    queue: root.appendingPathComponent("outbox"), vault: vault, endpoint: CloudEndpoint(c.endpoint)!,
    recycle: { try fm.removeItem(at: $0) })
  library.folderInfo = { store.folderInfo($0) }
  var stayed: [String] = []
  library.onVideoStaysLocal = { index, title in stayed.append(title + " \(index)") }
  final class Gate: @unchecked Sendable { var paused = false }
  let gate = Gate()
  library.encodingPaused = { gate.paused }
  func save(_ names: [String], _ title: String, topic: Topic) async throws -> String {
    let id = try library.enqueue(
      Draft(images: names, comment: "", title: title, topic: topic), root: shots, folders: [topic])
    await library.sync()
    assert(library.lastError == nil && library.pendingCount == 0, "\(title): \(library.lastError ?? "")")
    return id.uuidString.lowercased()
  }
  func sent(_ id: String) -> [String] {
    attachments.keys.filter { $0.hasPrefix(id) }.map { String($0.dropFirst(id.count + 1)) }.sorted()
  }
  let hevc = try Data(contentsOf: small.video)
  let standard = try Data(contentsOf: recorded.cloud!)

  // Short with its cloud version: that one goes, with at most 12 key frames bound to it.
  try item("ready.png", hevc, cloud: standard, frames: 14)
  let ready = try await save(["ready.png"], "Ready", topic: topic)
  assert(
    sent(ready) == (1...12).map { "1/frame-\($0)" }.sorted() + ["1/video"]
      && attachments[ready + "/1/video"]?.0 == standard
      && attachments[ready + "/1/frame-3"]?.1["x-video-sha256"] == sessionFingerprint(standard), "\(sent(ready))")
  // Too long or too large: the note goes with its poster and the user is told.
  try item("long.png", hevc, cloud: standard, ms: 60_501)
  let long = try await save(["long.png"], "Long", topic: topic)
  try item("large.png", Data(count: CloudAttachment.videoLimit + 1))
  let large = try await save(["large.png"], "Large", topic: topic)
  assert(sent(long).isEmpty && sent(large).isEmpty && stayed == ["Long 1", "Large 1"], "\(stayed)")
  // Without a cloud version: the note goes right away and does not count as waiting; the video follows in the background.
  gate.paused = true
  try item("later.png", hevc)
  let later = try await save(["later.png"], "Later", topic: topic)
  assert(sent(later).isEmpty && library.videoJobs().count == 1 && !library.hasPending(UUID(uuidString: later)!))
  print(
    "PASS: only a cloud version within the web's limits is sent with up to 12 key frames; a long or large video stays local with a message, a missing cloud version does not hold the note"
  )

  // The download places originals next to the images and links them, also when the web has no video.
  func placed(_ id: String) -> (mp4: Data?, markdown: String, files: [String: String]) {
    let record = SessionIndex.shared.cloud(
      UUID(uuidString: id)!, base: try! Topics.checkedDestination(target.path))!
    let markdown = (try? String(contentsOfFile: record.file, encoding: .utf8)) ?? ""
    let name = record.files.keys.first { $0.hasSuffix(".png") }!
    return (try? Data(contentsOf: target.appendingPathComponent(name.dropLast(4) + ".mp4")), markdown, record.files)
  }
  for pass in 1...2 {
    await store.refresh(c)
    assert(store.lastError == nil, "\(store.lastError ?? "")")
    let expected = [(ready, hevc), (long, hevc), (large, Data(count: CloudAttachment.videoLimit + 1)), (later, hevc)]
    for (id, mp4) in expected {
      let got = placed(id)
      assert(
        got.mp4 == mp4 && got.markdown.contains("[![Video") && !got.files.keys.contains { $0.hasSuffix(".mp4") },
        "pass \(pass), \(id == ready ? "ready" : id == long ? "long" : id == large ? "large" : "later"): \(got.mp4?.count ?? -1) \(got.markdown)"
      )
    }
    assert(!fm.fileExists(atPath: root.appendingPathComponent("Kept Videos/" + ready).path))
  }
  // Power is back: H.264 goes to the item, the original on this Mac stays also after the next download.
  gate.paused = false
  await library.videoTask?.value
  assert(sent(later) == ["1/frame-1", "1/video"] && library.videoJobs().isEmpty, "\(sent(later))")
  let check = root.appendingPathComponent("check.mp4")
  try attachments[later + "/1/video"]!.0.write(to: check)
  let computed = try VideoFacts(check)
  assert(computed.codec == kCMVideoCodecType_H264 && computed.size == (640, 400) && computed.faststart)
  await store.refresh(c)
  assert(placed(later).mp4 == hevc && placed(later).markdown.contains("[![Video"))
  print(
    "PASS: originals are placed and linked by the download, survive the next ones and the cloud version sent later from the background"
  )

  // A folder without a directory on this Mac: a video the cloud does not take is refused, the draft stays.
  var nowhere = topic
  nowhere.folder = ""
  var refused = false
  do {
    try library.enqueue(
      Draft(images: ["long.png"], comment: "", title: "", topic: nowhere), root: shots, folders: [nowhere])
  } catch { refused = true }
  assert(refused && library.pendingCount == 0)
  // A waiting video there is the only copy: a parked job gives back the original.
  try item("only.png", hevc)
  let only = try library.enqueue(
    Draft(images: ["only.png"], comment: "", title: "Only", topic: nowhere), root: shots, folders: [nowhere])
  let (directory, job) = library.jobs()[0]
  try library.park(directory, job, reason: "x")
  let export = root.appendingPathComponent("export")
  try library.saveParkedLocally(library.parkedItems.first { $0.sessionID == only }!, to: export)
  let exported = try fm.contentsOfDirectory(atPath: export.appendingPathComponent("assets").path).first {
    $0.hasSuffix(".mp4")
  }
  let returned = try Data(contentsOf: export.appendingPathComponent("assets/" + exported!))
  assert(returned == hevc)
  // An addition merged with a session that grew meanwhile keeps its waiting video under the new index.
  let base = try cloudImage(shots.appendingPathComponent("ready.png"))
  try item("added.png", hevc)
  let session = UUID()
  try library.enqueue(
    Draft(images: ["ready.png", "added.png"], comment: "", title: "Add", topic: topic), root: shots, sessionID: session,
    folders: [topic], base: [sessionFingerprint(base)], revision: "1")
  let served = ReviewStub.handler
  ReviewStub.handler = { method, path, body in
    let own = "/api/v1/sessions/" + session.uuidString.lowercased()
    if path == own {
      return (
        200,
        [
          "data": [
            "id": session.uuidString, "title": "Add", "comment": "", "captions": ["", ""], "revision": "2",
            "configuration": "", "template": "",
            "images": [["index": 1, "path": own + "/images/1"], ["index": 2, "path": own + "/images/2"]],
          ]
        ]
      )
    }
    if path.hasPrefix(own + "/images/") { return (200, base) }
    return served(method, path, body)
  }
  let (queued, addition) = library.jobs()[0]
  assert(addition.pendingVideos == [2])
  try await library.rebase(queued, addition, endpoint: CloudEndpoint(c.endpoint)!, token: c.token)
  let merged = library.jobs()[0].1
  assert(
    merged.pendingVideos == [3] && merged.originals == .keep
      && (try? Data(contentsOf: queued.appendingPathComponent("local/3.png.mp4"))) == hevc,
    "\(String(describing: merged.pendingVideos))")
  print(
    "PASS: a refused video keeps the draft, a parked job returns the original and a merged addition keeps its waiting video"
  )

  // A local video too large to hash is never taken for a downloaded one.
  let assets = root.appendingPathComponent("assets")
  try fm.createDirectory(at: assets, withIntermediateDirectories: true)
  let huge = assets.appendingPathComponent("H.mp4")
  assert(fm.createFile(atPath: huge.path, contents: nil))
  let handle = try FileHandle(forWritingTo: huge)
  try handle.truncate(atOffset: 53_000_000)
  try handle.close()
  let info = try JSONEncoder().encode(VideoInfo(durationMs: 1000, width: 8, height: 6, frames: []))
  _ = try store.writeContextAttachments(
    [1: ["video": Data([1]), "video.json": info]], names: ["H.png"], assets: assets)
  _ = try store.writeContextAttachments([:], names: ["H.png"], assets: assets)
  let left = try huge.resourceValues(forKeys: [.fileSizeKey]).fileSize
  assert(left == 53_000_000, "\(left ?? 0)")
  print("PASS: a download never replaces or deletes a local video over 50 MB")
}
