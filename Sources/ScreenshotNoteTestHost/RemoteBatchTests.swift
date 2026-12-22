import AVFoundation
import AppKit
import CryptoKit
import Foundation
import ImageIO
import ScreenshotNoteLink
import UniformTypeIdentifiers

@testable import ScreenshotNoteKit

private struct BatchTestError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

/// Batches from Photos: resuming, fingerprint, PNG conversion, order, result of a repeated batch, duplicates, persistent records.
func remoteBatchTests() async throws {
  func check(_ condition: Bool, _ message: String) throws { if !condition { throw BatchTestError(message: message) } }
  func image(width: Int, type: UTType) -> Data {
    let context = CGContext(
      data: nil, width: width, height: 10, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: 10))
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, context.makeImage()!, nil)
    _ = CGImageDestinationFinalize(dest)
    return data as Data
  }
  func width(_ url: URL) -> Int? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    else { return nil }
    return p[kCGImagePropertyPixelWidth] as? Int
  }
  func item(_ id: String, _ data: Data, _ ext: String, at seconds: TimeInterval, kind: ItemKind = .screenshot)
    -> ItemHeader
  {
    ItemHeader(
      id: id, kind: kind, createdAt: Date(timeIntervalSince1970: seconds), byteCount: Int64(data.count),
      sha256: Data(SHA256.hash(data: data)), fileExtension: ext)
  }
  /// The reply to a message, or nil when it ended without a reply.
  func send(_ receiver: RemoteBatchReceiver, _ message: LinkMessage, body: Data = Data(), device: UUID) async
    -> LinkMessage?
  {
    await withCheckedContinuation { c in
      DispatchQueue.main.async {
        var once = false
        _ = receiver.handle(
          message, body: body, device: device,
          reply: {
            if !once {
              once = true
              c.resume(returning: $0)
            }
          },
          finished: {
            if !once {
              once = true
              c.resume(returning: nil)
            }
          })
      }
    }
  }
  func result(_ reply: LinkMessage?) -> BatchResult? {
    if case .batchResult(let r) = reply { return r }
    return nil
  }
  func upload(
    _ receiver: RemoteBatchReceiver, _ header: BatchHeader, _ data: [String: Data], device: UUID,
    from offsets: [String: Int64] = [:], chunk size: Int = 7
  ) async {
    for item in header.items {
      let body = data[item.id]!
      let start = Int(offsets[item.id] ?? 0)
      var offset = start
      while offset < body.count {
        let end = min(offset + size, body.count)
        _ = await send(
          receiver, .chunk(ChunkHeader(batchID: header.batchID, itemID: item.id, offset: Int64(offset))),
          body: body.subdata(in: offset..<end), device: device)
        offset = end
      }
    }
  }

  let root = FileManager.default.temporaryDirectory.appendingPathComponent(
    "ScreenshotNote-BatchTest-" + UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let phone = UUID()
  let target = SessionRef.existing(id: "session-1")
  var delivered: [RemoteBatchReceiver.Delivery] = []
  var accepts = true
  func make() -> RemoteBatchReceiver {
    let r = RemoteBatchReceiver(root: root)
    r.resolve = { ref in
      if case .existing(let id) = ref, id == "gone" { return .reject(.unknownSession) }
      return .append(sessionID: "session-1", notices: [])
    }
    r.deliver = {
      delivered.append($0)
      return accepts
    }
    return r
  }
  var receiver = make()

  // Two items, PNG and JPEG; they go into the session as PNGs ordered by capture date.
  let png = image(width: 30, type: .png)
  let jpg = image(width: 20, type: .jpeg)
  let late = item("photo-late", png, "png", at: 2000)
  let early = item("photo-early", jpg, "jpg", at: 1000)
  let first = BatchHeader(batchID: UUID(), target: target, items: [late, early])
  guard case .resume(let state) = await send(receiver, .batchBegin(first), device: phone) else {
    throw BatchTestError(message: "begin did not resume")
  }
  try check(state.received == ["photo-late": 0, "photo-early": 0], "fresh resume: \(state.received)")
  await upload(receiver, first, ["photo-late": png, "photo-early": jpg], device: phone)
  let firstResult = result(await send(receiver, .batchEnd(batchID: first.batchID), device: phone))
  try check(
    firstResult?.failure == nil && firstResult?.delivered == 2 && firstResult?.sessionID == "session-1",
    "first batch: \(String(describing:firstResult))")
  try check(
    delivered.count == 1 && delivered[0].files.map { width($0) } == [20, 30],
    "order and PNG: \(delivered.map{$0.files.map{width($0)}})")
  try check(
    delivered[0].files.allSatisfy { (try? Data(contentsOf: $0).prefix(4)) == Data([0x89, 0x50, 0x4E, 0x47]) },
    "files are PNG")
  print(
    "PASS: a batch from iPhone Photos arrives in chunks, passes its checksums and goes to review as PNGs ordered by capture time"
  )

  // A repeated batch gets the saved result even after an app restart; nothing is delivered again.
  receiver = make()
  try check(
    result(await send(receiver, .batchBegin(first), device: phone)) == firstResult && delivered.count == 1,
    "retried batch")
  // The same items in a new batch are skipped as duplicates.
  let again = BatchHeader(batchID: UUID(), target: target, items: [late])
  _ = await send(receiver, .batchBegin(again), device: phone)
  await upload(receiver, again, ["photo-late": png], device: phone)
  let dupe = result(await send(receiver, .batchEnd(batchID: again.batchID), device: phone))
  try check(
    dupe?.delivered == 0 && dupe?.skippedDuplicates == 1 && dupe?.notices == [.duplicatesSkipped]
      && delivered.count == 1, "duplicates: \(String(describing:dupe))")
  // A discarded review releases the fingerprints; the same photo can then be sent again.
  try check(
    delivered[0].keys.count == 2 && delivered[0].keys.allSatisfy { $0.hasPrefix("session-1\n") },
    "keys: \(delivered[0].keys)")
  receiver.release(delivered[0].keys)
  let resent = BatchHeader(batchID: UUID(), target: target, items: [late])
  _ = await send(receiver, .batchBegin(resent), device: phone)
  await upload(receiver, resent, ["photo-late": png], device: phone)
  try check(
    result(await send(receiver, .batchEnd(batchID: resent.batchID), device: phone))?.delivered == 1
      && delivered.count == 2, "released item delivered again")
  delivered.removeLast()
  print(
    "PASS: a retried batch gets its stored result after a restart and items already delivered to the target are skipped as duplicates until their review is discarded"
  )

  // An interrupted transfer resumes from the received bytes.
  let more = image(width: 40, type: .png)
  let next = item("photo-next", more, "png", at: 3000)
  let resumed = BatchHeader(batchID: UUID(), target: target, items: [next])
  _ = await send(receiver, .batchBegin(resumed), device: phone)
  _ = await send(
    receiver, .chunk(ChunkHeader(batchID: resumed.batchID, itemID: "photo-next", offset: 0)), body: more.prefix(10),
    device: phone)
  receiver = make()
  guard case .resume(let half) = await send(receiver, .batchBegin(resumed), device: phone) else {
    throw BatchTestError(message: "no resume")
  }
  try check(half.received == ["photo-next": 10], "resume offset: \(half.received)")
  // A gap in the write ends the batch.
  try check(
    result(
      await send(
        receiver, .chunk(ChunkHeader(batchID: resumed.batchID, itemID: "photo-next", offset: 20)),
        body: more.subdata(in: 20..<30), device: phone))?.failure == .internalError, "gap rejected")
  _ = await send(receiver, .batchBegin(resumed), device: phone)
  await upload(receiver, resumed, ["photo-next": more], device: phone, from: ["photo-next": 10])
  try check(
    result(await send(receiver, .batchEnd(batchID: resumed.batchID), device: phone))?.delivered == 1
      && delivered.count == 2, "resumed batch delivered")
  print("PASS: an interrupted batch resumes from the bytes the Mac already has; a gap in the chunks ends the batch")

  // Corrupt data, a vanished target, not taken for review, and video for now fail without a record.
  let broken = item("photo-broken", more, "png", at: 4000)
  let bad = BatchHeader(batchID: UUID(), target: target, items: [broken])
  _ = await send(receiver, .batchBegin(bad), device: phone)
  await upload(
    receiver, bad, ["photo-broken": png.prefix(more.count) + Data(count: max(0, more.count - png.count))], device: phone
  )
  try check(
    result(await send(receiver, .batchEnd(batchID: bad.batchID), device: phone))?.failure == .checksumMismatch,
    "checksum")
  try check(
    result(
      await send(
        receiver, .batchBegin(BatchHeader(batchID: UUID(), target: .existing(id: "gone"), items: [next])), device: phone
      ))?.failure == .unknownSession, "gone target")
  accepts = false
  let refused = BatchHeader(batchID: UUID(), target: target, items: [item("photo-refused", more, "png", at: 5000)])
  _ = await send(receiver, .batchBegin(refused), device: phone)
  await upload(receiver, refused, ["photo-refused": more], device: phone)
  try check(
    result(await send(receiver, .batchEnd(batchID: refused.batchID), device: phone))?.failure == .internalError,
    "refused delivery")
  accepts = true
  guard case .resume = await send(receiver, .batchBegin(refused), device: phone) else {
    throw BatchTestError(message: "refused batch not retried")
  }
  try check(
    result(await send(receiver, .batchEnd(batchID: refused.batchID), device: phone))?.delivered == 1,
    "refused batch delivered on retry")
  let clip = Data(repeating: 7, count: 16)
  let video = BatchHeader(
    batchID: UUID(), target: target, items: [item("clip", clip, "mp4", at: 6000, kind: .screenRecording)])
  _ = await send(receiver, .batchBegin(video), device: phone)
  await upload(receiver, video, ["clip": clip], device: phone)
  try check(
    result(await send(receiver, .batchEnd(batchID: video.batchID), device: phone))?.failure == .internalError,
    "unreadable video")
  print(
    "PASS: a corrupted item, a vanished target or a delivery the Mac did not take fails the batch without recording it; the retry then delivers"
  )

  // A portrait recording from the iPhone (65 s, 30 fps): converted to 20 fps, rotated per the iPhone, one video.
  let recording = try portraitRecording(seconds: 65)
  let movie = BatchHeader(
    batchID: UUID(), target: target,
    items: [
      item("recording", recording, "mov", at: 7000, kind: .screenRecording), item("after", more, "png", at: 8000),
    ])
  _ = await send(receiver, .batchBegin(movie), device: phone)
  await upload(receiver, movie, ["recording": recording, "after": more], device: phone, chunk: FrameCodec.chunkSize)
  let movieResult = result(await send(receiver, .batchEnd(batchID: movie.batchID), device: phone))
  try check(
    movieResult?.failure == nil && movieResult?.delivered == 2, "video batch: \(String(describing:movieResult))")
  let parts = delivered.last!.files
  try check(parts.count == 2, "the video and the photo: \(parts.map(\.lastPathComponent))")
  // Over the length of one part (10 min in the app) it is split, each part with a caption.
  let cut = fm.temporaryDirectory.appendingPathComponent("cut-" + UUID().uuidString)
  try fm.createDirectory(at: cut, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: cut) }
  let raw = cut.appendingPathComponent("raw")
  try recording.write(to: raw)
  let split = try RemoteVideo.store(raw, fileExtension: "mov", into: cut, length: 60) { "part-\($0).png" }
  let infos = [readVideoInfo(videoSidecars(parts[0])[1])] + split.map { readVideoInfo(videoSidecars($0.poster)[1]) }
  try check(infos.allSatisfy { $0 != nil }, "video sidecars")
  let durations = infos.compactMap { $0?.durationMs }
  try check(
    durations.count == 3 && abs(durations[0] - 65000) <= 200 && abs(durations[1] - 60000) <= 100
      && abs(durations[2] - 5000) <= 200,
    "part lengths: \(durations)")
  try check(
    infos.allSatisfy { $0?.width == 128 && $0?.height == 256 } && width(parts[0]) == 128,
    "portrait orientation: \(infos.map{($0?.width,$0?.height)})")
  let asset = AVURLAsset(url: videoSidecars(parts[0])[0])
  let fps = asset.tracks(withMediaType: .video).first?.nominalFrameRate ?? 0
  try check(abs(fps - Float(RecordingLimits.fps)) < 1, "frame rate \(fps)")
  let notes = delivered.last!.notes
  try check(
    notes.isEmpty && split.count == 2 && split.allSatisfy { $0.caption != nil }
      && split[0].caption != split[1].caption, "part captions: \(notes) \(split.map(\.caption))")
  // The same video again is a duplicate; the converted parts are deleted.
  let deliveredBefore = delivered.count
  let movieAgain = BatchHeader(batchID: UUID(), target: target, items: [movie.items[0]])
  _ = await send(receiver, .batchBegin(movieAgain), device: phone)
  await upload(receiver, movieAgain, ["recording": recording], device: phone, chunk: FrameCodec.chunkSize)
  let movieDupe = result(await send(receiver, .batchEnd(batchID: movieAgain.batchID), device: phone))
  try check(
    movieDupe?.skippedDuplicates == 1 && movieDupe?.delivered == 0 && delivered.count == deliveredBefore,
    "video duplicate: \(String(describing:movieDupe))")
  // A short remainder is added to the last part, a longer one starts a new part.
  try check(
    RemoteVideo.ranges(duration: 600.3).count == 1 && RemoteVideo.ranges(duration: 600.6).count == 2
      && RemoteVideo.ranges(duration: 1200.4).map(\.end) == [600, 1200.4], "part ranges")
  print(
    "PASS: a screen recording from iPhone becomes a Mac recording (20 fps, upright) and anything over 10 min is split into captioned parts"
  )
}

/// Cleanup and limits of staged parts, progress and result for the HUD, fingerprint per file.
func remoteStagingTests() async throws {
  func check(_ condition: Bool, _ message: String) throws { if !condition { throw BatchTestError(message: message) } }
  func send(_ receiver: RemoteBatchReceiver, _ message: LinkMessage, body: Data = Data(), device: UUID) async
    -> LinkMessage?
  {
    await withCheckedContinuation { c in
      DispatchQueue.main.async {
        var once = false
        _ = receiver.handle(
          message, body: body, device: device,
          reply: {
            if !once {
              once = true
              c.resume(returning: $0)
            }
          },
          finished: {
            if !once {
              once = true
              c.resume(returning: nil)
            }
          })
      }
    }
  }
  func item(_ id: String, _ data: Data, at seconds: TimeInterval) -> ItemHeader {
    ItemHeader(
      id: id, kind: .screenshot, createdAt: Date(timeIntervalSince1970: seconds), byteCount: Int64(data.count),
      sha256: Data(SHA256.hash(data: data)), fileExtension: "png")
  }
  func files(_ url: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: url.path)) ?? []).sorted() }
  let root = fm.temporaryDirectory.appendingPathComponent("ScreenshotNote-StagingTest-" + UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  let phone = UUID()
  let target = SessionRef.existing(id: "session-1")
  let receiver = RemoteBatchReceiver(root: root)
  receiver.resolve = { _ in .append(sessionID: "session-1", notices: []) }
  var delivered: [RemoteBatchReceiver.Delivery] = []
  receiver.deliver = {
    delivered.append($0)
    return true
  }
  var progress: [Int64] = []
  var results: [BatchResult] = []
  receiver.onProgress = { _, _, received, _ in progress.append(received) }
  receiver.onResult = { _, _, result in results.append(result) }

  // A new export of the same item (different content) discards the surviving part.
  let pixel = Data(repeating: 1, count: 40)
  let other = Data(repeating: 2, count: 40)
  let batchID = UUID()
  let first = BatchHeader(batchID: batchID, target: target, items: [item("photo", pixel, at: 1)])
  _ = await send(receiver, .batchBegin(first), device: phone)
  _ = await send(
    receiver, .chunk(ChunkHeader(batchID: batchID, itemID: "photo", offset: 0)), body: pixel.prefix(16), device: phone)
  let stale = files(receiver.batchDirectory(phone, batchID))
  let reexport = BatchHeader(batchID: batchID, target: target, items: [item("photo", other, at: 1)])
  guard case .resume(let state) = await send(receiver, .batchBegin(reexport), device: phone) else {
    throw BatchTestError(message: "re-export not resumed")
  }
  try check(
    stale.count == 1 && state.received == ["photo": 0] && files(receiver.batchDirectory(phone, batchID)).isEmpty,
    "superseded part: \(stale) \(state.received)")
  try check(progress == [0, 16, 0], "progress: \(progress)")

  // Per-iPhone limit: an abandoned batch gives way to a new one, a batch that is too large is rejected, the same as a full disk.
  receiver.stagingLimit = 60
  let abandoned = UUID()
  _ = await send(
    receiver, .batchBegin(BatchHeader(batchID: abandoned, target: target, items: [item("old", pixel, at: 2)])),
    device: phone)
  _ = await send(
    receiver, .chunk(ChunkHeader(batchID: abandoned, itemID: "old", offset: 0)), body: pixel.prefix(30), device: phone)
  let fresh = BatchHeader(batchID: UUID(), target: target, items: [item("new", other, at: 3)])
  guard case .resume = await send(receiver, .batchBegin(fresh), device: phone) else {
    throw BatchTestError(message: "fresh batch not resumed")
  }
  try check(
    !fm.fileExists(atPath: receiver.batchDirectory(phone, abandoned).path), "abandoned batch removed over the limit")
  let huge = BatchHeader(batchID: UUID(), target: target, items: [item("a", pixel, at: 4), item("b", other, at: 5)])
  guard case .batchResult(let tooBig) = await send(receiver, .batchBegin(huge), device: phone) else {
    throw BatchTestError(message: "huge batch accepted")
  }
  try check(tooBig.failure == .internalError, "over the limit: \(tooBig)")
  receiver.stagingLimit = RemoteBatchReceiver.maxStagingPerDevice
  receiver.freeSpace = { Int64(RemoteBatchReceiver.reserve) + 10 }
  guard
    case .batchResult(let full) = await send(
      receiver, .batchBegin(BatchHeader(batchID: UUID(), target: target, items: [item("c", pixel, at: 6)])),
      device: phone)
  else { throw BatchTestError(message: "full disk accepted") }
  try check(full.failure == .diskFull, "full disk: \(full)")
  receiver.freeSpace = { nil }
  print(
    "PASS: staging per iPhone: a re-export drops superseded parts, abandoned batches make room under the limit, too large a batch or a full disk is refused up front"
  )

  // The HUD gets the result; the delivery carries a fingerprint for each file.
  let context = CGContext(
    data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
  context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
  let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
  let photo = BatchHeader(batchID: UUID(), target: target, items: [item("shot", png, at: 7)], missingItemIDs: ["gone"])
  _ = await send(receiver, .batchBegin(photo), device: phone)
  _ = await send(
    receiver, .chunk(ChunkHeader(batchID: photo.batchID, itemID: "shot", offset: 0)), body: png, device: phone)
  let ended = await send(receiver, .batchEnd(batchID: photo.batchID), device: phone)
  try check(
    results.last?.delivered == 1 && results.last?.notices == [.itemsMissingOnPhone],
    "result for HUD: \(results) \(String(describing:ended))")
  try check(
    delivered.last.map { d in d.files.map(\.lastPathComponent).allSatisfy { d.fileKeys[$0] == d.keys.first } } == true,
    "file keys")
  try check(
    RemoteHUD.lines(results.last!) == [L("link.remote.someSelectedItemsNo")]
      && RemoteHUD.lines(full).count == 1, "HUD lines")
  print(
    "PASS: the receive HUD gets progress and the result with its notices; each delivered file carries its item key so removing it frees the item"
  )
}

/// Batch target: a session in the Trash gets a stable replacement, a lost team is noAccess.
func remoteTargetTests() throws {
  func check(_ condition: Bool, _ message: String) throws { if !condition { throw BatchTestError(message: message) } }
  let folder = UUID()
  let topic = Topic(
    id: "cloud-remote", name: "Cloud", detail: "", folder: "", combined: false, combinedFile: "N.md",
    cloudFolderID: folder)
  func record(_ id: String, title: String, trashed: Bool, folder: UUID) -> SessionRecord {
    var r = SessionRecord(
      id: id, file: "/tmp/\(id).md", start: 0, length: 1, hash: "", heading: "", title: title, comment: "",
      template: defaultMarkdownTemplate, images: [], notes: [:], combined: false, footer: "", files: [:], seen: 1)
    r.base = "/tmp"
    r.folder = folder.uuidString.lowercased()
    r.trashed = trashed ? true : nil
    return r
  }
  let trashedID = UUID().uuidString.lowercased()
  let lostID = UUID().uuidString.lowercased()
  let records = [
    record(trashedID, title: "Bug z iPhonu", trashed: true, folder: folder),
    record(lostID, title: "Tým", trashed: false, folder: UUID()),
  ]
  let sessions = RemoteTargets.trashed(records, topics: [topic])
  try check(
    sessions.count == 1 && sessions[0].trashed && sessions[0].folderID == topic.id, "trashed sessions: \(sessions)")
  var library = DeliveryLibrary(sessions: sessions, liveFolders: [topic.id], liveSubfolders: [:])
  var replacements: [String: String] = [:]
  let first = RemoteTargets.resolve(
    .existing(id: trashedID), in: library, replacements: &replacements, records: records, lostFolders: [])
  let second = RemoteTargets.resolve(
    .existing(id: trashedID), in: library, replacements: &replacements, records: records, lostFolders: [])
  guard case .create(let id, let title, let into, _, let notices) = first else {
    throw BatchTestError(message: "trashed target: \(first)")
  }
  try check(
    title == "Bug z iPhonu" && into == topic.id && notices == [.sessionWasTrashed] && first == second
      && replacements == [trashedID: id], "stable replacement: \(first) \(second)")
  // The saved replacement receives further batches.
  library = DeliveryLibrary(
    sessions: sessions + [DeliveryLibrary.Session(id: id, title: title, folderID: topic.id)], liveFolders: [topic.id],
    liveSubfolders: [:], replacements: replacements)
  try check(
    RemoteTargets.resolve(
      .existing(id: trashedID), in: library, replacements: &replacements, records: records, lostFolders: [])
      == .append(sessionID: id, notices: [.sessionWasTrashed]), "saved replacement")
  try check(
    RemoteTargets.resolve(
      .existing(id: lostID), in: library, replacements: &replacements, records: records,
      lostFolders: [records[1].folder!]) == .reject(.noAccess), "lost team")
  try check(
    RemoteTargets.resolve(
      .existing(id: lostID), in: library, replacements: &replacements, records: records, lostFolders: [])
      == .reject(.unknownSession), "folder still loading is not noAccess")
  try check(
    RemoteTargets.resolve(
      .existing(id: "unknown"), in: library, replacements: &replacements, records: records, lostFolders: [])
      == .reject(.unknownSession), "unknown session")
  print(
    "PASS: a batch for a session in the Trash goes to one stable replacement with the same name, saved or not; a session from a lost team asks the iPhone for another"
  )
  // Window on the Mac: an unsaved one gets an ID once, saved and extended ones keep their own.
  var unsaved = Draft(images: [], comment: "")
  let key = RemoteTargets.openKey(&unsaved)
  try check(
    UUID(uuidString: key) != nil && unsaved.sessionID == key && RemoteTargets.openKey(&unsaved) == key,
    "unsaved window key is stable: \(key)")
  var reopened = Draft(images: [], comment: "")
  reopened.appendTo = "ABC"
  try check(RemoteTargets.openKey(&reopened) == "abc" && reopened.sessionID == nil, "saved session keeps its id")
  // An open session is marked only once; an unsaved one goes to the top, a saved one stays in its place.
  let a = SessionInfo(id: "a", title: "A", updatedAt: Date(), isOpenOnMac: true)
  let b = SessionInfo(id: "b", title: "B", updatedAt: Date())
  let marked = RemoteTargets.markOpen([a, b], open: SessionInfo(id: "b", title: "Okno", updatedAt: Date()))
  try check(
    marked.map(\.id) == ["a", "b"] && marked.map(\.isOpenOnMac) == [false, true] && marked[1].title == "B",
    "saved open session: \(marked)")
  let added = RemoteTargets.markOpen([a, b], open: SessionInfo(id: key, title: "Bez názvu", updatedAt: Date()))
  try check(
    added.map(\.id) == [key, "a", "b"] && added.map(\.isOpenOnMac) == [true, false, false],
    "unsaved open session first: \(added)")
  try check(RemoteTargets.markOpen([a, b], open: nil).allSatisfy { !$0.isOpenOnMac }, "no window, nothing open")
  // An unsaved window accepts screenshots under its own ID.
  let open = DeliveryLibrary(
    sessions: [DeliveryLibrary.Session(id: key, title: "Bez názvu")], liveFolders: [], liveSubfolders: [:])
  try check(
    RemoteTargets.resolve(.existing(id: key), in: open, replacements: &replacements, records: [], lostFolders: [])
      == .append(sessionID: key, notices: []), "open window accepts shots")
  print(
    "PASS: the session open on the Mac, saved or not, is the only open one in the iPhone library and accepts shots by its id"
  )
}

/// Portrait recording: a 256×128 buffer rotated by 90°, the way the iPhone saves camera video.
private func portraitRecording(seconds: Int) throws -> Data {
  let url = fm.temporaryDirectory.appendingPathComponent("portrait-\(UUID().uuidString).mov")
  defer { try? fm.removeItem(at: url) }
  let width = 256
  let height = 128
  let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
  let input = AVAssetWriterInput(
    mediaType: .video,
    outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
  input.transform = CGAffineTransform(rotationAngle: .pi / 2)
  let adaptor = AVAssetWriterInputPixelBufferAdaptor(
    assetWriterInput: input,
    sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height,
    ])
  writer.add(input)
  guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
  writer.startSession(atSourceTime: .zero)
  for frame in 0..<(seconds * 30) {
    while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
    var buffer: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
    guard let buffer else { throw CocoaError(.fileWriteUnknown) }
    CVPixelBufferLockBaseAddress(buffer, [])
    let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
    // The scene changes every 3 s so key frames are created.
    memset(base, Int32((frame / 90) * 37 % 256), CVPixelBufferGetBytesPerRow(buffer) * height)
    CVPixelBufferUnlockBaseAddress(buffer, [])
    adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
  }
  input.markAsFinished()
  let done = DispatchSemaphore(value: 0)
  writer.finishWriting { done.signal() }
  done.wait()
  guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
  return try Data(contentsOf: url)
}
