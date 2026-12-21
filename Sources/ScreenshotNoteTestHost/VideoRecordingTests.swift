import AVFoundation
import AppKit
import VideoToolbox

@testable import ScreenshotNoteKit

// Video from screen recording; Markdown parity with the web (tests/video.test.mjs, videoParity).
@MainActor func videoRecordingTests() throws {
  // Size: the longer side at most 1920, even values.
  assert(recordingSize(width: 2880, height: 1800) == (1920, 1200))
  assert(recordingSize(width: 1000, height: 501) == (1000, 500))
  assert(recordingSize(width: 1, height: 1) == (2, 2))
  assert(recordingSize(width: 1800, height: 2880) == (1200, 1920))
  // Duration m:ss like the web's videoDuration.
  assert([500, 59499, 59500, 60500, 0].map(videoDuration) == ["0:01", "0:59", "1:00", "1:01", "0:00"])
  assert(
    RecordingLimits.fps == 20 && RecordingLimits.maxSide == 1920 && RecordingLimits.bitrate == 1_750_000
      && RecordingLimits.maxDuration == 600 && RecordingLimits.maxFrames == 30)
  // 60 s of an iPhone recording at the target bitrate and cap fits in the cloud's 16 MiB limit.
  assert(Double(RecordingLimits.bitrate) * 60 / 8 < Double(CloudAttachment.videoLimit) * 0.8)
  assert(Double(RecordingLimits.peakBytesPerSecond) * 60 < Double(CloudAttachment.videoLimit) * 0.9)
  // Countdown: 3 s by default, only 3/5/10.
  let savedCountdown = UserDefaults.standard.object(forKey: "recordingCountdown")
  UserDefaults.standard.removeObject(forKey: "recordingCountdown")
  assert(recordingCountdown == 3)
  recordingCountdown = 10
  assert(recordingCountdown == 10)
  recordingCountdown = 7
  assert(recordingCountdown == 3)
  if let savedCountdown {
    UserDefaults.standard.set(savedCountdown, forKey: "recordingCountdown")
  } else {
    UserDefaults.standard.removeObject(forKey: "recordingCountdown")
  }
  // Area in display coordinates (origin top left).
  assert(
    displaySourceRect(
      CGRect(x: 100, y: 200, width: 300, height: 400), screen: CGRect(x: 0, y: 0, width: 1440, height: 900))
      == CGRect(x: 100, y: 300, width: 300, height: 400))
  assert(
    displaySourceRect(
      CGRect(x: 1540, y: 100, width: 200, height: 100), screen: CGRect(x: 1440, y: 0, width: 1920, height: 1080))
      == CGRect(x: 100, y: 880, width: 200, height: 100))
  // The encoder gets a bitrate cap; scrolling content at 1920×1200 fits under the cap.
  let settings = recordingVideoSettings(width: 1920, height: 1200)["AVVideoCompressionPropertiesKey"] as! [String: Any]
  assert(
    (settings[kVTCompressionPropertyKey_DataRateLimits as String] as? [Int]) == [RecordingLimits.peakBytesPerSecond, 1]
      && (settings[AVVideoMaxKeyFrameIntervalKey] as? Int) == 60)
  let probe = fm.temporaryDirectory.appendingPathComponent("recorder-\(UUID().uuidString).mp4")
  defer { try? fm.removeItem(at: probe) }
  // Duration from the Shortcuts action: a shorter one applies, a longer or zero one is clamped to 1…600 s.
  let limits = try [nil, 15, 5000, 0].map { (seconds: TimeInterval?) in
    try seconds.map { try ScreenRecorder(output: probe, width: 1920, height: 1200, limit: $0) }
      ?? ScreenRecorder(output: probe, width: 1920, height: 1200)
  }.map(\.limit)
  assert(limits == [RecordingLimits.maxDuration, 15, RecordingLimits.maxDuration, 1])
  let motion = try encodedMotionBytes(seconds: 3)
  assert(motion <= RecordingLimits.peakBytesPerSecond * 3)
  print("PASS: recording size, duration format, limits, countdown setting and region coordinates")
  // A recording into a new session gets the folder a new session starts in, like a screenshot (context needs a folder).
  let initial = Topic(id: "initial", name: "I", detail: "", folder: "/i", combined: false, combinedFile: "N.md")
  let chosen = Topic(id: "chosen", name: "C", detail: "", folder: "/c", combined: false, combinedFile: "N.md")
  assert(
    recordingSessionTopic(composer: nil, hasComposer: false, stored: nil, requested: nil, initial: initial) == initial
      && recordingSessionTopic(composer: nil, hasComposer: false, stored: nil, requested: chosen, initial: initial)
        == chosen
      && recordingSessionTopic(composer: nil, hasComposer: false, stored: chosen, requested: nil, initial: initial)
        == chosen
      && recordingSessionTopic(composer: chosen, hasComposer: true, stored: nil, requested: nil, initial: initial)
        == chosen,
    "recording into a new session falls back to the initial folder")
  print("PASS: recording into a new session without a chosen folder uses the folder a new session starts in")

  // Esc: only during selection, countdown and recording; turning it on is idempotent and turning it off releases the shortcut.
  assert(
    [RecordingController.State.idle, .preparing, .counting, .recording, .finishing].map(\.stopsOnEscape) == [
      false, true, true, true, false,
    ])
  let escape = Hotkeys()
  var escaped: [Int] = []
  escape.callback = { escaped.append($0) }
  assert(!escape.escapeActive)
  assert(escape.setEscape(true) && escape.escapeActive && escape.setEscape(true) && escape.escapeActive)
  assert(escape.setEscape(false) && !escape.escapeActive && escape.setEscape(false))
  // After release, Esc can be registered again.
  let other = Hotkeys()
  assert(other.setEscape(true))
  other.setEscape(false)
  assert(escape.trigger(Hotkeys.escapeID, at: 20) && escaped == [Hotkeys.escapeID])
  print("PASS: temporary Esc hotkey follows the recording state and is released on stop")

  // Scene signature and difference.
  var pixels = [UInt8](repeating: 0, count: 64 * 36 * 4)
  let dark = pixels.withUnsafeBytes { sceneSignature(bgra: $0.baseAddress!, width: 64, height: 36, bytesPerRow: 256) }
  for i in stride(from: 0, to: pixels.count, by: 4) {
    pixels[i] = 255
    pixels[i + 1] = 255
    pixels[i + 2] = 255
  }
  let light = pixels.withUnsafeBytes { sceneSignature(bgra: $0.baseAddress!, width: 64, height: 36, bytesPerRow: 256) }
  assert(dark.count == 32 * 18 && sceneDifference(dark, dark) == 0 && sceneDifference(dark, light) > 0.99)
  // Key frames: always the first, not a small change, at least 500 ms apart; above the limit the smallest change drops out.
  func signature(_ value: UInt8) -> [UInt8] { [UInt8](repeating: value, count: 32 * 18) }
  var selector = KeyFrameSelector<Int>(limit: 3, threshold: 0.04, minGap: 500)
  assert(selector.offer(ms: 0, signature: signature(0)) { 0 })
  assert(!selector.offer(ms: 600, signature: signature(5)) { 1 })
  assert(!selector.offer(ms: 200, signature: signature(200)) { 2 })
  assert(selector.offer(ms: 700, signature: signature(200)) { 3 })
  assert(selector.offer(ms: 1300, signature: signature(150)) { 4 })
  assert(selector.offer(ms: 2000, signature: signature(0)) { 5 })
  assert(selector.frames.map(\.frame) == [0, 3, 5], "\(selector.frames.map(\.frame))")
  assert(selector.frames.first?.ms == 0)
  print("PASS: scene signature, key frame threshold, spacing and 12-frame budget keeping the first frame")

  // Markdown: the same string as the web (videoParity).
  let videoParity =
    "[![Video 0:30](<assets/S-1.png>)](<assets/S-1.mp4>)\n\nPopis 1\n\n![Screenshot 2](<assets/S-2.png>)\n\nPopis 2"
  let blocks = [
    ImageBlock(name: "S-1.png", caption: "Popis 1", videoMs: 30400), ImageBlock(name: "S-2.png", caption: "Popis 2"),
  ]
  assert(renderImageBlocks(blocks, template: nil) == videoParity, renderImageBlocks(blocks, template: nil))
  assert(
    renderImageBlocks(blocks, template: "{number}: {image}")
      == "1: [![Video 0:30](<assets/S-1.png>)](<assets/S-1.mp4>)\n\n2: ![Screenshot 2](<assets/S-2.png>)")
  // A video link is one item with the poster's name; a rename keeps the video.
  let text = "# T\n\n" + videoParity
  assert(imageLinkNames(text) == ["S-1.png", "S-2.png"])
  assert(
    rewriteImageLinks(text, order: ["S-1.png", "S-2.png"], rename: ["S-1.png": "X 1.png"]).contains(
      "[![Video 0:30](<assets/X 1.png>)](<assets/X 1.mp4>)"))
  // A cloud session with a downloaded video renders the same as the web export.
  let info = VideoInfo(durationMs: 30400, width: 1280, height: 720, frames: [.init(file: "1.png", ms: 0)])
  let note = RemoteNote(
    id: UUID(), title: "Rec", comment: "", template: "{screenshots}", captions: ["Popis 1", "Popis 2"],
    images: [.init(index: 1, path: "/1"), .init(index: 2, path: "/2")])
  let infoJSON = try JSONEncoder().encode(info)
  assert(
    cloudSessionBody(
      note, images: ["S-1.png", "S-2.png"], contexts: [1: ["video": Data([1]), "video.json": infoJSON]]) == videoParity
      + "\n")
  print(
    "PASS: video Markdown links the poster to the MP4 like the web export; link parsing and renaming keep the video")

  // Files: the recording next to the poster, reading metadata, assets and download from the cloud.
  let root = fm.temporaryDirectory.appendingPathComponent("video-tests-\(UUID().uuidString)", isDirectory: true)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let image = CGContext(
    data: nil, width: 8, height: 6, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
  let movie = root.appendingPathComponent("raw.mp4")
  try Data([0, 0, 0, 8]).write(to: movie)
  let poster = root.appendingPathComponent("A.png")
  try storeRecording(
    RecordingResult(
      video: movie, durationMs: 4200, width: 8, height: 6, poster: image, frames: [(0, image), (2100, image)],
      startedAt: Date(timeIntervalSince1970: 1_800_000_000.25), elements: Data("{}".utf8)), poster: poster)
  let sides = videoSidecars(poster)
  assert(
    fm.fileExists(atPath: poster.path) && fm.fileExists(atPath: sides[0].path) && !fm.fileExists(atPath: movie.path))
  assert(
    readVideoInfo(sides[1])
      == VideoInfo(
        durationMs: 4200, width: 8, height: 6, frames: [.init(file: "1.png", ms: 0), .init(file: "2.png", ms: 2100)],
        startedAtMs: 1_800_000_000_250))
  // An older video.json without the recording start loads.
  let legacyInfo = try JSONDecoder().decode(
    VideoInfo.self, from: Data("{\"durationMs\":1,\"width\":1,\"height\":1,\"frames\":[]}".utf8))
  assert(legacyInfo.startedAtMs == nil)
  assert(fm.fileExists(atPath: sides[1].appendingPathComponent("2.png").path))
  // The element track (ADR 0007) lies next to the poster, readable only by the owner.
  assert(
    sides[2].lastPathComponent == "A.png.elements.json"
      && (try? fm.attributesOfItem(atPath: sides[2].path)[.posixPermissions] as? Int) == 0o600)
  // Copying and removing an item take the video and its annotation layer with it.
  for file in sides[3...] { try Data([1]).write(to: file) }
  let copy = root.appendingPathComponent("B.png")
  try fm.copyItem(at: poster, to: copy)
  try copyAnnotationSidecar(from: poster, to: copy)
  assert(videoSidecars(copy).allSatisfy { fm.fileExists(atPath: $0.path) })
  removeAnnotatedImage(copy)
  assert(!videoSidecars(copy).contains { fm.fileExists(atPath: $0.path) })
  // Invalid metadata: the item stays an image.
  try Data("{\"durationMs\":600501,\"width\":1,\"height\":1,\"frames\":[]}".utf8).write(
    to: sides[1].appendingPathComponent("video.json"))
  assert(readVideoInfo(sides[1]) == nil)
  // Assets/: render by the files next to the poster.
  let assets = root.appendingPathComponent("assets", isDirectory: true)
  try fm.createDirectory(at: assets, withIntermediateDirectories: true)
  let files = assetVideoFiles(assets, "S-1.png")
  assert(
    files.map(\.lastPathComponent) == [
      "S-1.mp4", "S-1.frames", "S-1.elements.json", "S-1.overlay.png", "S-1.video-annotations.json",
    ])
  try Data([1]).write(to: files[0])
  try fm.createDirectory(at: files[1], withIntermediateDirectories: true)
  try infoJSON.write(to: files[1].appendingPathComponent("video.json"))
  assert(
    screenshotsWithContext(["S-1.png", "S-2.png"], ["Popis 1", "Popis 2"], assets: assets).screenshots == videoParity)
  // Download from the cloud: MP4, frames by time, video.json and a hash for the index; without a video it is deleted.
  let mp4 = Data([0, 0, 0, 24])
  let frame = Data([137, 80, 78, 71])
  let attachments: [RemoteNote.Image.Attachment] = [
    .init(kind: "frame-2", bytes: 4, sha256: "", path: "", media: .init(timestamp_ms: 900)),
    .init(
      kind: "video", bytes: 4, sha256: "", path: "",
      media: .init(duration_ms: 5000, width: 640, height: 360, started_at_ms: 1_800_000_000_000)),
    .init(kind: "frame-1", bytes: 4, sha256: "", path: "", media: .init(timestamp_ms: 0)),
    .init(kind: "frame-3", bytes: 4, sha256: "", path: "", media: .init(timestamp_ms: 50)),
  ]
  let remote = remoteVideoInfo(attachments, downloaded: ["video", "frame-1", "frame-2"])!
  assert(
    remote
      == VideoInfo(
        durationMs: 5000, width: 640, height: 360,
        frames: [.init(file: "1.png", ms: 0), .init(file: "2.png", ms: 900)], startedAtMs: 1_800_000_000_000))
  assert(remoteVideoInfo(attachments.filter { $0.kind != "video" }, downloaded: ["frame-1"]) == nil)
  let synced = root.appendingPathComponent("synced", isDirectory: true)
  try fm.createDirectory(at: synced, withIntermediateDirectories: true)
  let remoteJSON = try JSONEncoder().encode(remote)
  let written = try CloudFolders.shared.writeContextAttachments(
    [1: ["video": mp4, "video.json": remoteJSON, "frame-1": frame, "frame-2": frame]], names: ["1.png"], assets: synced)
  assert(written == ["assets/1.mp4": sessionFingerprint(mp4)])
  assert(
    readVideoInfo(synced.appendingPathComponent("1.frames")) == remote
      && fm.fileExists(atPath: synced.appendingPathComponent("1.frames/2.png").path))
  // A locally changed MP4 is not overwritten or deleted on the next sync.
  try Data([9, 9]).write(to: synced.appendingPathComponent("1.mp4"))
  let kept = try CloudFolders.shared.writeContextAttachments([:], names: ["1.png"], assets: synced, previous: written)
  let local = try Data(contentsOf: synced.appendingPathComponent("1.mp4"))
  assert(kept == written && local == Data([9, 9]))
  try mp4.write(to: synced.appendingPathComponent("1.mp4"))
  // The video is on the server, it just was not downloaded: the local copy stays.
  let retained = try CloudFolders.shared.writeContextAttachments(
    [1: ["video.keep": Data()]], names: ["1.png"], assets: synced, previous: written)
  assert(retained == written)
  assert(fm.fileExists(atPath: synced.appendingPathComponent("1.mp4").path))
  _ = try CloudFolders.shared.writeContextAttachments([:], names: ["1.png"], assets: synced, previous: written)
  assert(
    !fm.fileExists(atPath: synced.appendingPathComponent("1.mp4").path)
      && !fm.fileExists(atPath: synced.appendingPathComponent("1.frames").path))
  print(
    "PASS: recording files beside the poster, copy/remove with the item, assets rendering and cloud download of MP4 and frames"
  )

  // Cloud attachments: type, limit, file name in the queue and screenshot headers.
  let video = CloudAttachment(index: 2, kind: "video", bytes: 10, sha256: "a")
  assert(
    video.filename == "2.mp4" && video.contentType == "video/mp4" && video.sizeLimit == 16 * 1024 * 1024
      && !video.isContext)
  let shot = CloudAttachment(index: 2, kind: "frame-12", bytes: 10, sha256: "b", timestampMs: 900, video: "a")
  assert(shot.filename == "2.frame-12.png" && shot.contentType == "image/png" && shot.sizeLimit == 4 * 1024 * 1024)
  assert(
    CloudAttachment(index: 1, kind: "har", bytes: 1, sha256: "").filename == "1.har"
      && CloudAttachment(index: 1, kind: "context", bytes: 1, sha256: "").contentType == "application/json")
  assert(
    ["context", "har", "video", "frame-1", "frame-12", "frame-30"].allSatisfy(CloudAttachment.validKind)
      && !["frame-31", "frame-0", "poster", "mp4"].contains(where: CloudAttachment.validKind))
  // An older job without the new fields loads unchanged.
  let sized = CloudAttachment(
    index: 1, kind: "video", bytes: 1, sha256: "a", durationMs: 4200, width: 640, height: 360,
    startedAtMs: 1_800_000_000_000)
  let roundTrip = try JSONDecoder().decode(CloudAttachment.self, from: JSONEncoder().encode(sized))
  assert(roundTrip == sized)
  let legacy = try JSONDecoder().decode(
    CloudAttachment.self, from: Data("{\"index\":1,\"kind\":\"har\",\"bytes\":1,\"sha256\":\"x\"}".utf8))
  assert(legacy.timestampMs == nil && legacy.video == nil)
  print("PASS: video and key frame cloud attachments: kinds, MIME types, size limits, queue file names and legacy jobs")
}

// Annotations over video: a canvas without the picture, an annotation layer and burning into the MP4 with the original recording kept aside.
@MainActor func videoAnnotationTests() throws {
  let root = fm.temporaryDirectory.appendingPathComponent("video-annotations-\(UUID().uuidString)", isDirectory: true)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let (width, height) = (64, 48)
  // A short black 64×48 video, 5 frames of 100 ms each.
  func blackVideo(_ url: URL) throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: input,
      sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
      ])
    writer.add(input)
    assert(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    for frame in 0..<5 {
      var buffer: CVPixelBuffer?
      CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
      CVPixelBufferLockBaseAddress(buffer!, [])
      memset(CVPixelBufferGetBaseAddress(buffer!), 0, CVPixelBufferGetDataSize(buffer!))
      CVPixelBufferUnlockBaseAddress(buffer!, [])
      while !input.isReadyForMoreMediaData { usleep(1000) }
      assert(adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10)))
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: 5, timescale: 10))
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    assert(writer.status == .completed, "\(String(describing:writer.error))")
  }
  // Pixel color of the first frame (x from the left, y from the top).
  func pixel(_ url: URL, x: Int, y: Int) -> (r: Int, g: Int, b: Int) {
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let image = try! generator.copyCGImage(at: .zero, actualTime: nil)
    var data = [UInt8](repeating: 0, count: width * height * 4)
    let context = CGContext(
      data: &data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let i = (y * width + x) * 4
    return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
  }
  // Canvas: no layer without annotations; with an annotation transparent outside the shape and at the picture's size.
  let poster = NSImage(size: NSSize(width: width, height: height))
  poster.lockFocus()
  NSColor.black.setFill()
  NSRect(x: 0, y: 0, width: width, height: height).fill()
  poster.unlockFocus()
  let canvas = DrawingView(image: poster, frame: NSRect(x: 0, y: 0, width: 320, height: 240))
  let videoSize = CGSize(width: width * 2, height: height * 2)
  let none = try canvas.overlay(size: videoSize)
  assert(none == nil)
  // A filled top-left corner: a thick rectangle over the whole left half of the top half.
  canvas.marks = [
    Mark(
      tool: .rectangle, points: [NSPoint(x: 8, y: 30), NSPoint(x: 24, y: 42)], color: .red, width: 12, text: "",
      bold: false, italic: false, underline: false, fontSize: 28)
  ]
  let overlay = try canvas.overlay(size: videoSize)!
  assert(overlay.width == width * 2 && overlay.height == height * 2)
  var alpha = [UInt8](repeating: 0, count: width * height * 4)
  CGContext(
    data: &alpha, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.draw(
      overlay, in: CGRect(x: 0, y: 0, width: width, height: height))
  // Bitmap rows go from the top: point (16,36) in picture coordinates is row 11.
  assert(alpha[(11 * width + 16) * 4 + 3] > 200 && alpha[(40 * width + 56) * 4 + 3] == 0)
  print("PASS: video annotation canvas renders marks only on a transparent overlay at the video size")

  // Burning in: annotations in the video in the right place, the rest of the picture unchanged, duration kept.
  let source = root.appendingPathComponent("source.mp4")
  try blackVideo(source)
  let burned = root.appendingPathComponent("burned.mp4")
  try burnVideoOverlay(VideoLayer(overlay: overlay), source: source, to: burned)
  let mark = pixel(burned, x: 16, y: 11)
  let empty = pixel(burned, x: 56, y: 40)
  assert(mark.r > 150 && mark.g < 90 && empty.r < 50 && empty.g < 50, "\(mark) \(empty)")
  let sourceDuration = AVURLAsset(url: source).duration.seconds
  let burnedDuration = AVURLAsset(url: burned).duration.seconds
  assert(abs(sourceDuration - burnedDuration) < 0.15, "\(sourceDuration) \(burnedDuration)")
  // Item: the MP4 never changes; the layer lies next to it and the key frame gets the annotations, the clean one is kept aside.
  let annotations = canvas.videoAnnotations(.init(width: width, height: height, durationMs: 500))
  func apply(_ poster: URL, _ annotations: [VideoAnnotations.Item]) throws {
    try commitVideoAnnotations(
      poster: poster,
      prepared: prepareVideoAnnotations(
        poster: poster, annotations: annotations, layer: VideoLayer(overlay: annotations.isEmpty ? nil : overlay)))
  }
  let item = root.appendingPathComponent("item.png")
  let sides = videoSidecars(item)
  let originals = videoOriginals(item)
  try fm.createDirectory(at: sides[1], withIntermediateDirectories: true)
  try fm.copyItem(at: source, to: sides[0])
  let black = CGContext(
    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  black.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
  black.fill(CGRect(x: 0, y: 0, width: width, height: height))
  try writePNG(black.makeImage()!, to: sides[1].appendingPathComponent("1.png"))
  try JSONEncoder().encode(
    VideoInfo(durationMs: 500, width: width, height: height, frames: [.init(file: "1.png", ms: 0)])
  ).write(to: sides[1].appendingPathComponent("video.json"))
  let raw = try Data(contentsOf: source)
  let rawFrame = try Data(contentsOf: sides[1].appendingPathComponent("1.png"))
  let data: (URL) -> Data = { (try? Data(contentsOf: $0)) ?? Data() }
  func framePixel(_ url: URL) -> UInt8 {
    let image = NSBitmapImageRep(data: data(url))!.cgImage!
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    CGContext(
      data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.draw(
        image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return bytes[(11 * width + 16) * 4]
  }
  // Preparation does not change the item.
  let prepared = try prepareVideoAnnotations(
    poster: item, annotations: annotations, layer: VideoLayer(overlay: overlay))!
  assert(data(sides[0]) == raw && !fm.fileExists(atPath: originals.path) && VideoLayerFiles(poster: item) == nil)
  let cloud = videoCloudVersion(item)
  try fm.createDirectory(at: cloud.deletingLastPathComponent(), withIntermediateDirectories: true)
  try Data([1]).write(to: cloud)
  try commitVideoAnnotations(poster: item, prepared: prepared)
  assert(!fm.fileExists(atPath: prepared.path))
  // Neither the original nor the cloud version is encoded again.
  assert(data(sides[0]) == raw && data(cloud) == Data([1]) && !hasBurnedAnnotations(item))
  assert(data(originals.appendingPathComponent("1.png")) == rawFrame && readVideoInfo(sides[1]) != nil)
  assert(framePixel(sides[1].appendingPathComponent("1.png")) > 150 && framePixel(sides[3]) > 150)
  let picture = NSBitmapImageRep(data: data(sides[3]))!
  assert(picture.pixelsWide == width && picture.pixelsHigh == height && picture.hasAlpha)
  assert(VideoLayerFiles(poster: item)?.annotations?.annotations == annotations && annotations[0].kind == .rectangle)
  assert((try? fm.attributesOfItem(atPath: sides[4].path)[.posixPermissions] as? Int) == 0o600)
  // A further edit starts from the clean frames, not the already annotated ones.
  let annotatedFrame = data(sides[1].appendingPathComponent("1.png"))
  try apply(item, annotations)
  assert(
    data(sides[0]) == raw && data(sides[1].appendingPathComponent("1.png")) == annotatedFrame
      && data(originals.appendingPathComponent("1.png")) == rawFrame)
  try apply(item, [])
  assert(
    data(sides[0]) == raw && data(sides[1].appendingPathComponent("1.png")) == rawFrame
      && !fm.fileExists(atPath: originals.path) && !sides[3...].contains { fm.fileExists(atPath: $0.path) })
  // Without annotations before and after nothing changes.
  try apply(item, [])
  assert(data(sides[0]) == raw && data(cloud) == Data([1]))
  // A missing key frame: an error, the item stays unchanged and no temporary folder is left.
  let broken = root.appendingPathComponent("broken.png")
  let brokenSides = videoSidecars(broken)
  try fm.createDirectory(at: brokenSides[1], withIntermediateDirectories: true)
  try Data([0, 1, 2, 3]).write(to: brokenSides[0])
  try fm.copyItem(
    at: sides[1].appendingPathComponent("video.json"), to: brokenSides[1].appendingPathComponent("video.json"))
  var failed = false
  do { try apply(broken, annotations) } catch { failed = true }
  assert(failed && VideoLayerFiles(poster: broken) == nil && !fm.fileExists(atPath: videoOriginals(broken).path))
  assert(((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).allSatisfy { !$0.hasPrefix(".") })
  // Copying and removing an item take the clean frames with it (they are in the screenshots folder).
  try apply(item, annotations)
  let copy = root.appendingPathComponent("copy.png")
  try Data().write(to: copy)
  try copyAnnotationSidecar(from: item, to: copy)
  assert(
    fm.fileExists(atPath: videoOriginals(copy).path) && VideoLayerFiles(poster: copy) == VideoLayerFiles(poster: item))
  removeAnnotatedImage(copy)
  assert(!fm.fileExists(atPath: videoOriginals(copy).path))
  print(
    "PASS: annotations are a layer next to an unchanged MP4 and burn only into key frames; clean frames are kept for re-editing and restored without marks"
  )

  // An older version burned the annotations and parked the clean recording: nothing is drawn over it until an edit.
  func old(_ name: String) throws -> URL {
    let poster = root.appendingPathComponent(name)
    let sides = videoSidecars(poster)
    try Data([1]).write(to: poster)
    try fm.createDirectory(at: videoOriginals(poster), withIntermediateDirectories: true)
    try fm.copyItem(at: burned, to: sides[0])
    try fm.copyItem(at: source, to: videoOriginals(poster).appendingPathComponent("video.mp4"))
    try rawFrame.write(to: videoOriginals(poster).appendingPathComponent("1.png"))
    try annotatedFrame.write(to: sides[1].appendingPathComponent("1.png"))
    try fm.copyItem(
      at: item.appendingPathExtension("frames").appendingPathComponent("video.json"),
      to: sides[1].appendingPathComponent("video.json"))
    try fm.createDirectory(at: videoCloudVersion(poster).deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1]).write(to: videoCloudVersion(poster))
    return poster
  }
  let legacy = try old("legacy.png")
  let legacySides = videoSidecars(legacy)
  assert(VideoLayer(poster: legacy) == nil && data(cleanVideo(legacy)) == raw)
  try apply(legacy, annotations)
  assert(
    data(legacySides[0]) == raw && !hasBurnedAnnotations(legacy) && VideoLayer(poster: legacy) != nil
      && !fm.fileExists(atPath: videoCloudVersion(legacy).path) && data(cleanVideo(legacy)) == raw)
  // Interrupted before its last step: burned video, clean one parked, layer written. No double drawing, no loss, and the
  // next save finishes it.
  let half = try old("half.png")
  let halfSides = videoSidecars(half)
  for n in 3...4 { try fm.copyItem(at: legacySides[n], to: halfSides[n]) }
  try fm.createDirectory(at: halfSides[1].appendingPathComponent(".backup-x"), withIntermediateDirectories: true)
  assert(VideoLayer(poster: half) == nil && data(cleanVideo(half)) == raw && !interruptedVideoCommit(half).isEmpty)
  try apply(half, annotations)
  assert(
    data(halfSides[0]) == raw && VideoLayer(poster: half) != nil && interruptedVideoCommit(half).isEmpty
      && VideoLayerFiles(poster: half)?.annotations?.annotations.count == 1)
  // A failed last step (a folder in place of the MP4) puts everything back.
  let stuck = try old("stuck.png")
  let stuckSides = videoSidecars(stuck)
  try fm.removeItem(at: stuckSides[0])
  try fm.createDirectory(at: stuckSides[0], withIntermediateDirectories: true)
  failed = false
  do { try apply(stuck, annotations) } catch { failed = true }
  assert(
    failed && data(cleanVideo(stuck)) == raw && !stuckSides[3...].contains { fm.fileExists(atPath: $0.path) }
      && interruptedVideoCommit(stuck).isEmpty)
  // Removing all annotations of an old item brings the clean recording back too.
  let cleared = try old("cleared.png")
  try apply(cleared, [])
  assert(
    data(videoSidecars(cleared)[0]) == raw
      && data(videoSidecars(cleared)[1].appendingPathComponent("1.png")) == rawFrame
      && !fm.fileExists(atPath: videoOriginals(cleared).path) && VideoLayer(poster: cleared) == nil)
  print(
    "PASS: a video with burned annotations becomes clean with a layer at the next edit, also after an interruption or an error, and is never drawn twice"
  )

  // A reopened session has no editable document: its layer stays under the new annotations.
  let reopened = root.appendingPathComponent("reopened.png")
  try copyAnnotationSidecar(from: item, to: reopened)
  try? fm.removeItem(at: annotationSidecar(reopened))
  try fm.removeItem(at: videoOriginals(reopened))
  let second = try drawnLayer(CGSize(width: width, height: height)) {
    $0.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
    $0.fill(CGRect(x: 50, y: 0, width: 14, height: 14))
  }
  let added = VideoAnnotations.Item(number: 7, kind: .rectangle, rect: [50, 34, 14, 14], visible: [[0, 500]])
  for _ in 1...2 {
    try commitVideoAnnotations(
      poster: reopened,
      prepared: prepareVideoAnnotations(poster: reopened, annotations: [added], layer: VideoLayer(overlay: second)))
    let layer = VideoLayerFiles(poster: reopened)!
    assert(layer.annotations?.annotations == annotations + [added] && framePixel(videoSidecars(reopened)[3]) > 150)
  }
  try apply(reopened, [])
  assert(VideoLayerFiles(poster: reopened) == VideoLayerFiles(poster: item))
  print("PASS: new annotations of a reopened video are added over its layer and removing them brings that layer back")

  // Export with annotations: a burned copy, the item unchanged; cancelling or an error leaves nothing at the target.
  let target = root.appendingPathComponent("export.mp4")
  failed = false
  do { try exportVideoWithAnnotations(poster: item, to: target, cancelled: { true }) } catch is CancellationError {
    failed = true
  }
  assert(failed && !fm.fileExists(atPath: target.path))
  try Data([1]).write(to: target)
  try exportVideoWithAnnotations(poster: item, to: target)
  assert(pixel(target, x: 16, y: 11).r > 150 && pixel(target, x: 56, y: 40).r < 50 && data(sides[0]) == raw)
  print("PASS: export with annotations burns a copy, can be cancelled and leaves the item unchanged")
}

/// Encodes a scrolling pattern (like a page scroll) with the recording settings and returns the MP4 size.
func encodedMotionBytes(seconds: Int, width: Int = 1920, height: Int = 1200) throws -> Int {
  let url = fm.temporaryDirectory.appendingPathComponent("noise-\(UUID().uuidString).mp4")
  defer { try? fm.removeItem(at: url) }
  let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
  let input = AVAssetWriterInput(
    mediaType: .video, outputSettings: recordingVideoSettings(width: width, height: height))
  let adaptor = AVAssetWriterInputPixelBufferAdaptor(
    assetWriterInput: input,
    sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height,
    ])
  writer.add(input)
  guard writer.startWriting() else { throw writer.error ?? CloudFailure.invalid }
  writer.startSession(atSourceTime: .zero)
  for frame in 0..<(seconds * Int(RecordingLimits.fps)) {
    while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
    var buffer: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
    guard let buffer else { throw CloudFailure.invalid }
    CVPixelBufferLockBaseAddress(buffer, [])
    let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt64.self)
    for i in 0..<(CVPixelBufferGetBytesPerRow(buffer) * height / 8) {
      base[i] = UInt64(truncatingIfNeeded: i / 64 + frame * 997) &* 0x0101_0101_0101_0101
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: RecordingLimits.fps))
  }
  input.markAsFinished()
  let done = DispatchSemaphore(value: 0)
  writer.finishWriting { done.signal() }
  done.wait()
  guard writer.status == .completed else { throw writer.error ?? CloudFailure.invalid }
  return try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
}
