import AVFoundation
import AppKit

@testable import ScreenshotNoteKit

func pixelBuffer(width: Int, height: Int, luma: Int32) -> CVPixelBuffer {
  var made: CVPixelBuffer?
  CVPixelBufferCreate(
    nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &made)
  let pixels = made!
  CVPixelBufferLockBaseAddress(pixels, [])
  for (plane, value) in [luma, 128].enumerated() {
    memset(
      CVPixelBufferGetBaseAddressOfPlane(pixels, plane)!, value,
      CVPixelBufferGetBytesPerRowOfPlane(pixels, plane) * CVPixelBufferGetHeightOfPlane(pixels, plane))
  }
  CVPixelBufferUnlockBaseAddress(pixels, [])
  return pixels
}
/// The real recorder fed with generated frames; the timestamps end now, like frames from the stream.
/// The picture moves every frame and turns bright in the middle. `breakAt`: this frame repeats an old time, which fails
/// the writer of the original like a full disk does.
func syntheticRecorder(
  _ output: URL, cloud: URL?, width: Int, height: Int, frames: Int, rate: Int, breakAt: Int? = nil,
  onFailure: ((Error) -> Void)? = nil
) async throws -> ScreenRecorder {
  let recorder = try ScreenRecorder(output: output, cloudOutput: cloud, width: width, height: height)
  recorder.onFailure = onFailure
  let start =
    CMClockGetTime(CMClockGetHostTimeClock()) - CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(rate))
  for index in 0..<frames {
    let pixels = pixelBuffer(width: width, height: height, luma: index < frames / 2 ? 40 : 200)
    CVPixelBufferLockBaseAddress(pixels, [])
    let row = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
    let luma = CVPixelBufferGetBaseAddressOfPlane(pixels, 0)!
    for y in 0..<min(height, 16) { memset(luma + y * row + index * 2 % (width / 2), 235, 32) }
    CVPixelBufferUnlockBaseAddress(pixels, [])
    var format: CMVideoFormatDescription?
    CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
    var timing = CMSampleTimingInfo(
      duration: .invalid,
      presentationTimeStamp: start
        + CMTime(value: CMTimeValue(index == breakAt ? 1 : index), timescale: CMTimeScale(rate)),
      decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    CMSampleBufferCreateReadyWithImageBuffer(
      allocator: nil, imageBuffer: pixels, formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &sample)
    // A busy encoder makes the recorder drop frames; how busy it is depends on the load of the machine.
    while index > 0, breakAt == nil, !recorder.input.isReadyForMoreMediaData {
      try await Task.sleep(nanoseconds: 2_000_000)
    }
    recorder.record(sample!)
    try await Task.sleep(nanoseconds: 4_000_000)
  }
  return recorder
}
func syntheticRecording(
  _ output: URL, cloud: URL?, width: Int, height: Int, frames: Int, rate: Int, breakAt: Int? = nil,
  onFailure: ((Error) -> Void)? = nil
) async throws -> RecordingResult {
  try await syntheticRecorder(
    output, cloud: cloud, width: width, height: height, frames: frames, rate: rate, breakAt: breakAt,
    onFailure: onFailure
  ).finish()
}
struct VideoFacts {
  var codec: FourCharCode
  var size: (Int, Int)
  /// From the frame times, without the last frame, which stays on screen until the end.
  var fps: Double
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
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(output)
    reader.startReading()
    var times: [Double] = []
    while let sample = output.copyNextSampleBuffer() {
      if CMSampleBufferGetNumSamples(sample) > 0 { times.append(sample.presentationTimeStamp.seconds) }
    }
    fps = times.count > 1 ? Double(times.count - 1) / (times.max()! - times.min()!) : 0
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
/// Fixtures of ADR 0009, copied from the project repo.
func videoQualityFixture(_ name: String) throws -> Data {
  try Data(
    contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("tests/fixtures/video-quality/\(name).json"))
}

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
  // Background encoding waits in Low Power Mode and on a hot Mac.
  func pause(_ low: Bool, _ thermal: ProcessInfo.ThermalState) -> EncodingPause? {
    backgroundEncodingPause(lowPower: low, thermal: thermal)
  }
  // And while a recording is set up, runs or finishes.
  let controller = RecordingController()
  for state in [RecordingController.State.preparing, .counting, .recording, .finishing] {
    controller.state = state
    assert(pause(false, .nominal) == .recording, "\(state)")
  }
  controller.state = .idle
  assert(
    pause(false, .nominal) == nil && pause(false, .fair) == nil && pause(true, .nominal) == .lowPower
      && pause(false, .serious) == .hot && pause(false, .critical) == .hot)
  print(
    "PASS: capture frame rate by Mac, size and cloud version, key frame count by length, background encoding pauses")

  // Both videos from the same frames.
  let recorded = try await syntheticRecording(
    root.appendingPathComponent("a.mp4"), cloud: root.appendingPathComponent("a.cloud.mp4"), width: 3024, height: 1964,
    frames: 90, rate: 60)
  let original = try VideoFacts(recorded.video)
  let cloud = try VideoFacts(recorded.cloud!)
  assert(
    original.codec == kCMVideoCodecType_HEVC && original.size == (3024, 1964) && original.fps > 59 && !original.audio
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

  // Element positions in cloud pixels and thinned to the web's number of frames, exactly like the contract.
  let localSidecar = try videoQualityFixture("local-sidecar")
  let cases = json(try videoQualityFixture("cases"))
  func web(_ frames: Int, bytes: Int = CloudVideoLimits.standard.elementsMaxBytes) -> CloudVideoLimits {
    var limits = CloudVideoLimits.standard
    limits.elementsMaxFrames = frames
    limits.elementsMaxBytes = bytes
    return limits
  }
  let thinned = cloudElements(
    localSidecar, from: (3024, 1964), to: (1920, 1246), limits: web(cases["maxFrames"] as! Int))
  let contract = try videoQualityFixture("cloud-sidecar")
  assert(
    thinned.map { json($0) as NSDictionary } == json(contract) as NSDictionary,
    String(decoding: thinned ?? Data(), as: UTF8.self))
  assert(thinned.flatMap { try? VideoElementSidecar(data: $0) } != nil)
  assert(cloudElements(localSidecar, from: (3024, 1964), to: (1920, 1246), limits: web(3)) == nil)
  // The size alone can also ask for thinning.
  let whole = cloudElements(localSidecar, from: (3024, 1964), to: (1920, 1246), limits: .standard)!
  let lighter = cloudElements(
    localSidecar, from: (3024, 1964), to: (1920, 1246), limits: web(8000, bytes: whole.count - 1))
  assert(lighter.map { $0.count < whole.count } == true)
  let same = cloudElements(localSidecar, from: (1920, 1246), to: (1920, 1246))
  let tooBig = cloudElements(Data(count: CloudVideoLimits.old.elementsMaxBytes + 1), from: (10, 10), to: (10, 10))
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
    "PASS: element positions are rescaled and thinned for the cloud version exactly like the ADR 0009 fixtures, or left out"
  )

  try await videoQualityUploadTests(
    root: root.appendingPathComponent("upload"), recorded: recorded, small: alone)
  try await videoSafetyTests(root: root.appendingPathComponent("safety"), recorded: recorded, small: alone)
  try await videoPartsTests(root: root.appendingPathComponent("parts"), recorded: recorded, small: alone)
  try await videoLayerSafetyTests(root: root.appendingPathComponent("layer"), recorded: recorded, small: alone)
  try await videoPositionsTests(root: root.appendingPathComponent("positions"), recorded: recorded, small: alone)
  try await videoClickFileTests(root: root.appendingPathComponent("clicks"), recorded: recorded, small: alone)
}

/// What goes to a web that takes only H.264 up to 1920 px, 60.5 s, 16 MiB and 12 key frames, and where the original ends.
@MainActor private func videoQualityUploadTests(root: URL, recorded: RecordingResult, small: RecordingResult)
  async throws
{
  let web = try await VideoCloud(root: root)
  defer { web.restore() }
  let (c, store, topic, target, shots, library) = (web.c, web.store!, web.topic!, web.target, web.shots, web.library!)
  var stayed: [String] = []
  library.onVideoStaysLocal = { index, title, _ in stayed.append(title + " \(index)") }
  let gate = web.gate
  func save(_ names: [String], _ title: String, topic: Topic) async throws -> String {
    let id = try library.enqueue(
      Draft(images: names, comment: "", title: title, topic: topic), root: shots, folders: [topic])
    await library.sync()
    await library.videoTask?.value
    assert(library.lastError == nil && library.jobs().isEmpty, "\(title): \(library.lastError ?? "")")
    return id.uuidString.lowercased()
  }
  let sent = web.sent
  let hevc = try Data(contentsOf: small.video)
  let standard = try Data(contentsOf: recorded.cloud!)

  // Short with its cloud version: that one goes, with at most 12 key frames bound to it.
  try web.item("ready.png", hevc, cloud: standard, frames: 14)
  let ready = try await save(["ready.png"], "Ready", topic: topic)
  assert(
    sent(ready) == (1...12).map { "1/frame-\($0)" }.sorted() + ["1/video"]
      && web.attachments[ready + "/1/video"]?.0 == standard
      && web.attachments[ready + "/1/frame-3"]?.1["x-video-sha256"] == sessionFingerprint(standard), "\(sent(ready))")
  // Too long or too large: the note goes with its poster and the user is told.
  try web.item("long.png", hevc, cloud: standard, ms: 60_501)
  let long = try await save(["long.png"], "Long", topic: topic)
  try web.item("large.png", Data(count: CloudVideoLimits.old.maxBytes + 1))
  let large = try await save(["large.png"], "Large", topic: topic)
  assert(sent(long).isEmpty && sent(large).isEmpty && stayed == ["Long 1", "Large 1"], "\(stayed)")
  // Without a cloud version: the note goes right away; the video follows in the background.
  gate.paused = true
  try web.item("later.png", hevc)
  let later = try await save(["later.png"], "Later", topic: topic)
  assert(sent(later).isEmpty && library.pendingCount == 1 && !library.hasPending(UUID(uuidString: later)!))
  assert(library.videoWaitReason == .lowPower, "the app does not say why the video waits")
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
    let expected = [
      (ready, hevc), (long, hevc), (large, Data(count: CloudVideoLimits.old.maxBytes + 1)), (later, hevc),
    ]
    for (id, mp4) in expected {
      let got = placed(id)
      assert(
        got.mp4 == mp4 && got.markdown.contains("[![Video") && !got.files.keys.contains { $0.hasSuffix(".mp4") },
        "pass \(pass), \(id == ready ? "ready" : id == long ? "long" : id == large ? "large" : "later"): \(got.mp4?.count ?? -1) \(got.markdown)"
      )
    }
    assert(library.videoJobs().allSatisfy { $0.1.sessionID.uuidString.lowercased() != ready })
  }
  // Power is back: H.264 goes to the item, the original on this Mac stays also after the next download.
  gate.paused = false
  await web.finishVideos()
  assert(sent(later) == ["1/frame-1", "1/video"] && library.pendingCount == 0, "\(sent(later))")
  assert(library.videoWaitReason == nil)
  let check = root.appendingPathComponent("check.mp4")
  try web.attachments[later + "/1/video"]!.0.write(to: check)
  let computed = try VideoFacts(check)
  assert(computed.codec == kCMVideoCodecType_H264 && computed.size == (640, 400) && computed.faststart)
  await store.refresh(c)
  assert(placed(later).mp4 == hevc && placed(later).markdown.contains("[![Video"))
  print(
    "PASS: originals are placed and linked by the download, survive the next ones and the cloud version sent later from the background"
  )

  // An annotated video: the web gets a cloud version with the annotations burned in, also when a clean one is ready;
  // the clean original and its layer end in assets/ (an old web, see VideoPartsTests for the new one).
  try web.item("annotated.png", hevc, cloud: standard)
  let annotatedPoster = web.shots.appendingPathComponent("annotated.png")
  let paint = try drawnLayer(CGSize(width: 640, height: 400)) {
    $0.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    $0.fill(CGRect(x: 0, y: 200, width: 320, height: 200))
  }
  try writePNG(paint, to: videoSidecars(annotatedPoster)[3])
  try VideoAnnotations(
    video: .init(width: 640, height: 400, durationMs: 1000),
    annotations: [.init(number: 1, kind: .rectangle, rect: [0, 0, 320, 200], visible: [[0, 1000]])]
  ).data().write(to: videoSidecars(annotatedPoster)[4])
  let annotated = try await web.save(["annotated.png"], "Annotated")
  await web.finishVideos()
  assert(web.sent(annotated) == ["1/frame-1", "1/video"], "\(web.sent(annotated))")
  let burned = root.appendingPathComponent("web.mp4")
  try web.attachments[annotated + "/1/video"]!.0.write(to: burned)
  let webImage = try AVAssetImageGenerator(asset: AVURLAsset(url: burned)).copyCGImage(at: .zero, actualTime: nil)
  assert(redPixel(webImage, x: 100, y: 100), "annotations missing in the cloud version")
  await web.store.refresh(web.c)
  let home = placed(annotated)
  let homeImage = SessionIndex.shared.cloud(
    UUID(uuidString: annotated)!, base: try Topics.checkedDestination(web.target.path))!.files.keys.first {
      $0.hasSuffix(".png")
    }!
  let homeLayer = try VideoLayerFiles.read(
    assetVideoLayer(web.target.appendingPathComponent("assets"), (homeImage as NSString).lastPathComponent))
  let homeFiles = assetVideoFiles(
    web.target.appendingPathComponent("assets"), (homeImage as NSString).lastPathComponent)
  assert(
    home.mp4 == hevc && homeLayer == layerFiles(annotatedPoster)
      && home.markdown.contains("](<assets/" + homeFiles[4].lastPathComponent + ">)"), home.markdown)
  print(
    "PASS: the web gets an annotated video with the annotations burned in, the clean original with its layer stays on this Mac"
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
  try web.item("only.png", hevc)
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
  try web.item("added.png", hevc)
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
