import AVFoundation
import AppKit

@testable import ScreenshotNoteKit

/// Videos and their annotations on a web that publishes `data.video` (ADR 0009). `small` is a real 640×400 HEVC
/// recording, the cloud version of `recorded` a real H.264 file.
@MainActor func videoPartsTests(root: URL, recorded: RecordingResult, small: RecordingResult) async throws {
  var problems: [String] = []
  func expect(_ condition: Bool, _ message: String) { if !condition { problems.append(message) } }
  func finish(_ line: String) {
    assert(problems.isEmpty, "\n" + problems.joined(separator: "\n"))
    print(line)
  }
  let hevc = try Data(contentsOf: small.video)
  // Filled up to five parts of 64 KB, the smallest ones the app accepts.
  let standard = try Data(contentsOf: recorded.cloud!) + Data([0, 4, 0, 0]) + Data("free".utf8) + Data(count: 262_136)
  let parts = (standard.count + 65_535) / 65_536
  let picture = NSBitmapImageRep(
    cgImage: try drawnLayer(CGSize(width: 640, height: 400)) {
      $0.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
      $0.fill(CGRect(x: 0, y: 200, width: 320, height: 200))
    }
  ).representation(using: .png, properties: [:])!
  func layer(_ comments: [String], overlay: Bool = true) -> VideoLayerFiles {
    VideoLayerFiles(
      overlay: overlay ? picture : nil,
      annotations: VideoAnnotations(
        video: .init(width: 640, height: 400, durationMs: 1000),
        annotations: comments.enumerated().map {
          .init(
            number: $0.offset + 1, kind: .rectangle, comment: $0.element, rect: [0, 0, 320, 200], visible: [[0, 1000]])
        }))
  }
  func inCloud(
    _ name: String, limits: [String: Any]? = VideoCloud.limits, combined: Bool = false, mapped: Bool = true,
    _ body: (VideoCloud) async throws -> Void
  ) async throws {
    let web = try await VideoCloud(root: root.appendingPathComponent(name), combined: combined, mapped: mapped)
    web.limits = limits
    ReviewStub.replyHeaders = { _ in nil }
    defer { web.restore() }
    do { try await body(web) } catch { problems.append("\(name): \(error)") }
  }
  func puts(_ web: VideoCloud) -> [String] { web.requests.filter { $0.contains("/parts/") } }

  // The whole way: parts, clean video, layer, more key frames.
  try await inCloud("whole") { web in
    web.media["duration_ms"] = 500_000
    try web.item("a.png", hevc, cloud: standard, ms: 500_000, frames: 30)
    try layer(["Broken"]).write(to: videoLayer(web.shots.appendingPathComponent("a.png")))
    web.verifying = 2
    var waits: [TimeInterval] = []
    web.library.videoWait = { waits.append($0) }
    ReviewStub.replyHeaders = { $0.hasSuffix("/complete") ? ["Retry-After": "7"] : nil }
    let id = try await web.save(["a.png"], "Whole")
    let frames = RecordingLimits.frames(durationMs: 500_000)
    expect(web.attachments[id + "/1/video"]?.0 == standard, "the clean cloud version, byte for byte")
    expect(
      web.sent(id)
        == (["annotations", "overlay", "video"] + (1...frames).map { "frame-\($0)" }).map { "1/" + $0 }
        .sorted() && frames > 12, "with the layer and \(frames) key frames: \(web.sent(id))")
    expect(web.attachments[id + "/1/overlay"]?.0 == picture, "a picture of the right size goes as it is")
    expect(waits == [7, 7], "a running check is asked again after Retry-After: \(waits)")
    expect(puts(web).count == parts && parts > 3 && !web.requests.contains("PUT 1/video"), "every part once: \(parts)")
    let job = web.library.videoJobs().first?.0
    expect(
      job.map { web.videos($0) == [hevc] } == true && web.library.pendingCount == 0,
      "the local cloud version is deleted, the original waits for its place")
    let sent = web.requests.count
    await web.store.refresh(web.c)
    await web.tick(after: 4000)
    await web.store.refresh(web.c)
    expect(web.requests.count == sent, "nothing is sent twice: \(web.requests.dropFirst(sent))")
    expect(web.videos(web.target) == [hevc] && web.library.videoJobs().isEmpty, "the original is on this Mac")
    let assets = web.target.appendingPathComponent("assets")
    let image = try previousSessions(for: web.topic)[0].images[0]
    expect(layerFiles(assets.appendingPathComponent(image)) == nil, "")
    expect(try VideoLayerFiles.read(assetVideoLayer(assets, image)) == layer(["Broken"]), "with its layer")
  }
  try await inCloud("computed") { web in
    web.gate.paused = true
    try web.item("slow.png", hevc)
    let slow = try await web.save(["slow.png"], "Slow")
    try web.item("ready.png", hevc, cloud: standard)
    let ready = try await web.save(["ready.png"], "Ready")
    expect(
      web.sent(ready).contains("1/video") && web.sent(slow).isEmpty, "a paused encoder does not hold up the others")
    web.gate.paused = false
    await web.finishVideos()
    expect(web.sent(slow) == ["1/frame-1", "1/video"], "the computed version follows: \(web.sent(slow))")
  }
  finish(
    "PASS: a video goes in parts, each once, with the clean cloud version, its annotation layer and key frames by length; the original stays on this Mac"
  )

  // The layer in pixels of the cloud version, with the positions sent next to it.
  let cloudSize = (width: 1920, height: 1246)
  let localSidecar = try videoQualityFixture("local-sidecar")
  let marks = [
    VideoAnnotations.Item(
      number: 1, kind: .element, color: "#FF9500", comment: "Button", rect: [300, 601, 333, 75],
      visible: [[0, 4000]], element: .init(key: "e2", selector: "#save", name: "Save")),
    .init(number: 2, kind: .rectangle, comment: "Edge", rect: [3000, 1900, 24, 64], visible: [[0, 4000]]),
  ]
  func bigItem(_ web: VideoCloud, _ name: String) throws {
    try web.item(name, hevc, cloud: standard, ms: 4000)
    let poster = web.shots.appendingPathComponent(name)
    try JSONEncoder().encode(
      VideoInfo(durationMs: 4000, width: 3024, height: 1964, frames: [.init(file: "1.png", ms: 0)])
    ).write(to: videoSidecars(poster)[1].appendingPathComponent("video.json"))
    try localSidecar.write(to: videoElementsSidecar(poster))
    try VideoLayerFiles(
      overlay: nil,
      annotations: VideoAnnotations(video: .init(width: 3024, height: 1964, durationMs: 4000), annotations: marks)
    ).write(to: videoLayer(poster))
  }
  for (frames, fits) in [(10, true), (3, false)] {
    try await inCloud("track-\(fits)", limits: VideoCloud.limits.merging(["elements_max_frames": frames]) { $1 }) {
      web in
      let policies = CloudContextPolicies.defaults
      CloudContextPolicies.defaults = UserDefaults(suiteName: "sn-test-" + UUID().uuidString)!
      defer { CloudContextPolicies.defaults = policies }
      CloudContextPolicies.set(ContextPolicy(), for: web.topic.cloudFolderID!)
      web.media = ["duration_ms": 4000, "width": cloudSize.width, "height": cloudSize.height]
      try bigItem(web, "a.png")
      let id = try await web.save(["a.png"], "Track")
      let sent = web.sent(id)
      let there = try VideoAnnotations(data: web.attachments[id + "/1/annotations"]?.0 ?? Data())
      let first = there.annotations[0]
      expect(
        first.rect == [190, 381, 212, 48] && there.annotations[1].rect == [1905, 1205, 15, 41],
        "places are in cloud pixels: \(there.annotations.map(\.rect))")
      if fits {
        let expected = try VideoAnnotations(data: videoQualityFixture("video-annotations")).annotations[0]
        let sidecar = try videoQualityFixture("cloud-sidecar")
        expect(
          web.attachments[id + "/1/elements"].map { json($0.0) as NSDictionary } == json(sidecar) as NSDictionary,
          "the thinned positions of the contract")
        expect(
          first.element?.key == "e2" && first.visible == expected.visible && !sent.contains("1/overlay"),
          "the annotation is bound to them: \(first.visible) \(sent)")
      } else {
        let picture = web.attachments[id + "/1/overlay"].flatMap { NSBitmapImageRep(data: $0.0) }
        expect(
          !sent.contains("1/elements") && first.element?.key == nil && first.visible == [[0, 4000]]
            && (picture?.colorAt(x: 190, y: 400)?.alphaComponent ?? 0) > 0.5,
          "without positions it is a part of the picture: \(sent)")
      }
    }
  }
  // Noise does not fit into 4 MiB in full detail.
  var seed: UInt32 = 1
  let noise = try drawnLayer(CGSize(width: 1920, height: 1246)) { context in
    let pixels = context.data!.bindMemory(to: UInt32.self, capacity: context.bytesPerRow / 4 * context.height)
    for i in 0..<context.bytesPerRow / 4 * context.height {
      seed = seed &* 1_664_525 &+ 1_013_904_223
      pixels[i] = seed | 0xFF00_0000
    }
  }
  let heavy = NSBitmapImageRep(cgImage: noise).representation(using: .png, properties: [:])!
  let lighter = try VideoLayerFiles(overlay: heavy, annotations: nil).scaled(to: cloudSize, track: nil).overlay!
  let size = NSBitmapImageRep(data: lighter).map { [$0.pixelsWide, $0.pixelsHigh] }
  expect(
    heavy.count > 4 << 20 && lighter.count <= 4 << 20 && size == [1920, 1246],
    "a heavy picture gets coarser: \(heavy.count) \(lighter.count) \(size ?? [])")
  finish(
    "PASS: the annotation layer is sent in cloud pixels, bound to the thinned positions or drawn into the picture without them, at most 4 MiB"
  )

  // Errors of the contract's table.
  /// One saved video; `hook` answers instead of the web.
  func failing(
    _ name: String, synced: Bool = true, _ hook: @escaping (VideoCloud, String, String) -> (Int, String)?,
    _ check: (VideoCloud, String) async throws -> Void
  ) async throws {
    try await inCloud("error-" + name) { web in
      web.before = { [unowned web] in hook(web, $0, $1) }
      try web.item("a.png", hevc, cloud: standard)
      let id = try await web.save(["a.png"], name, synced: synced)
      try await check(web, id)
    }
  }
  func done(_ web: VideoCloud, _ id: String) -> Bool {
    web.attachments[id + "/1/video"]?.0 == standard && web.sent(id).contains("1/frame-1")
      && web.library.pendingCount == 0
  }
  for (status, code, repeats) in [(408, "timeout", 2), (409, "job_conflict", 1), (429, "rate_limited", 4)] {
    var left = repeats
    try await failing(
      "part-\(status)",
      { _, _, path in
        guard path.hasSuffix("/parts/2"), left > 0 else { return nil }
        left -= 1
        return (status, code)
      }
    ) { web, id in
      expect(done(web, id) && puts(web).count == parts + repeats, "\(status) \(code) of a part repeats only that part")
      expect(web.requests.filter { $0.hasSuffix("video/uploads") }.count == 1, "\(status): in the same upload")
    }
  }
  var once = true
  try await failing(
    "lost",
    { web, _, path in
      if path.hasSuffix("/complete"), once {
        once = false
        web.uploads[0].parts[1] = nil
        web.uploads[0].parts[3] = nil
      }
      return nil
    }
  ) { web, id in expect(done(web, id) && puts(web).count == parts + 2, "upload_incomplete sends only the lost parts") }
  once = true
  try await failing(
    "expired",
    { web, _, path in
      if path.hasSuffix("/complete"), once {
        once = false
        web.uploads = []
      }
      return nil
    }
  ) { web, id in expect(done(web, id) && puts(web).count == parts * 2, "an expired upload is created again") }
  try await failing("conflict", { _, _, path in path.hasSuffix("/parts/1") ? (409, "job_conflict") : nil }) { web, id in
    expect(
      web.requests.filter { $0.hasSuffix("video/uploads") }.count == 2 && web.uploads.isEmpty
        && web.library.pendingCount == 1 && web.library.lastError != nil,
      "a lasting conflict starts over once, then waits: \(web.library.lastError ?? "")")
    web.before = { _, _ in nil }
    await web.tick(after: 4000)
    expect(done(web, id), "and goes on later")
  }
  for (status, code) in [(503, "service_unavailable"), (500, "internal")] {
    try await failing("down-\(status)", { _, _, path in path.hasSuffix("/complete") ? (status, code) : nil }) {
      web, id in
      for _ in 1...5 { await web.tick(after: 4000) }
      expect(
        web.library.pendingCount == 1 && web.library.parkedItems.isEmpty && web.library.lastError != nil,
        "\(status) is never given up")
      web.before = { _, _ in nil }
      await web.tick(after: 4000)
      expect(done(web, id) && puts(web).count == parts, "\(status): and only the check is repeated")
    }
  }
  once = true
  try await inCloud("error-lostanswer") { web in
    web.after = { _, path in
      guard path.hasSuffix("/complete"), once else { return nil }
      once = false
      return (503, "service_unavailable")
    }
    try web.item("a.png", hevc, cloud: standard)
    let id = try await web.save(["a.png"], "Answer")
    await web.tick(after: 4000)
    expect(done(web, id) && puts(web).count == parts, "a video confirmed without an answer is not sent again")
  }
  for synced in [true, false] {
    try await failing(
      "invalid-\(synced)", synced: synced,
      { _, _, path in
        path.hasSuffix("/complete") ? (422, "invalid_video") : nil
      }
    ) { web, id in
      for _ in 1...2 { await web.tick(after: 4000) }
      expect(web.requests.filter { $0.hasSuffix("/complete") }.count == 1, "invalid_video is final")
      if synced {
        await web.store.refresh(web.c)
        await web.store.refresh(web.c)
        expect(
          web.videos(web.target) == [hevc] && web.library.videoJobs().isEmpty && web.library.parkedItems.isEmpty,
          "the video stays on this Mac without a marker")
      } else {
        expect(try web.exported(web.parked("invalid-false")) == [hevc], "the only copy is parked")
      }
    }
  }
  try await inCloud("error-told", limits: VideoCloud.limits.merging(["max_duration_ms": 90_000]) { $1 }) { web in
    var told: [String] = []
    web.library.onVideoStaysLocal = { index, title, reason in told.append("\(title) \(index) \(reason != nil)") }
    web.before = { _, path in path.hasSuffix("/complete") ? (422, "invalid_video") : nil }
    try web.item("a.png", hevc, cloud: standard)
    try await web.save(["a.png"], "Told")
    try web.item("b.png", hevc, cloud: standard, ms: 90_001)
    try await web.save(["b.png"], "Long")
    expect(told == ["Told 1 true", "Long 1 true"], "the user is told why: \(told)")
    let error = CloudTransport.message(.invalidVideo, status: 422)
    expect(!error.isEmpty && error != CloudTransport.message(.uploadIncomplete, status: 409), error)
  }
  // The rest of the error table on creating the upload.
  for (status, code, final) in [
    (400, "invalid_parameters", true), (413, "resource_limit", true), (403, "role_forbidden", true),
    (409, "session_trashed", true), (429, "daily_limit", false),
  ] {
    try await failing("create-\(code)", { _, _, path in path.hasSuffix("video/uploads") ? (status, code) : nil }) {
      web, id in
      for _ in 1...3 { await web.tick(after: 4000) }
      let created = web.requests.filter { $0.hasSuffix("video/uploads") }.count
      expect(
        final ? created == 1 && web.library.pendingCount == 0 : web.library.pendingCount == 1,
        "\(code): final \(final), \(created) tries, \(web.library.pendingCount) left")
      if final {
        for _ in 1...2 { await web.store.refresh(web.c) }
        expect(web.library.parkedItems.isEmpty && web.videos(web.target) == [hevc], "\(code): the original stays here")
      }
    }
  }
  // An old web refusing a video that fits its limits says why, not that it is too long.
  try await inCloud("error-told-old", limits: nil) { web in
    var told: [Bool] = []
    web.library.onVideoStaysLocal = { _, _, reason in told.append(reason != nil) }
    web.before = { _, path in path.hasSuffix("/1/video") ? (400, "invalid_parameters") : nil }
    try web.item("a.png", hevc, cloud: Data(contentsOf: recorded.cloud!))
    try await web.save(["a.png"], "Old")
    try web.item("b.png", hevc, cloud: Data(contentsOf: recorded.cloud!), ms: 90_001)
    try await web.save(["b.png"], "Long")
    expect(told == [true, false], "the refusal is told with its reason, the length with the old text: \(told)")
  }
  // The video on the web does not show the annotations: a layer it does not take is sent later or the user is told.
  for (status, code, final) in [
    (404, "proxy", false), (403, "device_forbidden", false), (400, "invalid_parameters", true),
    (415, "invalid_parameters", true),
  ] {
    for synced in [true, false] {
      let name = "layer-\(status)-\(synced)"
      try await inCloud("error-" + name) { web in
        var told = 0
        web.library.onVideoStaysLocal = { _, _, reason in told += reason == nil ? 0 : 1 }
        web.before = { _, path in path.hasSuffix("/overlay") ? (status, code) : nil }
        try web.item("a.png", hevc, cloud: standard)
        try layer(["Kept"]).write(to: videoLayer(web.shots.appendingPathComponent("a.png")))
        let id = try await web.save(["a.png"], name, synced: synced)
        for _ in 1...4 { await web.tick(after: 4000) }
        if final {
          expect(
            web.library.pendingCount == 0 && web.sent(id).contains("1/video"),
            "\(name): the web refused it: \(web.library.pendingCount) \(web.sent(id))")
          expect(
            synced ? told == 1 : web.parked(name) != nil,
            "\(name): the user is told or the only copy is parked: \(told)")
        } else {
          expect(
            web.library.pendingCount == 1 && web.library.parkedItems.isEmpty, "\(name): the layer waits for another try"
          )
          web.before = { _, _ in nil }
          await web.tick(after: 40_000)
          expect(done(web, id) && web.sent(id).contains("1/overlay"), "\(name): and goes later: \(web.sent(id))")
        }
      }
    }
  }
  // Parked with a refused video while another one still waits: nothing stays blocked for Try Again.
  try await inCloud("error-parked") { web in
    web.before = { _, path in
      path.hasSuffix("/complete")
        ? path.contains("/1/video/") ? (422, "invalid_video") : (503, "service_unavailable") : nil
    }
    for name in ["a.png", "b.png"] { try web.item(name, hevc, cloud: standard) }
    try await web.save(["a.png", "b.png"], "Both", synced: false)
    await web.tick()
    expect(web.library.refusedVideos.count == 1, "one is refused, the other one waits")
    // Parked by another way, here directly, as stopping the sync of its folder does.
    let (directory, job) = web.library.videoJobs()[0]
    try web.library.park(directory, job, reason: "stopped")
    expect(
      web.parked("Both") != nil && web.library.refusedVideos.isEmpty,
      "the refusal ends with the job: \(web.library.refusedVideos)")
  }
  finish(
    "PASS: every error of an upload in parts ends as the contract says: repeated part, lost parts, a new upload, back-off or a video left on this Mac with a reason"
  )

  // The Mac that made the recording does not download its cloud version.
  for combined in [false, true] {
    try await inCloud("own-\(combined)", combined: combined) { web in
      try web.item("a.png", hevc, cloud: standard)
      try layer(["Own"]).write(to: videoLayer(web.shots.appendingPathComponent("a.png")))
      let id = try await web.save(["a.png"], "Own")
      for _ in 1...2 { await web.store.refresh(web.c) }
      web.manifests[id]?["comment"] = "Changed on the web"
      for _ in 1...2 { await web.store.refresh(web.c) }
      expect(done(web, id) && web.videos(web.target) == [hevc], "the original stays next to its image")
      expect(web.downloads.isEmpty, "combined \(combined): nothing of its video is downloaded: \(web.downloads)")
    }
  }

  // An iPhone recording is already H.264: its original goes as it is, in parts.
  try await inCloud("iphone") { web in
    try web.item("a.png", standard)
    let id = try await web.save(["a.png"], "Phone")
    expect(
      done(web, id) && web.requests.filter { $0.hasSuffix("video/uploads") }.count == 1 && puts(web).count == parts,
      "the original is the cloud version: \(web.sent(id))")
  }

  // Interrupted in every state: the next run of the app goes on with the same upload.
  for (state, count) in [("created", 0), ("parts", 2), ("complete", parts), ("bound", parts)] {
    try await inCloud("quit-" + state) { web in
      var accepted = 0
      web.before = { _, path in
        if state == "bound" { return path.hasSuffix("/frame-1") ? (503, "service_unavailable") : nil }
        if path.contains("/parts/") {
          if accepted >= count { return (503, "service_unavailable") }
          accepted += 1
        }
        return path.hasSuffix("/complete") ? (503, "service_unavailable") : nil
      }
      try web.item("a.png", hevc, cloud: standard)
      let id = try await web.save(["a.png"], "Quit")
      let received = web.uploads.first?.parts.count ?? parts
      expect(received == count, "\(state): the web has \(received) parts")
      web.before = { _, _ in nil }
      web.requests = []
      let vault = CloudMemoryVault()
      vault.value = web.c
      let later = CloudLibrary(
        queue: web.library.queue, vault: vault, endpoint: CloudEndpoint(web.c.endpoint)!,
        now: { [clock = web.clock.addingTimeInterval(4000)] in clock })
      later.savedVideo = web.library.savedVideo
      later.sendPendingVideos()
      while let task = later.videoTask ?? later.encodeTask { await task.value }
      expect(
        done(web, id) && later.pendingCount == 0, "\(state): it goes on after a relaunch: \(later.lastError ?? "")")
      expect(puts(web).count == parts - count, "\(state): with the missing parts only: \(puts(web).count)")
    }
  }
  // Without a network nothing is given up and no back-off grows.
  try await inCloud("offline") { web in
    ReviewStub.offline = { $0.contains("/parts/3") }
    defer { ReviewStub.offline = { _ in false } }
    try web.item("a.png", hevc, cloud: standard)
    let id = try await web.save(["a.png"], "Offline")
    for _ in 1...4 { await web.tick() }
    expect(web.library.pendingCount == 1 && web.library.parkedItems.isEmpty, "the video waits for the network")
    ReviewStub.offline = { _ in false }
    await web.tick()
    expect(done(web, id), "and goes on as soon as it is back: \(web.library.lastError ?? "")")
  }
  finish("PASS: an upload interrupted in any state goes on after a relaunch and sends only what the web does not have")

  // Another image was deleted on the web while the video was on its way.
  try await inCloud("renumbered") { web in
    try cloudFixturePNG(0.95).write(to: web.shots.appendingPathComponent("p.png"))
    try web.item("a.png", hevc, cloud: standard)
    var moved = false
    web.before = { [unowned web] _, path in
      if path.hasSuffix("/parts/4"), !moved {
        moved = true
        web.deleteFirstImage()
      }
      return nil
    }
    let id = try await web.save(["p.png", "a.png"], "Moved")
    expect(
      moved && done(web, id) && puts(web).count <= parts + 3,
      "the upload goes on under the new number: \(web.sent(id)) \(puts(web).count)")
  }
  for synced in [true, false] {
    try await inCloud("removed-\(synced)") { web in
      web.before = { _, path in path.hasSuffix("/complete") ? (503, "service_unavailable") : nil }
      try cloudFixturePNG(0.95).write(to: web.shots.appendingPathComponent("p.png"))
      try web.item("a.png", hevc, cloud: standard)
      let id = try await web.save(["a.png", "p.png"], "Removed", synced: synced)
      web.before = { _, _ in nil }
      web.deleteFirstImage()
      await web.tick(after: 4000)
      expect(web.sent(id).isEmpty && web.library.pendingCount == 0, "a video of a deleted item is not sent")
      if synced {
        expect(web.videos(web.library.queue).contains(hevc) || web.videos(web.target).contains(hevc), "and not lost")
      } else {
        expect(try web.exported(web.parked("Removed")) == [hevc], "the only copy is parked")
      }
    }
  }
  finish("PASS: an item renumbered during the upload goes on under its new number; the video of a deleted one is kept")

  // Limits.
  func limits(_ change: (inout [String: Any]) -> Void) throws -> CloudVideoLimits? {
    var values = VideoCloud.limits
    change(&values)
    var me = json(try cloudFixtureMe(cloudFixtureConnection().ownerID!))["data"] as! [String: Any]
    me["video"] = values
    return try APIEnvelope<CloudOwner>.decode(JSONSerialization.data(withJSONObject: ["data": me])).video?.limits
  }
  expect(try limits { $0["extra"] = "x" }?.maxFrames == 30, "an unknown key does not matter")
  for key in VideoCloud.limits.keys {
    expect(try limits { $0[key] = nil } == nil, "without \(key) it is an old web")
    for value in [0, -1, Int.max, "8", NSNull(), 1.5] as [Any] {
      expect(try limits { $0[key] = value } == nil, "\(key) = \(value) makes no sense")
    }
  }
  try await inCloud("wrong", limits: VideoCloud.limits.merging(["max_bytes": 1]) { $1 }) { web in
    try web.item("a.png", hevc, cloud: standard)
    let id = try await web.save(["a.png"], "Wrong")
    expect(web.requests.first == "PUT 1/video" && web.sent(id).contains("1/video"), "wrong limits: one PUT")
  }
  try await inCloud("limits", limits: VideoCloud.limits.merging(["max_duration_ms": 90_000, "max_frames": 3]) { $1 }) {
    web in
    try web.item("a.png", hevc, cloud: standard, ms: 80_000, frames: 10)
    let first = try await web.save(["a.png"], "Fits")
    try web.item("b.png", hevc, cloud: standard, ms: 90_001)
    let second = try await web.save(["b.png"], "Over")
    expect(
      web.sent(first) == ["1/frame-1", "1/frame-2", "1/frame-3", "1/video"] && web.sent(second).isEmpty,
      "the web's values apply: \(web.sent(first)) \(web.sent(second))")
  }
  finish("PASS: the web's published limits apply; missing or absurd ones mean an old web")

  // Memory: only the parts on their way are held; a big download goes through the disk.
  let big = root.appendingPathComponent("big.mp4")
  assert(fm.createFile(atPath: big.path, contents: Data([1])))
  let handle = try FileHandle(forWritingTo: big)
  try handle.truncate(atOffset: 200 << 20)
  try handle.close()
  let answer = ReviewStub.handler
  let restore = ReviewStub.install()
  var peak = 0
  var received = Set<Int>()
  let upload: [String: Any] = [
    "id": UUID().uuidString.lowercased(), "state": "receiving", "part_bytes": 8 << 20, "parts": 25, "received": [Int](),
  ]
  ReviewStub.handler = { method, path, body in
    peak = max(peak, allocatedMemory())
    // The test itself must not keep them.
    if method == "PUT" { ReviewStub.log.removeLast() }
    if method == "PUT", body.count == 8 << 20, let part = path.split(separator: "/").last.flatMap({ Int($0) }) {
      received.insert(part)
    }
    return path.hasSuffix("/complete") ? (201, ["data": ["state": "confirmed"]]) : (200, ["data": upload])
  }
  let before = allocatedMemory()
  let endpoint = CloudEndpoint(cloudFixtureConnection().endpoint)!, token = cloudFixtureConnection().token
  try await VideoPartsUpload(
    endpoint: endpoint, token: token, path: "/api/v1/sessions/x/attachments/1/video/uploads", file: big,
    bytes: 200 << 20, sha256: fileDigest(big, max: .max).sha256, startedAtMs: nil, progress: {},
    wait: { _ in }
  ).run()
  expect(
    received.count == 25 && peak - before < 80 << 20,
    "200 MB go in \(received.count) parts with \((peak - before) >> 20) MB of memory")
  let content = Data((0..<(5 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 7) })
  ReviewStub.handler = { _, _, _ in (200, content) }
  let path = "/api/v1/sessions/x/attachments/1/video"
  let whole = try await CloudTransport.shared.request(endpoint, path, token: token, limit: content.count + 1)
  var over = false
  do {
    _ = try await CloudTransport.shared.request(endpoint, path, token: token, limit: content.count - 1)
  } catch { over = true }
  expect(whole == content && over, "a download over 1 MB is complete and a longer one than allowed is refused")
  let leftovers = try fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path).filter { $0.hasPrefix("sn-download-") }
  expect(leftovers.isEmpty, "and leaves no file: \(leftovers)")
  ReviewStub.handler = answer
  restore()
  finish("PASS: a 200 MB video is read by parts from the disk; a large download goes through a file")

  // An old web gets a new version.
  try await inCloud("upgrade", limits: nil) { web in
    var told = 0
    web.library.onVideoStaysLocal = { _, _, _ in told += 1 }
    try web.item("a.png", hevc, cloud: standard, ms: 120_000)
    try layer(["Late"]).write(to: videoLayer(web.shots.appendingPathComponent("a.png")))
    let id = try await web.save(["a.png"], "Held")
    await web.tick()
    for _ in 1...2 { await web.store.refresh(web.c) }
    try web.item("b.png", hevc, cloud: standard, ms: 120_000)
    let gone = try await web.save(["b.png"], "Gone")
    for _ in 1...2 { await web.store.refresh(web.c) }
    try web.item("c.png", hevc, cloud: standard, ms: 120_000)
    web.offline = true
    let never = try await web.save(["c.png"], "Never")
    expect(told == 3 && web.sent(id).isEmpty, "an old web does not take them")
    web.offline = false
    web.limits = VideoCloud.limits
    web.media["duration_ms"] = 120_000
    web.order.removeAll { $0 == gone }
    await web.tick(after: 4000)
    expect(
      web.sent(id).contains("1/video") && web.sent(id).contains("1/annotations") && web.sent(id).contains("1/overlay"),
      "a held video is sent with its layer: \(web.sent(id)) \(web.library.lastError ?? "")")
    for _ in 1...2 { await web.store.refresh(web.c) }
    await web.tick(after: 4000)
    expect(web.sent(never).contains("1/video"), "also one that was never downloaded: \(web.library.lastError ?? "")")
    for _ in 1...2 { await web.store.refresh(web.c) }
    expect(
      web.library.videoJobs().isEmpty, "all markers are gone: \(web.library.videoJobs().map(\.1.manifest.title))")
    expect(web.videos(web.target).filter { $0 == hevc }.count >= 2, "the originals stay")
  }
  try await inCloud("marker404", limits: nil) { web in
    try web.item("a.png", hevc, cloud: standard, ms: 120_000)
    try await web.save(["a.png"], "Marker")
    let (directory, _) = web.library.videoJobs()[0]
    // A marker of a finished folder move whose session never arrived here.
    try web.library.updateVideoJob(directory) { $0.originals = .onDisk }
    try web.library.settle(directory)
    web.limits = VideoCloud.limits
    await web.tick(after: 4000)
    expect(web.library.videoJobs().count == 1, "a marker waits for the download of its session")
    web.order = []
    web.before = { _, _ in nil }
    await web.tick(after: 4000)
    expect(web.library.videoJobs().isEmpty, "a session the web does not know ends it")
  }
  // A local folder moved to the cloud (#233): its long recording goes, also when an old web did not take it at first.
  for old in [false, true] {
    try await inCloud("transfer-\(old)", limits: old ? nil : VideoCloud.limits, mapped: false) { web in
      let notes = web.root.appendingPathComponent("notes")
      let source = Topic(
        id: "local-videos", name: "Videa", detail: "", folder: notes.path, combined: false, combinedFile: "All.md")
      web.local = [source]
      try web.item("long.png", hevc, cloud: standard, ms: 120_000)
      try layer(["Moved"]).write(to: videoLayer(web.shots.appendingPathComponent("long.png")))
      try fm.createDirectory(at: notes.appendingPathComponent("Bugs"), withIntermediateDirectories: true)
      var draft = Draft(images: ["long.png"], comment: "", title: "long", topic: source)
      draft.subfolder = "Bugs"
      try finishSession(draft, root: web.shots, folders: [source])
      var told = 0
      web.library.onVideoStaysLocal = { _, _, _ in told += 1 }
      let moved = try await FolderTransfers(directory: web.root.appendingPathComponent("plans")).move(
        source, to: web.topic, library: web.library, folders: web.store)
      await web.tick()
      for _ in 1...2 { await web.store.refresh(web.c) }
      let id = web.order.last ?? ""
      expect(moved && told == (old ? 1 : 0), "old web \(old): the user is told \(told) times")
      if old {
        expect(
          web.sent(id).isEmpty && web.library.videoJobs().first?.1.heldVideos == [1], "a marker waits: \(web.sent(id))")
        web.limits = VideoCloud.limits
        web.media["duration_ms"] = 120_000
        await web.tick(after: 4000)
        for _ in 1...2 { await web.store.refresh(web.c) }
      }
      expect(
        web.sent(id) == ["1/annotations", "1/frame-1", "1/overlay", "1/video"] && web.library.videoJobs().isEmpty,
        "old web \(old): the long video is sent: \(web.sent(id)) \(web.library.lastError ?? "")")
      expect(web.videos(notes) == [hevc], "old web \(old): the original stays: \(web.videos(notes).map(\.count))")
    }
  }
  finish(
    "PASS: videos an old web did not take are sent once the web takes them; a marker ends with its session; a moved local folder does the same"
  )

  // Annotations of a video already in the cloud.
  func reopen(_ web: VideoCloud, _ name: String) throws -> (Draft, URL) {
    let work = web.root.appendingPathComponent(name)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    return (try workingDraft(from: previousSessions(for: web.topic)[0], topic: web.topic, root: work), work)
  }
  func edit(_ web: VideoCloud, _ id: String, _ draft: Draft, _ work: URL) async throws {
    let uuid = UUID(uuidString: id)!
    let record = SessionIndex.shared.cloud(uuid, base: try Topics.checkedDestination(web.target.path))!
    try web.library.enqueueEdit(
      draft, root: work, sessionID: uuid, base: record.shas!, original: CloudLibrary.editFields(draft), revision: "1")
    web.library.sendPendingVideos()
    await web.finishVideos()
  }
  try await inCloud("edit") { web in
    try web.item("a.png", hevc, cloud: standard)
    let id = try await web.save(["a.png"], "Edit")
    for _ in 1...2 { await web.store.refresh(web.c) }
    let assets = web.target.appendingPathComponent("assets")
    let image = try previousSessions(for: web.topic)[0].images[0]
    let video = web.attachments[id + "/1/video"]!.0
    for (step, comments, kinds) in [
      ("first", ["One"], ["annotations", "frame-1", "overlay", "video"]),
      ("second", ["One", "Two"], ["annotations", "frame-1", "overlay", "video"]),
      ("none", [], ["frame-1", "video"]),
    ] {
      let (draft, work) = try reopen(web, step)
      let poster = work.appendingPathComponent(draft.images[0])
      try (comments.isEmpty ? VideoLayerFiles() : layer(comments)).write(to: videoLayer(poster))
      // The document of a reopened video has only what the user added now.
      let added = comments.last.map { comment -> Mark in
        var mark = Mark(
          tool: .rectangle, points: [.zero, NSPoint(x: 9, y: 9)], color: .red, width: 3, text: "", bold: false,
          italic: false, underline: false, fontSize: 12)
        mark.comment = comment
        mark.number = comments.count
        return mark
      }
      try JSONEncoder().encode(
        AnnotationDocument(marks: added.map { [$0] } ?? [], crop: NSRect(x: 0, y: 0, width: 640, height: 400))
      ).write(to: annotationSidecar(poster))
      try cloudFixturePNG(0.2 + CGFloat(comments.count) / 10).write(
        to: videoSidecars(poster)[1].appendingPathComponent("1.png"))
      try cloudFixturePNG(0.6).write(to: poster)
      web.requests = []
      try await edit(web, id, draft, work)
      expect(web.sent(id) == kinds.map { "1/" + $0 }, "\(step): \(web.sent(id)) \(web.library.lastError ?? "")")
      expect(
        !web.requests.contains { $0.contains("/video") } && web.attachments[id + "/1/video"]!.0 == video,
        "\(step): the video is not sent: \(web.requests)")
      expect(web.requests.contains("PUT 1/frame-1"), "\(step): the key frame is")
      let caption = web.library.edits().first?.1.fields.captions[0] ?? ""
      expect(
        comments.last.map { caption.contains($0) } != false, "\(step): the caption has the new annotation: \(caption)")
      if comments.isEmpty {
        expect(
          web.requests.filter { $0.hasPrefix("DELETE") }.sorted() == ["DELETE 1/annotations", "DELETE 1/overlay"],
          "removed ones are deleted: \(web.requests)")
      } else {
        let there = try VideoAnnotations(data: web.attachments[id + "/1/annotations"]!.0)
        expect(there.annotations.compactMap(\.comment) == comments, "\(step): \(there.annotations.map(\.comment))")
      }
      for _ in 1...2 { await web.store.refresh(web.c) }
      let here = try VideoLayerFiles.read(assetVideoLayer(assets, image))
      expect((here?.annotations?.annotations.count ?? 0) == comments.count, "\(step): the folder has them too")
      expect(web.videos(web.target) == [hevc] && web.library.videoJobs().isEmpty, "\(step): the original stays")
    }
  }
  // An edit held while the sync of its folder is stopped is not lost.
  try await inCloud("edit-stopped") { web in
    try web.item("a.png", hevc, cloud: standard)
    let id = try await web.save(["a.png"], "Stopped")
    for _ in 1...2 { await web.store.refresh(web.c) }
    let (draft, work) = try reopen(web, "edit-stopped")
    try layer(["Later"]).write(to: videoLayer(work.appendingPathComponent(draft.images[0])))
    let uuid = UUID(uuidString: id)!
    let record = SessionIndex.shared.cloud(uuid, base: try Topics.checkedDestination(web.target.path))!
    try web.library.enqueueEdit(
      draft, root: work, sessionID: uuid, base: record.shas!, original: CloudLibrary.editFields(draft), revision: "1")
    web.library.isStopped = { _, _ in true }
    web.library.sendPendingVideos()
    await web.finishVideos()
    web.library.isStopped = nil
    for _ in 1...3 { await web.tick(after: 4000) }
    let there = web.attachments[id + "/1/annotations"].map { try? VideoAnnotations(data: $0.0) } ?? nil
    expect(
      there?.annotations.compactMap(\.comment) == ["Later"] || web.library.parkedItems.count == 1,
      "the edit goes later or waits in Parked: \(web.sent(id)) \(web.library.videoJobs().map(\.1.heldVideos))")
  }
  // Annotations removed while another image is deleted on the web: DELETE goes to the item's new number,
  // whether another item moved into the old one or the old one is past the end.
  for next in [true, false] {
    try await inCloud("edit-renumbered-\(next)") { web in
      try cloudFixturePNG(0.95).write(to: web.shots.appendingPathComponent("p.png"))
      try web.item("a.png", hevc, cloud: standard)
      try layer(["Gone"]).write(to: videoLayer(web.shots.appendingPathComponent("a.png")))
      if next {
        try web.item("q.png", hevc, cloud: standard + Data([0, 0, 0, 8]) + Data("free".utf8))
        try layer(["Kept"]).write(to: videoLayer(web.shots.appendingPathComponent("q.png")))
      }
      let id = try await web.save(["p.png", "a.png"] + (next ? ["q.png"] : []), "Renumbered")
      for _ in 1...2 { await web.store.refresh(web.c) }
      let (draft, work) = try reopen(web, "edit-renumbered")
      let poster = work.appendingPathComponent(draft.images[1])
      try VideoLayerFiles().write(to: videoLayer(poster))
      try JSONEncoder().encode(AnnotationDocument(marks: [], crop: NSRect(x: 0, y: 0, width: 640, height: 400)))
        .write(to: annotationSidecar(poster))
      try cloudFixturePNG(0.3).write(to: videoSidecars(poster)[1].appendingPathComponent("1.png"))
      var moved = false
      // Just before the first DELETE is carried out.
      web.before = { [unowned web] _, path in
        if path.hasSuffix("/overlay"), !moved {
          moved = true
          web.deleteFirstImage()
        }
        return nil
      }
      web.requests = []
      try await edit(web, id, draft, work)
      let kept = web.attachments[id + "/2/annotations"].flatMap { try? VideoAnnotations(data: $0.0) }
      let layers = web.sent(id).filter { $0.hasSuffix("/overlay") || $0.hasSuffix("/annotations") }
      expect(
        moved && layers == (next ? ["2/annotations", "2/overlay"] : [])
          && kept?.annotations.compactMap(\.comment) == (next ? ["Kept"] : nil),
        "only the moved item loses its layer, next \(next): \(web.requests) \(layers) \(web.library.lastError ?? "")")
    }
  }
  // Removing the whole layer is interrupted before its last part: the retry removes the rest and does not send the video.
  try await inCloud("edit-interrupted") { web in
    let policies = CloudContextPolicies.defaults
    CloudContextPolicies.defaults = UserDefaults(suiteName: "sn-test-" + UUID().uuidString)!
    defer { CloudContextPolicies.defaults = policies }
    CloudContextPolicies.set(ContextPolicy(), for: web.topic.cloudFolderID!)
    web.media = ["duration_ms": 4000, "width": cloudSize.width, "height": cloudSize.height]
    try bigItem(web, "a.png")
    let id = try await web.save(["a.png"], "Interrupted")
    for _ in 1...2 { await web.store.refresh(web.c) }
    let (draft, work) = try reopen(web, "edit-interrupted")
    let poster = work.appendingPathComponent(draft.images[0])
    try VideoLayerFiles().write(to: videoLayer(poster))
    try? fm.removeItem(at: videoElementsSidecar(poster))
    try JSONEncoder().encode(AnnotationDocument(marks: [], crop: NSRect(x: 0, y: 0, width: 640, height: 400))).write(
      to: annotationSidecar(poster))
    let before = web.sent(id).filter { ["1/annotations", "1/elements", "1/overlay"].contains($0) }
    var deletes = 0
    web.before = { method, _ in
      guard method == "DELETE" else { return nil }
      deletes += 1
      return deletes == before.count ? (409, "job_conflict") : nil
    }
    web.requests = []
    try await edit(web, id, draft, work)
    let left = web.sent(id).filter(before.contains)
    expect(
      before.contains("1/elements") && before.contains("1/annotations") && deletes > before.count && left.isEmpty
        && !web.requests.contains { $0.contains("/video") },
      "all of the layer is gone: \(before) → \(left) \(web.requests) \(web.library.lastError ?? "")")
  }
  // The first upload stopped before the annotations, then all of them are removed: what the web already has of the layer
  // goes too, also when deleting it fails at first.
  for (kind, fails) in [("elements", false), ("overlay", false), ("elements", true), ("overlay", true)] {
    try await inCloud("edit-unfinished-\(kind)-\(fails)") { web in
      let policies = CloudContextPolicies.defaults
      CloudContextPolicies.defaults = UserDefaults(suiteName: "sn-test-" + UUID().uuidString)!
      defer { CloudContextPolicies.defaults = policies }
      CloudContextPolicies.set(ContextPolicy(), for: web.topic.cloudFolderID!)
      if kind == "elements" {
        web.media = ["duration_ms": 4000, "width": cloudSize.width, "height": cloudSize.height]
        try bigItem(web, "a.png")
      } else {
        try web.item("a.png", hevc, cloud: standard)
        try layer(["One"]).write(to: videoLayer(web.shots.appendingPathComponent("a.png")))
      }
      var failed = !fails
      web.before = { method, path in
        if method == "PUT", path.hasSuffix("/annotations") { return (503, "service_unavailable") }
        guard method == "DELETE", !failed else { return nil }
        failed = true
        return (503, "service_unavailable")
      }
      let id = try await web.save(["a.png"], "Unfinished")
      for _ in 1...2 { await web.store.refresh(web.c) }
      let before = web.sent(id)
      let (draft, work) = try reopen(web, "edit-unfinished")
      let poster = work.appendingPathComponent(draft.images[0])
      try VideoLayerFiles().write(to: videoLayer(poster))
      try? fm.removeItem(at: videoElementsSidecar(poster))
      try JSONEncoder().encode(AnnotationDocument(marks: [], crop: NSRect(x: 0, y: 0, width: 640, height: 400))).write(
        to: annotationSidecar(poster))
      try await edit(web, id, draft, work)
      for _ in 1...2 { await web.tick(after: 4000) }
      expect(
        before.contains("1/" + kind) && !before.contains("1/annotations") && failed
          && web.sent(id) == ["1/frame-1", "1/video"] && web.library.videoJobs().isEmpty,
        "\(kind), a failed delete \(fails): \(before) → \(web.sent(id)) \(web.library.lastError ?? "")")
    }
  }
  // The page context removed: positions, selectors and names leave the web too.
  try await inCloud("edit-context") { web in
    let policies = CloudContextPolicies.defaults
    CloudContextPolicies.defaults = UserDefaults(suiteName: "sn-test-" + UUID().uuidString)!
    defer { CloudContextPolicies.defaults = policies }
    CloudContextPolicies.set(ContextPolicy(), for: web.topic.cloudFolderID!)
    web.media = ["duration_ms": 4000, "width": cloudSize.width, "height": cloudSize.height]
    try bigItem(web, "a.png")
    let id = try await web.save(["a.png"], "Context")
    for _ in 1...2 { await web.store.refresh(web.c) }
    expect(web.sent(id).contains("1/elements"), "\(web.sent(id))")
    var (draft, work) = try reopen(web, "edit-context")
    let poster = work.appendingPathComponent(draft.images[0])
    // Composer.dropImageContext
    try VideoLayerFiles.read(poster: poster)!.outgoing(poster, pageData: false, names: false, track: false).write(
      to: videoLayer(poster))
    try? fm.removeItem(at: videoElementsSidecar(poster))
    draft.removedContexts = [draft.previous!.imported[draft.images[0]]!]
    try await edit(web, id, draft, work)
    expect(web.library.removals().isEmpty, "nothing is deleted by position")
    await web.library.sync()
    let there = web.attachments[id + "/1/annotations"].map { String(decoding: $0.0, as: UTF8.self) } ?? ""
    expect(
      !web.sent(id).contains("1/elements") && !there.contains("#save") && !there.contains("Save")
        && there.contains("Button") && web.sent(id).contains("1/overlay"),
      "\(web.sent(id)) \(there) \(web.library.lastError ?? "")")
    for _ in 1...2 { await web.store.refresh(web.c) }
    let files = assetVideoFiles(
      web.target.appendingPathComponent("assets"), try previousSessions(for: web.topic)[0].images[0])
    let local = try String(contentsOf: files[4], encoding: .utf8)
    expect(!fm.fileExists(atPath: files[2].path) && !local.contains("#save"), "and this Mac")
  }
  // Only the static ones are gone: the picture goes, the list stays.
  try await inCloud("statics") { web in
    try web.item("a.png", hevc, cloud: standard)
    try layer(["One"]).write(to: videoLayer(web.shots.appendingPathComponent("a.png")))
    let id = try await web.save(["a.png"], "Statics")
    for _ in 1...2 { await web.store.refresh(web.c) }
    let (draft, work) = try reopen(web, "statics")
    try layer(["One"], overlay: false).write(to: videoLayer(work.appendingPathComponent(draft.images[0])))
    try await edit(web, id, draft, work)
    expect(web.sent(id) == ["1/annotations", "1/frame-1", "1/video"], "\(web.sent(id))")
  }
  // Annotations sent to an old web are in its video: that one is replaced by the clean one.
  try await inCloud("burned", limits: nil) { web in
    try web.item("a.png", hevc, cloud: standard)
    try layer(["Old"]).write(to: videoLayer(web.shots.appendingPathComponent("a.png")))
    let id = try await web.save(["a.png"], "Burned")
    await web.finishVideos()
    for _ in 1...2 { await web.store.refresh(web.c) }
    let burned = web.attachments[id + "/1/video"]?.0
    expect(burned != nil && burned != standard, "an old web has them burned in")
    let (draft, work) = try reopen(web, "burned-work")
    try layer(["Old", "New"]).write(to: videoLayer(work.appendingPathComponent(draft.images[0])))
    var refused = false
    do { try await edit(web, id, draft, work) } catch { refused = true }
    expect(refused, "a known old web refuses the change")
    web.limits = VideoCloud.limits
    await web.store.refresh(web.c)
    try await edit(web, id, draft, work)
    let clean = web.attachments[id + "/1/video"]?.0
    expect(clean != nil && clean != burned && web.sent(id).contains("1/annotations"), "a new one gets a clean video")
    expect(web.library.pendingCount == 0, web.library.lastError ?? "")
  }
  // Changed while the first upload still waits: one job with the newer annotations.
  try await inCloud("early") { web in
    web.before = { _, path in path.hasSuffix("/complete") ? (503, "service_unavailable") : nil }
    try web.item("a.png", hevc, cloud: standard)
    let id = try await web.save(["a.png"], "Early")
    for _ in 1...2 { await web.store.refresh(web.c) }
    let (draft, work) = try reopen(web, "early-work")
    try layer(["Newer"]).write(to: videoLayer(work.appendingPathComponent(draft.images[0])))
    web.before = { _, _ in nil }
    try await edit(web, id, draft, work)
    expect(
      web.library.videoJobs().isEmpty && done(web, id) && web.sent(id).contains("1/annotations"),
      "\(web.sent(id)) \(web.library.videoJobs().map(\.1.pendingVideos)) \(web.library.lastError ?? "")")
    expect(puts(web).count == parts, "the parts already sent are used: \(puts(web).count)")
  }
  // A new screenshot added together with changed annotations.
  try await inCloud("addition") { web in
    try web.item("a.png", hevc, cloud: standard)
    let id = try await web.save(["a.png"], "Addition")
    for _ in 1...2 { await web.store.refresh(web.c) }
    var (draft, work) = try reopen(web, "addition-work")
    let poster = work.appendingPathComponent(draft.images[0])
    try layer(["Seen"]).write(to: videoLayer(poster))
    try cloudFixturePNG(0.6).write(to: poster)
    try cloudFixturePNG(0.95).write(to: work.appendingPathComponent("new.png"))
    draft.images.append("new.png")
    let record = SessionIndex.shared.cloud(UUID(uuidString: id)!, base: try Topics.checkedDestination(web.target.path))!
    try web.library.enqueue(
      draft, root: work, sessionID: UUID(uuidString: id)!, folders: [web.topic], base: record.shas!, revision: "1")
    await web.tick()
    expect(
      web.sent(id).contains("1/annotations") && (web.manifests[id]?["images"] as? [Any])?.count == 2,
      "\(web.sent(id)) \(web.library.lastError ?? "")")
  }
  finish(
    "PASS: changed annotations of a cloud video send the layer and key frames, not the video; removed ones are deleted, burned ones replaced by a clean video"
  )

  // Download on a Mac without the original, then what other places do with its files.
  try await inCloud("foreign") { web in
    try web.item("a.png", hevc, cloud: standard)
    try layer(["Shared"]).write(to: videoLayer(web.shots.appendingPathComponent("a.png")))
    let id = try await web.save(["a.png"], "Foreign", synced: false)
    let slot = id + "/1/"
    web.attachments[slot + "unknown"] = (Data([1]), [:])
    for _ in 1...2 { await web.store.refresh(web.c) }
    expect(web.store.lastError == nil, web.store.lastError ?? "")
    let assets = web.target.appendingPathComponent("assets")
    let image = try previousSessions(for: web.topic)[0].images[0]
    let files = assetVideoFiles(assets, image)
    func names() throws -> [String] { try fm.contentsOfDirectory(atPath: assets.path).sorted() }
    expect(
      web.videos(web.target) == [standard] && files[3...4].allSatisfy { fm.fileExists(atPath: $0.path) },
      "the cloud version with its layer: \(try names())")
    let markdown = try String(contentsOfFile: previousSessions(for: web.topic)[0].target.path, encoding: .utf8)
    expect(markdown.contains(files[4].lastPathComponent), "the note links the annotations")
    let record = SessionIndex.shared.cloud(UUID(uuidString: id)!, base: try Topics.checkedDestination(web.target.path))!
    expect(
      ["mp4", "overlay.png", "video-annotations.json"].allSatisfy { suffix in
        record.files.keys.contains { $0.hasSuffix("." + suffix) }
      }, "all are known as downloaded: \(record.files.keys.sorted())")
    // New annotations made elsewhere, then none.
    let other = try VideoLayerFiles(overlay: nil, annotations: layer(["Other"]).annotations).annotations!.data()
    web.attachments[slot + "annotations"] = (other, [:])
    for _ in 1...2 { await web.store.refresh(web.c) }
    expect(try Data(contentsOf: files[4]) == other, "a newer layer is downloaded")
    web.attachments[slot + "annotations"] = nil
    web.attachments[slot + "overlay"] = nil
    for _ in 1...2 { await web.store.refresh(web.c) }
    expect(files[3...].allSatisfy { !fm.fileExists(atPath: $0.path) }, "a deleted one goes: \(try names())")
    // A stale file in the record would make the next change of the session look like a conflict with a local edit.
    web.manifests[id]?["comment"] = "Changed on the web"
    for _ in 1...2 { await web.store.refresh(web.c) }
    expect(
      try fm.contentsOfDirectory(atPath: web.target.path).filter { $0.hasSuffix(".md") }.count == 1
        && previousSessions(for: web.topic)[0].comment == "Changed on the web",
      "the note is not taken for edited: \(try fm.subpathsOfDirectory(atPath: web.target.path)) \(try previousSessions(for: web.topic).map(\.comment)) \(web.store.lastError ?? "")"
    )
    // Damaged on the way.
    web.attachments[slot + "overlay"] = (picture, [:])
    web.corrupt = "overlay"
    await web.store.refresh(web.c)
    expect(!fm.fileExists(atPath: files[3].path), "a file with another hash is not written")
    web.corrupt = nil
    for _ in 1...2 { await web.store.refresh(web.c) }
    web.clock = web.clock.addingTimeInterval(4000)
    // Trash and back.
    web.trashed = [id]
    await web.store.refresh(web.c)
    expect(try names().isEmpty, "a trashed session takes its layer along: \(try names())")
    web.trashed = []
    for _ in 1...2 { await web.store.refresh(web.c) }
    web.trashed = [id]
    await web.store.refresh(web.c)
    web.order = []
    await web.store.refresh(web.c)
    let trash = web.target.appendingPathComponent(".trash/assets")
    expect(((try? fm.contentsOfDirectory(atPath: trash.path)) ?? []).isEmpty, "a purge leaves nothing")
  }
  try await inCloud("foreign-combined", combined: true) { web in
    try web.item("a.png", hevc, cloud: standard)
    try layer(["Shared"]).write(to: videoLayer(web.shots.appendingPathComponent("a.png")))
    let id = try await web.save(["a.png"], "Combined", synced: false)
    let uuid = UUID(uuidString: id)!, base = try Topics.checkedDestination(web.target.path)
    for _ in 1...2 { await web.store.refresh(web.c) }
    func known() -> [String] {
      (SessionIndex.shared.cloud(uuid, base: base)?.files.keys.sorted() ?? []).filter {
        $0.hasSuffix(".overlay.png") || $0.hasSuffix(".video-annotations.json")
      }
    }
    expect(known().count == 2, "a combined file knows the layer: \(known())")
    for key in ["overlay", "annotations"] { web.attachments[id + "/1/" + key] = nil }
    web.manifests[id]?["comment"] = "Changed"
    for _ in 1...2 { await web.store.refresh(web.c) }
    let left = try fm.contentsOfDirectory(atPath: web.target.appendingPathComponent("assets").path)
    expect(
      known().isEmpty && !left.contains { $0.hasSuffix(".json") || $0.hasSuffix(".overlay.png") },
      "and forgets a deleted one: \(left)")
  }
  // Back from the trash while its image name is taken.
  try await inCloud("foreign-restored") { web in
    try web.item("a.png", hevc, cloud: standard)
    try layer(["Shared"]).write(to: videoLayer(web.shots.appendingPathComponent("a.png")))
    let id = try await web.save(["a.png"], "Restored", synced: false)
    let uuid = UUID(uuidString: id)!, base = try Topics.checkedDestination(web.target.path)
    for _ in 1...2 { await web.store.refresh(web.c) }
    let image = SessionIndex.shared.cloud(uuid, base: base)!.images[0]
    web.trashed = [id]
    await web.store.refresh(web.c)
    try cloudFixturePNG(0.99).write(to: web.target.appendingPathComponent("assets/" + image))
    web.trashed = []
    await web.store.refresh(web.c)
    let restored = SessionIndex.shared.cloud(uuid, base: base)
    let files = restored?.files ?? [:]
    let stem = ((restored?.images[0] ?? "") as NSString).deletingPathExtension
    expect(restored?.images[0] != image, "the image has another name")
    for suffix in ["mp4", "overlay.png", "video-annotations.json"] {
      let key = "assets/" + stem + "." + suffix
      expect(
        files[key] != nil && files[key] == fileHash(web.target.appendingPathComponent(key)),
        "\(suffix) is known under the new name: \(files.keys.sorted())")
    }
  }
  // Page context removed here; on the web the item has moved and only its layer is still the same.
  try await inCloud("foreign-context") { web in
    let policies = CloudContextPolicies.defaults
    CloudContextPolicies.defaults = UserDefaults(suiteName: "sn-test-" + UUID().uuidString)!
    defer { CloudContextPolicies.defaults = policies }
    CloudContextPolicies.set(ContextPolicy(), for: web.topic.cloudFolderID!)
    try cloudFixturePNG(0.95).write(to: web.shots.appendingPathComponent("p.png"))
    try web.item("a.png", hevc, cloud: standard)
    let poster = web.shots.appendingPathComponent("a.png")
    try layer(["Shared"]).write(to: videoLayer(poster))
    let context = #"{"format":"screenshot-note-context","version":1,"page":{"url":"https://app.test/x"}}"#
    try Data(context.utf8).write(to: contextSidecars(poster)[0])
    let id = try await web.save(["p.png", "a.png"], "Context", synced: false)
    for _ in 1...2 { await web.store.refresh(web.c) }
    let (opened, _) = try reopen(web, "context-work")
    var draft = opened
    draft.removedContexts = [try previousSessions(for: web.topic)[0].images[1]]
    try web.library.enqueueAttachmentRemoval(draft, sessionID: UUID(uuidString: id)!)
    let wanted = web.library.removals().first?.1.targets?.first?.sha256 ?? []
    expect(
      ["overlay", "annotations"].allSatisfy { kind in
        web.attachments[id + "/2/" + kind].map { wanted.contains(sessionFingerprint($0.0)) } == true
      }, "the item is known by its layer: \(wanted.count)")
    web.attachments[id + "/2/context"] = (Data(context.replacingOccurrences(of: "/x", with: "/y").utf8), [:])
    web.deleteFirstImage()
    web.requests = []
    await web.library.sync()
    expect(
      web.requests.contains("DELETE 1/context") && !web.requests.contains { $0.hasPrefix("DELETE 2") }
        && web.sent(id).contains("1/overlay"), "its context is deleted, the layer is not: \(web.requests)")
  }
  // The same while another image is deleted on the web between the lookup and DELETE.
  for next in [true, false] {
    try await inCloud("context-renumbered-\(next)") { web in
      let policies = CloudContextPolicies.defaults
      CloudContextPolicies.defaults = UserDefaults(suiteName: "sn-test-" + UUID().uuidString)!
      defer { CloudContextPolicies.defaults = policies }
      CloudContextPolicies.set(ContextPolicy(), for: web.topic.cloudFolderID!)
      try cloudFixturePNG(0.95).write(to: web.shots.appendingPathComponent("p.png"))
      @MainActor func item(_ name: String, _ cloud: Data) throws {
        try web.item(name, hevc, cloud: cloud)
        let context = #"{"format":"screenshot-note-context","version":1,"page":{"url":"https://app.test/\#(name)"}}"#
        try Data(context.utf8).write(to: contextSidecars(web.shots.appendingPathComponent(name))[0])
      }
      try item("a.png", standard)
      if next { try item("q.png", standard + Data([0, 0, 0, 8]) + Data("free".utf8)) }
      let id = try await web.save(["p.png", "a.png"] + (next ? ["q.png"] : []), "Context", synced: false)
      for _ in 1...2 { await web.store.refresh(web.c) }
      let (opened, _) = try reopen(web, "context-work")
      var draft = opened
      draft.removedContexts = [try previousSessions(for: web.topic)[0].images[1]]
      try web.library.enqueueAttachmentRemoval(draft, sessionID: UUID(uuidString: id)!)
      let before = web.sent(id).filter { $0.hasSuffix("/context") }
      var moved = false
      web.before = { [unowned web] method, _ in
        if method == "DELETE", !moved {
          moved = true
          web.deleteFirstImage()
        }
        return nil
      }
      web.requests = []
      for _ in 1...3 { await web.tick(after: 4000) }
      let left = web.sent(id).filter { $0.hasSuffix("/context") }
      expect(
        moved && before == (next ? ["2/context", "3/context"] : ["2/context"]) && left == (next ? ["2/context"] : [])
          && web.library.removals().isEmpty,
        "only the moved item loses its context, next \(next): \(before) → \(left) \(web.requests)")
    }
  }
  finish(
    "PASS: a Mac without the original downloads the cloud version with its layer, checked by hash, and follows changes")
}

private struct AnnotationDocument: Encodable {
  var marks: [Mark]
  var crop: NSRect
}
/// Live allocations. The footprint of the process also has freed pages that the system has not taken back yet.
private func allocatedMemory() -> Int { Int(mstats().bytes_used) }
