import AppKit
import Foundation
import Network
import ScreenshotNoteLink

@testable import ScreenshotNoteKit

private struct RemoteTestError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}
private final class Box<T>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: T
  init(_ value: T) { self.value = value }
  var get: T {
    lock.lock()
    defer { lock.unlock() }
    return value
  }
  func set(_ f: (inout T) -> Void) {
    lock.lock()
    f(&value)
    lock.unlock()
  }
}

/// A Mac for tests: displays, lock and permission are changed by hand; the screenshot is a PNG the size of the display.
private final class FakeRemoteSystem: RemoteCaptureSystem {
  var list: [RemoteDisplay] = [] { didSet { if list != oldValue { layoutCount += 1 } } }
  private(set) var layoutCount = 0
  var isLocked = false { didSet { if isLocked && !oldValue { lockCount += 1 } } }
  private(set) var lockCount = 0
  var hasScreenAccess = true
  var captureFails = false
  /// Runs after the file is written, before completion (e.g. a display disconnect).
  var duringCapture: (() -> Void)?
  var captures = 0
  /// A display whose screenshot never finishes.
  var hangs: CGDirectDisplayID?
  /// Finishes the stuck screenshot.
  var hung: (() -> Void)?
  func displays() -> [RemoteDisplay] { list }
  /// Bounds of the last screenshot; a region is smaller than the display.
  var lastBounds: CGRect?
  func capture(_ display: RemoteDisplay, to file: URL, completion: @escaping (Bool) -> Void) {
    captures += 1
    lastBounds = display.bounds
    if display.id == hangs {
      hung = { DispatchQueue.main.async { completion(false) } }
      return
    }
    let ok = !captureFails && Self.writePNG(width: display.pixelWidth, height: display.pixelHeight, to: file)
    DispatchQueue.main.async { [self] in
      duringCapture?()
      completion(ok)
    }
  }
  static func writePNG(width: Int, height: Int, to file: URL) -> Bool {
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return false }
    context.setFillColor(CGColor(red: 0.4, green: 0.3, blue: 0.8, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let image = context.makeImage(),
      let target = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)
    else { return false }
    CGImageDestinationAddImage(target, image, nil)
    return CGImageDestinationFinalize(target)
  }
}

/// Remote shutter: displays with thumbnails, a screenshot into a series and typed errors instead of a silent failure.
func remoteCaptureTests() async throws {
  func check(_ condition: Bool, _ message: String) throws { if !condition { throw RemoteTestError(message: message) } }
  func onMain<T>(_ work: @escaping (@escaping (T) -> Void) -> Void) async -> T {
    await withCheckedContinuation { c in DispatchQueue.main.async { work { c.resume(returning: $0) } } }
  }
  // The Mac's budgets derive from LinkTiming: the reply leaves before the iPhone stops waiting.
  try check(
    RemoteCaptureService.listBudget < LinkTiming.requestTimeout
      && RemoteCaptureService.uncorrelatedExpiry < LinkTiming.requestTimeout
      && RemoteCaptureService.captureBudget < LinkTiming.captureTimeout
      && RemoteCaptureService.batchEndLimit < LinkTiming.batchEndTimeout
      && LinkHost.phoneConfirmTimeout == LinkTiming.pairConfirmTimeout, "timing contract")
  print(
    "PASS: Mac link budgets derive from LinkTiming and answer before the iPhone stops waiting; the Mac keeps a series for the package lifetime"
  )
  func pixelSize(_ data: Data?) -> (Int, Int)? {
    guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil),
      let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int
    else { return nil }
    return (w, h)
  }

  let staging = FileManager.default.temporaryDirectory.appendingPathComponent(
    "ScreenshotNote-RemoteTest-" + UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: staging) }
  let system = FakeRemoteSystem()
  let builtIn = RemoteDisplay(
    id: 1, name: "Vestavěný displej", bounds: CGRect(x: 0, y: 0, width: 756, height: 491), pixelWidth: 1512,
    pixelHeight: 982)
  let external = RemoteDisplay(
    id: 7, name: "LG UltraFine", bounds: CGRect(x: -640, y: -360, width: 640, height: 360), pixelWidth: 640,
    pixelHeight: 360)
  system.list = [builtIn, external]
  let service = RemoteCaptureService(system: system, staging: staging)
  try check(service.seriesLifetime == LinkTiming.remoteSeriesLifetime, "series lifetime from LinkTiming")
  var busy = false
  var capturingStates: [Bool] = []
  service.isBusy = { busy }
  service.onCapturing = { capturingStates.append($0) }
  // The test moves the clock; the 0.25 s gap between screenshots thus applies only where it is tested.
  var clock = Date()
  service.now = { clock }
  service.thumbnailReuse = 0

  // Display list: name, resolution in pixels and a small JPEG thumbnail.
  var displays: [DisplayInfo] = await onMain { service.listDisplays($0) }
  try check(
    displays.map(\.id) == [1, 7] && displays.map(\.name) == ["Vestavěný displej", "LG UltraFine"],
    "display list: \(displays)")
  try check(displays[0].width == 1512 && displays[0].height == 982, "pixel size: \(displays[0])")
  let thumb = pixelSize(displays[0].thumbnail)
  try check(
    thumb.map { max($0.0, $0.1) == RemoteCaptureService.thumbnailPixels } == true,
    "thumbnail size: \(String(describing:thumb))")
  try check(
    displays[0].thumbnail.map { $0.starts(with: [0xFF, 0xD8]) } == true && displays[0].thumbnail!.count < 64_000,
    "thumbnail is not a small JPEG")
  try check(
    pixelSize(displays[1].thumbnail).map { $0.0 == 320 && $0.1 == 180 } == true,
    "external thumbnail: \(String(describing:pixelSize(displays[1].thumbnail)))")
  // A sleeping display is in the list without a thumbnail; without permission or with the Mac locked nothing is captured.
  system.list[1].asleep = true
  displays = await onMain { service.listDisplays($0) }
  try check(
    displays.count == 2 && displays[0].thumbnail != nil && displays[1].thumbnail == nil,
    "asleep display: \(displays.map{$0.thumbnail?.count})")
  system.list[1].asleep = false
  let before = system.captures
  system.hasScreenAccess = false
  displays = await onMain { service.listDisplays($0) }
  try check(displays.count == 2 && displays.allSatisfy { $0.thumbnail == nil }, "thumbnails without permission")
  system.hasScreenAccess = true
  system.isLocked = true
  displays = await onMain { service.listDisplays($0) }
  try check(
    displays.count == 2 && displays.allSatisfy { $0.thumbnail == nil } && system.captures == before,
    "locked Mac captured thumbnails")
  system.isLocked = false
  try check(
    !FileManager.default.fileExists(atPath: staging.path)
      || (try FileManager.default.contentsOfDirectory(atPath: staging.path)).isEmpty,
    "display thumbnails left files behind")
  // Locking while thumbnails are captured: the list arrives without them.
  system.duringCapture = { system.isLocked = true }
  displays = await onMain { service.listDisplays($0) }
  try check(displays.count == 2 && displays.allSatisfy { $0.thumbnail == nil }, "thumbnails sent after the Mac locked")
  system.duringCapture = nil
  system.isLocked = false
  // Concurrent refreshes share one capture.
  let shared = system.captures
  let both: [[DisplayInfo]] = await onMain { done in
    var lists: [[DisplayInfo]] = []
    for _ in 0..<3 {
      service.listDisplays {
        lists.append($0)
        if lists.count == 3 { done(lists) }
      }
    }
  }
  try check(
    both.allSatisfy { $0.count == 2 && $0.allSatisfy { $0.thumbnail != nil } } && system.captures - shared == 2,
    "overlapping refreshes captured \(system.captures-shared) times")
  // A display moved while thumbnails are captured: the rearrangement discards the whole batch.
  system.duringCapture = {
    if let i = system.list.firstIndex(where: { $0.id == 7 }) {
      system.list[i] = RemoteDisplay(
        id: 7, name: "LG UltraFine", bounds: CGRect(x: 756, y: 0, width: 640, height: 360), pixelWidth: 640,
        pixelHeight: 360)
    }
  }
  displays = await onMain { service.listDisplays($0) }
  try check(
    displays.count == 2 && displays.allSatisfy { $0.thumbnail == nil },
    "thumbnails kept across a display reconfiguration")
  system.duringCapture = nil
  system.list = [builtIn, external]
  // Locking and unlocking during a refresh: the whole batch without thumbnails.
  var lockedOnce = false
  system.duringCapture = {
    if !lockedOnce {
      lockedOnce = true
      system.isLocked = true
    } else {
      system.isLocked = false
    }
  }
  displays = await onMain { service.listDisplays($0) }
  try check(
    displays.count == 2 && displays.allSatisfy { $0.thumbnail == nil }, "thumbnail from a lock window reached the reply"
  )
  system.duringCapture = nil
  system.isLocked = false
  // Locking and unlocking during a single thumbnail screenshot: no thumbnails.
  system.duringCapture = {
    system.isLocked = true
    system.isLocked = false
  }
  displays = await onMain { service.listDisplays($0) }
  try check(displays.allSatisfy { $0.thumbnail == nil }, "thumbnail captured across a lock")
  system.duringCapture = nil
  // A stuck screenshot: the list arrives within the limit, with the finished thumbnails.
  system.hangs = 7
  service.displayListDeadline = 1.5
  let started = Date()
  displays = await onMain { service.listDisplays($0) }
  try check(
    Date().timeIntervalSince(started) < 3 && displays.count == 2 && displays[0].thumbnail != nil
      && displays[1].thumbnail == nil, "stalled refresh: \(displays.map{$0.thumbnail != nil})")
  // While the stuck process runs, the next refresh does not capture.
  let whileHung = system.captures
  _ = await onMain { service.listDisplays($0) }
  try check(system.captures == whileHung, "refresh started while a preview capture was still running")
  await onMain { done in
    system.hung?()
    system.hung = nil
    done(())
  }
  await onMain { done in DispatchQueue.main.async { done(()) } }
  system.hangs = nil
  service.displayListDeadline = 8
  // A list that waited in the queue for almost the whole iPhone limit arrives right away and without capturing.
  let queuedList = system.captures
  let lateList: LinkMessage = await onMain { done in
    service.handle(.listDisplays, device: UUID(), reply: done, waited: 11.5)
  }
  if case .displays(let list) = lateList {
    try check(list.count == 2 && system.captures == queuedList, "late display list captured")
  } else {
    throw RemoteTestError(message: "late list: \(lateList)")
  }
  // A removed iPhone: further displays are no longer captured.
  let unwanted = system.captures
  displays = await onMain { service.listDisplays(wanted: { false }, $0) }
  try check(
    system.captures == unwanted && displays.count == 2 && displays.allSatisfy { $0.thumbnail == nil },
    "refresh for a revoked iPhone kept capturing")
  // Other instances' folders: a locked one stays, an unlocked one (crashed app, even with a reused PID) is removed.
  let root = staging.appendingPathComponent("instances")
  // An unknown folder and file (a name other than a process number) stay.
  for name in ["100001", "100002", "100003", "notes"] {
    try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
  }
  FileManager.default.createFile(atPath: root.appendingPathComponent("200001").path, contents: Data("x".utf8))
  let held = RemoteCaptureService.lockOwnership(of: root.appendingPathComponent("100001"))
  FileManager.default.createFile(atPath: root.appendingPathComponent("100002/.owner").path, contents: nil)
  let own = root.appendingPathComponent("100004")
  try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
  RemoteCaptureService.removeAbandoned(besides: own)
  close(held)
  let instances = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
  try check(held >= 0 && instances == ["100001", "100004", "notes", "200001"], "abandoned staging: \(instances)")
  try FileManager.default.removeItem(at: root)
  // A display connected while thumbnails are captured is in the reply; the thumbnail batch is discarded.
  let plugged = RemoteDisplay(
    id: 9, name: "Projektor", bounds: CGRect(x: 756, y: 0, width: 800, height: 600), pixelWidth: 800, pixelHeight: 600)
  system.duringCapture = { if !system.list.contains(plugged) { system.list.append(plugged) } }
  displays = await onMain { service.listDisplays($0) }
  try check(
    displays.map(\.id) == [1, 7, 9] && displays.allSatisfy { $0.thumbnail == nil },
    "display plugged in during the refresh: \(displays.map(\.id))")
  system.duringCapture = nil
  system.list = [builtIn, external]
  // Above the waiter limit the list arrives right away, without thumbnails.
  let many: [[DisplayInfo]] = await onMain { done in
    var lists: [[DisplayInfo]] = []
    let total = RemoteCaptureService.maxDisplayWaiters + 2
    for _ in 0..<total {
      service.listDisplays {
        lists.append($0)
        if lists.count == total { done(lists) }
      }
    }
  }
  try check(
    many.filter { $0.allSatisfy { $0.thumbnail == nil } }.count == 2
      && many.filter { $0.allSatisfy { $0.thumbnail != nil } }.count == RemoteCaptureService.maxDisplayWaiters,
    "display waiters over the limit")
  // A frequent refresh returns recent thumbnails; a new one is taken only after a while or when the displays change.
  service.thumbnailReuse = 5
  clock = clock.addingTimeInterval(6)
  let cached = system.captures
  _ = await onMain { service.listDisplays($0) }
  displays = await onMain { service.listDisplays($0) }
  try check(
    system.captures - cached == 2 && displays.allSatisfy { $0.thumbnail != nil },
    "recent thumbnails not reused: \(system.captures-cached)")
  clock = clock.addingTimeInterval(6)
  _ = await onMain { service.listDisplays($0) }
  try check(system.captures - cached == 4, "thumbnails not refreshed after the reuse window")
  system.list[1].asleep = true
  displays = await onMain { service.listDisplays($0) }
  try check(system.captures - cached == 5 && displays[1].thumbnail == nil, "changed displays reused old thumbnails")
  system.list[1].asleep = false
  service.thumbnailReuse = 0
  // Large thumbnails are dropped from the end; all displays stay.
  let big = Data(count: RemoteCaptureService.maxThumbnailBytes / 2 + 1)
  let fitted = RemoteCaptureService.fitted(
    (1...3).map { DisplayInfo(id: UInt32($0), name: "D\($0)", width: 1, height: 1, thumbnail: big) })
  try check(
    fitted.count == 3 && fitted.map { $0.thumbnail != nil } == [true, false, false],
    "display reply over the frame limit")
  print(
    "PASS: iPhone display list: name, pixel size and a small JPEG thumbnail; none when asleep, locked or without permission"
  )

  // Screenshot: position in the series and thumbnail; the files stay for saving into the session.
  let phone = UUID()
  let seriesID = UUID()
  let target = SessionRef.new(id: UUID().uuidString, title: "Onboarding", folderID: nil, subfolderID: nil)
  func shoot(_ display: UInt32 = 1, series: UUID = seriesID, target: SessionRef = target, after gap: TimeInterval = 1)
    async -> CaptureResult
  {
    clock = clock.addingTimeInterval(gap)
    return await onMain {
      service.capture(
        ScreenshotNoteLink.CaptureRequest(seriesID: series, displayID: display, target: target), device: phone,
        completion: $0)
    }
  }
  var result = await shoot()
  try check(
    result.failure == nil && result.indexInSeries == 1 && pixelSize(result.thumbnail) != nil, "first shot: \(result)")
  result = await shoot(7)
  try check(result.failure == nil && result.indexInSeries == 2, "second shot: \(result)")
  let files = await onMain { done in done(service.files(device: phone, series: seriesID)) }
  try check(
    files.count == 2 && files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "series files: \(files)")
  try check(
    capturingStates == [true, false, true, false], "local capture not held during remote shots: \(capturingStates)")
  // Another iPhone with the same series ID has its own series.
  clock = clock.addingTimeInterval(1)
  let other = await onMain {
    service.capture(
      ScreenshotNoteLink.CaptureRequest(seriesID: seriesID, displayID: 1, target: target), device: UUID(),
      completion: $0)
  }
  try check(other.indexInSeries == 1, "series shared across iPhones: \(other)")
  print(
    "PASS: remote shot captures the whole display into the series, returns its index and a thumbnail, and holds local capture meanwhile"
  )
  // Region: only a rectangle of the display in its global points; an invalid region captures the whole display.
  let regionSeries = UUID()
  let regionPhone = UUID()
  func shootRegion(_ region: CaptureRegion) async -> CaptureResult {
    clock = clock.addingTimeInterval(1)
    // Its own series and iPhone; the series above keep counting.
    return await onMain {
      service.capture(
        ScreenshotNoteLink.CaptureRequest(seriesID: regionSeries, displayID: 7, target: target, region: region),
        device: regionPhone, completion: $0)
    }
  }
  let part = await shootRegion(CaptureRegion(x: 0.25, y: 0.5, width: 0.5, height: 0.25))
  try check(
    part.failure == nil && system.lastBounds == CGRect(x: -480, y: -180, width: 320, height: 90),
    "region bounds: \(String(describing:system.lastBounds)) \(part)")
  try check(
    part.region == CaptureRegion(x: 0.25, y: 0.5, width: 0.5, height: 0.25), "applied region not reported: \(part)")
  if let size = pixelSize(part.thumbnail) {
    try check(size.0 > size.1 * 3, "region thumbnail keeps the region's shape: \(size)")
  }
  let malformed = await shootRegion(CaptureRegion(x: 0.9, y: 0, width: 0.5, height: 0.5))
  try check(
    malformed.failure == nil && system.lastBounds == external.bounds && malformed.region == nil,
    "malformed region takes the whole display: \(String(describing:system.lastBounds)) \(malformed)")
  print(
    "PASS: a region from the iPhone captures only that rectangle of the display; a malformed region captures the whole display"
  )

  // Typed errors instead of a silent failure.
  system.isLocked = true
  result = await shoot()
  try check(result.failure == .macLocked, "locked Mac: \(result)")
  system.isLocked = false
  system.list[0].asleep = true
  result = await shoot()
  try check(result.failure == .macLocked, "asleep display: \(result)")
  system.list[0].asleep = false
  system.hasScreenAccess = false
  result = await shoot()
  try check(result.failure == .noScreenPermission, "no permission: \(result)")
  system.hasScreenAccess = true
  result = await shoot(42)
  try check(result.failure == .displayGone, "unknown display: \(result)")
  // A display disconnected during the screenshot: an error and no extra file.
  system.duringCapture = { system.list.removeAll { $0.id == 7 } }
  result = await shoot(7)
  try check(result.failure == .displayGone, "display unplugged during the shot: \(result)")
  system.duringCapture = nil
  system.list.append(external)
  // Rearranged displays: the same ID, a different position.
  system.duringCapture = {
    if let i = system.list.firstIndex(where: { $0.id == 7 }) {
      system.list[i] = RemoteDisplay(
        id: 7, name: "LG UltraFine", bounds: CGRect(x: 756, y: 0, width: 640, height: 360), pixelWidth: 640,
        pixelHeight: 360)
    }
  }
  result = await shoot(7)
  try check(result.failure == .displayGone, "display moved during the shot: \(result)")
  system.duringCapture = nil
  system.list = [builtIn, external]
  // Locked during the screenshot.
  system.duringCapture = { system.isLocked = true }
  result = await shoot()
  try check(result.failure == .macLocked, "locked during the shot: \(result)")
  system.duringCapture = nil
  system.isLocked = false
  // Displays rearranged and restored during the screenshot: the region may have captured another display.
  system.duringCapture = {
    let saved = system.list
    system.list = [external]
    system.list = saved
  }
  result = await shoot()
  try check(result.failure == .displayGone, "shot across a display reconfiguration: \(result)")
  system.duringCapture = nil
  // Locking and unlocking during the screenshot: the screenshot is discarded.
  system.duringCapture = {
    system.isLocked = true
    system.isLocked = false
  }
  result = await shoot()
  try check(result.failure == .macLocked, "shot across a lock: \(result)")
  system.duringCapture = nil
  // Permission revoked during the screenshot.
  system.duringCapture = { system.hasScreenAccess = false }
  result = await shoot()
  try check(result.failure == .noScreenPermission, "permission revoked during the shot: \(result)")
  system.duringCapture = nil
  system.hasScreenAccess = true
  system.captureFails = true
  result = await shoot()
  try check(result.failure == .internalError, "failed capture: \(result)")
  system.captureFails = false
  busy = true
  result = await shoot()
  try check(result.failure == .tooSoon, "busy Mac: \(result)")
  busy = false
  // A request that waited in the queue past the limit does not start a screenshot.
  let queuedBefore = system.captures
  let late: LinkMessage = await onMain { done in
    service.handle(
      .capture(ScreenshotNoteLink.CaptureRequest(seriesID: UUID(), displayID: 1, target: target)), device: phone,
      reply: done, waited: 9)
  }
  if case .captureResult(let r) = late {
    try check(r.failure == .tooSoon && system.captures == queuedBefore, "late queued shot: \(r)")
  } else {
    throw RemoteTestError(message: "late queued shot: \(late)")
  }
  // The iPhone stopped waiting during capture (e.g. the Mac slept): the screenshot is not added to the series.
  clock = clock.addingTimeInterval(1)
  let pastDeadline: CaptureResult = await onMain { done in
    service.capture(
      ScreenshotNoteLink.CaptureRequest(seriesID: UUID(), displayID: 1, target: target), device: phone,
      deadline: RemoteCaptureService.uptime() - 1, completion: done)
  }
  try check(
    pastDeadline.failure != nil && pastDeadline.thumbnail == nil, "shot past the iPhone deadline: \(pastDeadline)")
  // The screenshot result could not be sent: the screenshot is removed from the series, the next one gets the same position.
  clock = clock.addingTimeInterval(1)
  let ackSeries = UUID()
  let first: CaptureResult = await onMain { done in
    service.capture(
      ScreenshotNoteLink.CaptureRequest(seriesID: ackSeries, displayID: 1, target: target), device: phone,
      awaitsDelivery: true, completion: done)
  }
  await onMain { done in
    service.acknowledge(first.requestID, device: phone, delivered: true)
    done(())
  }
  clock = clock.addingTimeInterval(1)
  let lost: CaptureResult = await onMain { done in
    service.capture(
      ScreenshotNoteLink.CaptureRequest(seriesID: ackSeries, displayID: 1, target: target), device: phone,
      awaitsDelivery: true, completion: done)
  }
  await onMain { done in
    service.acknowledge(lost.requestID, device: phone, delivered: false)
    done(())
  }
  clock = clock.addingTimeInterval(1)
  let again: CaptureResult = await onMain { done in
    service.capture(
      ScreenshotNoteLink.CaptureRequest(seriesID: ackSeries, displayID: 1, target: target), device: phone,
      completion: done)
  }
  let ackFiles = await onMain { done in done(service.files(device: phone, series: ackSeries).count) }
  try check(
    first.indexInSeries == 1 && lost.indexInSeries == 2 && again.indexInSeries == 2 && ackFiles == 2,
    "undelivered shot stayed: \(first.indexInSeries) \(lost.indexInSeries) \(again.indexInSeries) \(ackFiles)")
  // The Mac also enforces the gap between screenshots.
  let throttled = UUID()
  _ = await shoot(series: throttled)
  result = await shoot(series: throttled, after: 0.1)
  try check(result.failure == .tooSoon, "shot within 0.25 s: \(result)")
  result = await shoot(target: .new(id: "not-a-uuid", title: "x", folderID: nil, subfolderID: nil))
  try check(result.failure == .targetUnavailable, "malformed target: \(result)")
  let count = await onMain { done in done(service.files(device: phone, series: seriesID).count) }
  try check(count == 2, "failed shots added files: \(count)")
  try check(
    Set(try FileManager.default.contentsOfDirectory(atPath: files[0].deletingLastPathComponent().path)).count == 2,
    "failed shots left files behind")
  // Two requests at once: the second waits for the first, they do not overlap.
  clock = clock.addingTimeInterval(1)
  let pair: [CaptureResult] = await onMain { done in
    var results: [CaptureResult] = []
    for _ in 0..<2 {
      service.capture(
        ScreenshotNoteLink.CaptureRequest(seriesID: seriesID, displayID: 1, target: target), device: phone
      ) {
        results.append($0)
        if results.count == 2 { done(results) }
      }
    }
  }
  try check(
    pair.compactMap(\.failure) == [.tooSoon] && pair.compactMap { $0.failure == nil ? $0.indexInSeries : nil } == [3],
    "overlapping shots: \(pair)")
  // Abandoned series are discarded with their files; above the limit the oldest gives way.
  let seriesDirectory = files[0].deletingLastPathComponent()
  clock = clock.addingTimeInterval(service.seriesLifetime + 1)
  let fresh = UUID()
  _ = await shoot(series: fresh)
  let expired = await onMain { done in done(service.files(device: phone, series: seriesID).isEmpty) }
  // The folder is deleted in the background.
  for _ in 0..<250 where FileManager.default.fileExists(atPath: seriesDirectory.path) {
    try? await Task.sleep(nanoseconds: 20_000_000)
  }
  try check(expired && !FileManager.default.fileExists(atPath: seriesDirectory.path), "abandoned series kept its files")
  service.maxSeries = 2
  let second = UUID()
  let third = UUID()
  _ = await shoot(series: second)
  _ = await shoot(series: third)
  let kept = await onMain { done in done([fresh, second, third].map { service.files(device: phone, series: $0).count })
  }
  try check(kept == [0, 1, 1], "series over the limit: \(kept)")
  // A failed screenshot of a new series evicts nothing.
  result = await shoot(series: UUID(), after: 0.1)
  try check(result.failure == .tooSoon, "throttled shot: \(result)")
  system.captureFails = true
  let failedSeries = UUID()
  result = await shoot(series: failedSeries)
  system.captureFails = false
  try check(
    !FileManager.default.fileExists(atPath: staging.path)
      || !(try FileManager.default.contentsOfDirectory(atPath: staging.path)).contains {
        $0.hasPrefix(phone.uuidString + "-" + failedSeries.uuidString)
      }, "failed first shot left its series directory")
  let still = await onMain { done in done([second, third].map { service.files(device: phone, series: $0).count }) }
  try check(result.failure == .internalError && still == [1, 1], "failed shot evicted a series: \(still)")
  // A full series rejects the next screenshot.
  service.maxShotsPerSeries = 1
  result = await shoot(series: third)
  try check(result.failure == .internalError, "full series: \(result)")
  service.maxShotsPerSeries = 500
  // Byte limit of temporary screenshots.
  service.stagingBudget = 1
  result = await shoot(series: third)
  try check(result.failure == .internalError, "staging over the byte budget: \(result)")
  // A screenshot that would exceed the limit is discarded after it is measured.
  // Earlier series are deleted in the background; measured before that ends, the budget would free up again.
  for _ in 0..<250 where await onMain({ done in done(service.pendingRemovals > 0) }) {
    try? await Task.sleep(nanoseconds: 20_000_000)
  }
  let budgetBefore = await onMain { done in done(service.stagedBytes) }
  service.stagingBudget = budgetBefore + 1
  result = await shoot(series: third)
  let budgetAfter = await onMain { done in done(service.stagedBytes) }
  try check(
    result.failure == .internalError && budgetAfter == budgetBefore, "shot over the remaining budget: \(result)")
  service.stagingBudget = 2 << 30
  // An expired series is discarded even without another screenshot, and a following screenshot starts again from one.
  clock = clock.addingTimeInterval(service.seriesLifetime + 1)
  await onMain { done in
    service.expireSeries()
    done(())
  }
  let left = await onMain { done in done([second, third].map { service.files(device: phone, series: $0).count }) }
  try check(left == [0, 0], "expired series without a new shot: \(left)")
  result = await shoot(series: third)
  try check(result.indexInSeries == 1, "resumed expired series: \(result)")
  print(
    "PASS: remote shot errors are typed: locked or asleep Mac, missing permission, unplugged or moved display, failed capture, busy Mac, shots under 0.25 s apart, full series, bad target; idle series expire with their files"
  )

  // Confirmation on the Mac: a decline returns declinedOnMac without a screenshot, an approval takes the screenshot and reports it to the indicator.
  var asked: [TimeInterval] = []
  var taken: [Int] = []
  var allowShot = false
  let confirmSeries = UUID()
  await onMain { done in
    service.confirm = { _, within, answer in
      asked.append(within)
      DispatchQueue.main.async { answer(allowShot) }
    }
    service.shotTaken = { _, _, index, _ in taken.append(index) }
    done(())
  }
  let capturesBefore = system.captures
  result = await onMain { done in
    clock = clock.addingTimeInterval(1)
    service.capture(
      ScreenshotNoteLink.CaptureRequest(seriesID: confirmSeries, displayID: 1, target: target), device: phone,
      deadline: RemoteCaptureService.uptime() + RemoteCaptureService.captureBudget, completion: done)
  }
  try check(
    result.failure == .declinedOnMac && system.captures == capturesBefore && taken.isEmpty, "declined on Mac: \(result)"
  )
  allowShot = true
  result = await onMain { done in
    clock = clock.addingTimeInterval(1)
    service.capture(
      ScreenshotNoteLink.CaptureRequest(seriesID: confirmSeries, displayID: 1, target: target), device: phone,
      deadline: RemoteCaptureService.uptime() + RemoteCaptureService.captureBudget, completion: done)
  }
  try check(result.failure == nil && result.indexInSeries == 1 && taken == [1], "allowed on Mac: \(result) \(taken)")
  // The prompt must end before the iPhone's limit, with time left for the screenshot.
  try check(
    asked.count == 2
      && asked.allSatisfy {
        $0 <= RemoteCaptureService.confirmLimit
          && $0 <= RemoteCaptureService.captureBudget - RemoteCaptureService.captureReserve
      }, "confirmation window: \(asked)")
  // Without time for an answer the Mac does not ask.
  result = await onMain { done in
    clock = clock.addingTimeInterval(1)
    service.capture(
      ScreenshotNoteLink.CaptureRequest(seriesID: confirmSeries, displayID: 1, target: target), device: phone,
      deadline: RemoteCaptureService.uptime() + RemoteCaptureService.captureReserve, completion: done)
  }
  try check(result.failure == .tooSoon && asked.count == 2, "no time left to confirm: \(result)")
  // Another iPhone's open prompt: the screenshot does not start and it will not ask a second time.
  await onMain { done in
    service.isAsking = { true }
    done(())
  }
  let beforeAsking = system.captures
  result = await onMain { done in
    clock = clock.addingTimeInterval(1)
    service.capture(
      ScreenshotNoteLink.CaptureRequest(seriesID: confirmSeries, displayID: 1, target: target), device: phone,
      deadline: RemoteCaptureService.uptime() + RemoteCaptureService.captureBudget, completion: done)
  }
  try check(
    result.failure == .tooSoon && asked.count == 2 && system.captures == beforeAsking,
    "shot while the Mac asks: \(result)")
  await onMain { done in
    service.confirm = nil
    service.isAsking = { false }
    service.shotTaken = { _, _, _, _ in }
    done(())
  }
  print(
    "PASS: confirming remote shots on the Mac: declining answers declinedOnMac without a shot, allowing takes it and shows the indicator, the question ends before the iPhone gives up"
  )

  // The whole path through the listener: a paired iPhone gets the displays and the screenshot.
  let host = LinkHost(store: MemoryLinkDeviceStore(macID: UUID()), macName: "Test Mac", advertise: false)
  defer { host.stop() }
  let routed = RemoteCaptureService(system: system, staging: staging.appendingPathComponent("routed"))
  // Without confirmation thumbnails are sent and the Mac shows it; with confirmation the list goes without thumbnails (verified below).
  let previews = Box<[UUID]>([])
  let confirming = Box(false)
  routed.needsConfirmation = { _ in confirming.get }
  routed.previewTaken = { device in previews.set { $0.append(device) } }
  await onMain { done in
    routed.attach(to: host)
    done(())
  }
  // The folder is created in the background; the test waits until it is ready.
  for _ in 0..<250 {
    if await onMain({ done in done(routed.isReady) }) { break }
    try? await Task.sleep(nanoseconds: 20_000_000)
  }
  host.onPairingRequest = { host.confirmPairing($0) }
  host.start()
  let invite = host.openPairing()
  var port: NWEndpoint.Port?
  for _ in 0..<250 where port == nil {
    port = host.listeningPort
    if port == nil { try? await Task.sleep(nanoseconds: 20_000_000) }
  }
  guard let port else { throw RemoteTestError(message: "listener did not start") }
  let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
  let link = PhoneLink(deviceID: UUID(), deviceName: "Test iPhone")
  let mac = try await link.pair(invite: invite, endpoint: endpoint) { _ in true }
  var session: PhoneSession?
  for _ in 0..<50 where session == nil {
    session = try? await link.connect(to: mac, endpoint: endpoint)
    if session == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
  }
  guard let session else { throw RemoteTestError(message: "paired iPhone did not connect") }
  let remoteDisplays = try await session.displays()
  // The iPhone waits for the library right after the displays; the reply keeps the connection.
  _ = try await session.library()
  try check(
    remoteDisplays.map(\.id) == [1, 7] && remoteDisplays.allSatisfy { $0.thumbnail != nil },
    "displays over the link: \(remoteDisplays.map(\.id))")
  try check(previews.get.count == 1, "previews sent without showing it on the Mac: \(previews.get.count)")
  confirming.set { $0 = true }
  let gated = try await session.displays()
  try check(
    gated.map(\.id) == [1, 7] && gated.allSatisfy { $0.thumbnail == nil } && previews.get.count == 1,
    "previews sent while every shot needs confirmation")
  confirming.set { $0 = false }
  print("PASS: display previews go out only without per-shot confirmation and show a card on the Mac")
  let remote = try await session.capture(
    ScreenshotNoteLink.CaptureRequest(seriesID: UUID(), displayID: 7, target: target))
  try check(
    remote.failure == nil && remote.indexInSeries == 1 && remote.thumbnail != nil, "capture over the link: \(remote)")
  system.list = [builtIn]
  let gone = try await session.capture(
    ScreenshotNoteLink.CaptureRequest(seriesID: UUID(), displayID: 7, target: target))
  try check(gone.failure == .displayGone, "unplugged display over the link: \(gone)")
  print("PASS: paired iPhone lists displays and takes remote shots through the listener; errors arrive typed")

  // Saving into a session: the target is verified with the first screenshot; Finish hands over the series and opens it.
  system.list = [builtIn, external]
  var handed: [RemoteCaptureService.Handover] = []
  let existing = SessionRef.existing(id: "s1")
  var accepted: [SessionRef] = []
  let library = LibrarySnapshot(
    sessions: [
      SessionInfo(id: "s1", title: "Onboarding", folderID: "f1", updatedAt: Date(timeIntervalSince1970: 1_800_000_000))
    ], folders: [FolderInfo(id: "f1", name: "Projekt")])
  await onMain { done in
    routed.now = { clock }
    // Older series from previous steps do not count.
    routed.library = { library }
    routed.acceptsTarget = {
      accepted.append($0)
      if case .existing("gone") = $0 { return false }
      return true
    }
    routed.deliver = { h in
      if h.target == existing { handed.append(h) } else { try? FileManager.default.removeItem(at: h.directory) }
    }
    done(())
  }
  try check(try await session.library() == library, "library over the link")
  let missing = try await session.capture(
    ScreenshotNoteLink.CaptureRequest(seriesID: UUID(), displayID: 1, target: .existing(id: "gone")))
  try check(missing.failure == .targetUnavailable, "missing target: \(missing)")
  let finished = UUID()
  accepted = []
  clock = clock.addingTimeInterval(1)
  _ = try await session.capture(ScreenshotNoteLink.CaptureRequest(seriesID: finished, displayID: 1, target: existing))
  // Finish during a screenshot waits; the screenshot still belongs to the series.
  system.duringCapture = { routed.finish(device: link.deviceID, series: finished) }
  clock = clock.addingTimeInterval(1)
  let last = try await session.capture(
    ScreenshotNoteLink.CaptureRequest(seriesID: finished, displayID: 7, target: existing))
  system.duringCapture = nil
  for _ in 0..<250 where await onMain({ done in done(handed.isEmpty) }) {
    try? await Task.sleep(nanoseconds: 20_000_000)
  }
  try check(
    last.failure == nil && last.indexInSeries == 2 && accepted.count == 1, "series target checked once: \(accepted)")
  try check(
    handed.count == 1 && handed[0].open && handed[0].target == existing && handed[0].files.count == 2
      && handed[0].files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) },
    "finished series handed over: \(handed)")
  // Another Finish of the same series hands over nothing; an idle series is saved without opening.
  try await session.finishSeries(finished)
  let idle = UUID()
  clock = clock.addingTimeInterval(1)
  _ = try await session.capture(ScreenshotNoteLink.CaptureRequest(seriesID: idle, displayID: 1, target: existing))
  clock = clock.addingTimeInterval(routed.seriesLifetime + 1)
  await onMain { done in
    routed.expireSeries()
    done(())
  }
  for _ in 0..<250 where await onMain({ done in done(handed.count < 2) }) {
    try? await Task.sleep(nanoseconds: 20_000_000)
  }
  try check(
    handed.count == 2 && !handed[1].open && handed[1].files.count == 1,
    "idle series saved without opening: \(handed.count)")
  for h in handed { try? FileManager.default.removeItem(at: h.directory) }
  print(
    "PASS: remote series checks its target on the first shot, Finish hands it over to open the session, idle series are saved instead of deleted"
  )
}
