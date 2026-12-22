import AppKit
import CoreGraphics
import ScreenshotNoteLink

/// A display as the remote shutter sees it.
struct RemoteDisplay: Equatable {
  let id: CGDirectDisplayID
  let name: String
  /// Global Quartz points.
  let bounds: CGRect
  let pixelWidth: Int
  let pixelHeight: Int
  /// The display is asleep; a screenshot would be black.
  var asleep = false
  func info(thumbnail: Data?) -> DisplayInfo {
    DisplayInfo(id: id, name: name, width: pixelWidth, height: pixelHeight, thumbnail: thumbnail)
  }
}

/// Mac state for the remote shutter; tests replace it.
protocol RemoteCaptureSystem: AnyObject {
  func displays() -> [RemoteDisplay]
  var isLocked: Bool { get }
  /// Grows with every screen lock; catches a lock and unlock between two queries too.
  var lockCount: Int { get }
  /// Grows with every display layout change; a region by bounds may then be off.
  var layoutCount: Int { get }
  var hasScreenAccess: Bool { get }
  /// A display or its region (bounds) to a file; `completion` on the main queue.
  func capture(_ display: RemoteDisplay, to file: URL, completion: @escaping (Bool) -> Void)
}

/// The real Mac: displays from CoreGraphics, screenshots through the app's capture pipeline.
final class LiveRemoteCaptureSystem: RemoteCaptureSystem {
  private(set) var lockCount = 0
  private(set) var layoutCount = 0
  private var observer: NSObjectProtocol?
  private var switchObserver: NSObjectProtocol?
  init() {
    observer = DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
    ) { [weak self] _ in self?.lockCount += 1 }
    // Switching to another user is the same as a lock for capturing, even when it switches back.
    switchObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in self?.lockCount += 1 }
    // The system also calls before a layout change; raising the counter on every call is enough.
    CGDisplayRegisterReconfigurationCallback(
      { _, _, context in
        guard let context else { return }
        let system = Unmanaged<LiveRemoteCaptureSystem>.fromOpaque(context).takeUnretainedValue()
        DispatchQueue.main.async { system.layoutCount += 1 }
      }, Unmanaged.passUnretained(self).toOpaque())
  }
  func displays() -> [RemoteDisplay] {
    var names: [CGDirectDisplayID: String] = [:]
    for screen in NSScreen.screens {
      if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
        names[number.uint32Value] = screen.localizedName
      }
    }
    return Self.onlineDisplays().enumerated().map { index, id in
      let mode = CGDisplayCopyDisplayMode(id)
      let bounds = CGDisplayBounds(id)
      return RemoteDisplay(
        id: id, name: names[id] ?? L("link.remote.display") + " \(index+1)", bounds: bounds,
        pixelWidth: mode?.pixelWidth ?? Int(bounds.width), pixelHeight: mode?.pixelHeight ?? Int(bounds.height),
        asleep: CGDisplayIsAsleep(id) != 0)
    }
  }
  /// Connected displays including sleeping ones; skips mirrored copies.
  static func onlineDisplays() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
    return ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
  }
  /// Locked screen or the user away from the console (switched account).
  var isLocked: Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
    if session["CGSSessionScreenIsLocked"] as? Bool == true { return true }
    return session[kCGSessionOnConsoleKey as String] as? Bool == false
  }
  /// Only a check; requesting the permission would open a dialog on a Mac with nobody at it.
  var hasScreenAccess: Bool { CGPreflightScreenCaptureAccess() }
  func capture(_ display: RemoteDisplay, to file: URL, completion: @escaping (Bool) -> Void) {
    ScreenCapture.captureDisplay(bounds: display.bounds, to: file, completion: completion)
  }
}

/// Remote shutter from the iPhone: display list with previews and a screenshot of a display or its region.
/// Runs on the main queue.
final class RemoteCaptureService {
  /// Each app process has its own folder, named by PID so folders of ended instances can be recognized.
  static let shared = RemoteCaptureService(
    system: LiveRemoteCaptureSystem(),
    staging: FileManager.default.temporaryDirectory.appendingPathComponent("ScreenshotNote-Remote")
      .appendingPathComponent(String(ProcessInfo.processInfo.processIdentifier)))
  /// Longer side of a preview in pixels.
  static let thumbnailPixels = 320
  /// At most this many waiters on one display list; others get the list without previews.
  static let maxDisplayWaiters = 8
  /// A screenshot that waited in the queue longer does not start; the iPhone waits 20 s for the result and a screenshot takes up to 10 s.
  static let queueLimit: TimeInterval = 8
  /// Below this free disk capacity, no further screenshot is accepted.
  static let minimumFreeBytes: Int64 = 512 << 20

  let system: RemoteCaptureSystem
  /// Series screenshots until the app saves them into a session.
  let staging: URL
  /// A local screenshot or recording is running.
  var isBusy: () -> Bool = { false }
  /// A remote screenshot started (true) or ended; local capturing waits meanwhile.
  var onCapturing: (Bool) -> Void = { _ in }
  /// Monotonic time; a system clock shift must not stop the shutter or the cleanup.
  var now: () -> Date = { Date(timeIntervalSinceReferenceDate: RemoteCaptureService.uptime()) }
  /// Monotonic time including Mac sleep; the iPhone keeps waiting meanwhile.
  static func uptime() -> TimeInterval { ScreenCapture.uptime() }
  /// The iPhone waits `LinkTiming.requestTimeout` for the display list; the reply must go out earlier, even when the request waited in the queue.
  static let listBudget: TimeInterval = LinkTiming.requestTimeout - 3
  /// Lock this instance holds on its folder, so cleanup by other instances does not delete it.
  private var ownerLock: Int32 = -1
  /// An attached instance captures only into the folder it holds locked.
  private var ownsStaging: Bool { !attached || ownerLock >= 0 }
  /// The iPhone waits `LinkTiming.captureTimeout` for a screenshot result; margin for ending the process and the reply.
  static let captureBudget: TimeInterval = LinkTiming.captureTimeout - 3
  /// Longest possible work on a request including the send; then the connection closes and the queue moves on.
  static let requestLimit: TimeInterval = 30
  /// The iPhone waits `LinkTiming.batchEndTimeout` for a batch result; the Mac ends 5 s earlier.
  static let batchEndLimit: TimeInterval = LinkTiming.batchEndTimeout - 5
  /// The iPhone waits `LinkTiming.requestTimeout` for the list; after this time the reply can no longer arrive in time.
  static let uncorrelatedExpiry: TimeInterval = LinkTiming.requestTimeout - 2
  static func isUncorrelated(_ message: LinkMessage) -> Bool {
    switch message {
    case .listDisplays, .listLibrary: return true
    default: return false
    }
  }
  /// How long a screenshot waits for its preview before going out without it.
  static let thumbnailWait: TimeInterval = 3
  /// Display previews are captured at most once per this interval; more frequent requests get the stored ones.
  var thumbnailReuse: TimeInterval = 30
  /// At most this many bytes of screenshots wait in the temporary folder.
  var stagingBudget: Int64 = 2 << 30
  /// A series without a new screenshot is saved and dropped after this time; the iPhone forgets it earlier (`LinkTiming.phoneSeriesLifetime`).
  var seriesLifetime: TimeInterval = LinkTiming.remoteSeriesLifetime
  /// At most this many series in progress; the oldest makes room.
  var maxSeries = 20
  /// At most this many screenshots in one series.
  var maxShotsPerSeries = 500

  private struct SeriesKey: Hashable {
    let device: UUID
    let series: UUID
  }
  /// A finished series handed over for saving; `directory` belongs to the receiver from then on.
  struct Handover {
    let device: UUID
    let series: UUID
    let target: SessionRef
    let files: [URL]
    let directory: URL
    let open: Bool
    var keys: [String] = []
    var notes: [String: String] = [:]
    var fileKeys: [String: String] = [:]
  }
  /// Batches from iPhone Photos; records are in Application Support, a test injects its own folder.
  var batches = RemoteBatchReceiver(
    root: draftRoot.deletingLastPathComponent().appendingPathComponent("iPhone Batches", isDirectory: true))
  /// Library for the iPhone; empty without the app.
  var library: () -> LibrarySnapshot = { LibrarySnapshot(sessions: [], folders: []) }
  /// The target of a series' first photo must exist on the Mac or be creatable.
  var acceptsTarget: (SessionRef) -> Bool = { _ in true }
  /// Saves a series into a session: Finish on the iPhone (`open`), inactivity or the app quitting. Without a receiver the series is deleted.
  var deliver: ((Handover) -> Void)?
  /// Screenshot confirmation on the Mac; answer within `within` seconds, otherwise it counts as declined. Nil = no confirmation.
  var confirm: ((_ device: UUID, _ within: TimeInterval, _ answer: @escaping (Bool) -> Void) -> Void)?
  /// Whether screenshots from this iPhone need confirmation now; if not, confirmation is skipped.
  var needsConfirmation: (UUID) -> Bool = { _ in true }
  /// A screenshot permission question is open on the Mac.
  var isAsking: () -> Bool = { false }
  /// The iPhone got the display previews; the Mac shows it (a preview is a small screenshot).
  var previewTaken: (_ device: UUID) -> Void = { _ in }
  /// The screenshot is in the series: indicator and shutter sound.
  var shotTaken: (_ device: UUID, _ series: UUID, _ index: Int, _ target: SessionRef) -> Void = { _, _, _, _ in }
  /// Time left for the Mac's answer before the iPhone's limit, so both the screenshot and the preview fit.
  static let captureReserve: TimeInterval = 6
  /// Longest wait for confirmation on the Mac.
  static let confirmLimit: TimeInterval = 10
  /// Series waiting for a running screenshot to finish.
  private var finishAfterShot: Set<SeriesKey> = []
  /// The target is fixed by the series' first screenshot.
  private struct Series {
    let target: SessionRef
    let directory: URL
    var files: [URL]
    var lastShot: Date
    var bytes: Int64 = 0
  }
  /// Recent previews and the display layout they came from; valid only without a lock or layout change since they were taken.
  private var thumbnailCache:
    (at: Date, displays: [RemoteDisplay], thumbnails: [CGDirectDisplayID: Data], locks: Int, layout: Int)?
  private var series: [SeriesKey: Series] = [:]
  private var capturing = false
  /// Series a screenshot is being taken into right now; cleanup leaves it alone.
  private var inFlight: SeriesKey?
  private var throttle = CaptureThrottle()
  /// Display list in progress; further requests get its result.
  private var displayWaiters: [(wanted: () -> Bool, completion: ([DisplayInfo]) -> Void)]?
  /// Files that could not be deleted; they count toward the budget and cleanup retries them.
  private var orphans: [URL: Int64] = [:]
  /// Folders being deleted in the background right now.
  private var removing: Set<URL> = []
  /// The folder is created and locked; no capturing until then.
  var isReady: Bool { ownerLock >= 0 }
  private var cleanupScheduled = false
  /// Previews whose process is still running (even past the refresh limit); another refresh does not capture meanwhile.
  private var previewsRunning = 0
  /// Screenshot preview decoding in progress; no more run concurrently.
  private var decoding = 0
  /// Last screenshot of each series, until the iPhone confirms the result was delivered.
  private var unacknowledged: [SeriesKey: (request: UUID, file: URL, size: Int64, previous: Date)] = [:]
  /// Requests in progress per iPhone, counted on the host queue.
  private let pendingLock = NSLock()
  /// Waiting work per iPhone; main queue only.
  private var queues: [UUID: [(@escaping () -> Void) -> Void]] = [:]
  /// Above this many requests in progress from one iPhone, more are dropped; a normal iPhone has a few.
  static let maxPendingRequests = 16
  private var pendingRequests: [UUID: Int] = [:]
  /// The display list must arrive by this time, even without all previews.
  var displayListDeadline: TimeInterval = 8
  /// The service serves the listener; only this app instance may delete staging.
  private(set) var attached = false

  init(system: RemoteCaptureSystem, staging: URL) {
    self.system = system
    self.staging = staging
  }

  /// Requests from verified iPhones come here; screenshots from the last run are deleted.
  func attach(to host: LinkHost) {
    attached = true
    // Creating the folder and cleaning up others run under a shared lock; two launched instances do not delete each other's folders.
    let parent = staging.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    let setup = open(parent.appendingPathComponent(".setup").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    // Without the shared lock the instance neither creates nor cleans up the folder; capturing then reports an error.
    // Waiting for the lock and deleting do not block app launch; until then capturing reports an error.
    let staging = staging
    DispatchQueue.global(qos: .utility).async { [weak self] in
      var locked = setup >= 0
      while locked, flock(setup, LOCK_EX) != 0 { if errno != EINTR { locked = false } }
      var owner: Int32 = -1
      if locked {
        try? FileManager.default.removeItem(at: staging)
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        owner = Self.lockOwnership(of: staging)
        Self.removeAbandoned(besides: staging)
      }
      if setup >= 0 { close(setup) }
      DispatchQueue.main.async {
        guard let self, self.attached else {
          if owner >= 0 { close(owner) }
          return
        }
        self.ownerLock = owner
      }
    }
    host.handleRequests { [weak self, weak host] frame, peer, request in
      let message = frame.message
      guard let self else {
        request()
        return
      }
      // A flooding iPhone loses the connection; otherwise small frames would keep filling the queue.
      // Batch parts are bounded by the connection's receive budget; they do not count as requests, the stream would otherwise close the connection.
      let streamed: Bool = {
        if case .chunk = message { return true }
        return false
      }()
      guard let release = streamed ? request : self.admit(device: peer.deviceID, release: request) else {
        request()
        peer.close()
        return
      }
      // Requests of one iPhone run one after another; replies and budget releases keep the frame order.
      let admitted = Self.uptime()
      DispatchQueue.main.async {
        self.enqueue(peer.deviceID) { next in
          // Everything on the main queue: the send and the watchdog finish a request at most once.
          var finished = false
          var watchdog: DispatchWorkItem?
          let done = {
            guard !finished else { return }
            finished = true
            watchdog?.cancel()
            watchdog = nil
            release()
            next()
          }
          // The iPhone may have been removed or disconnected meanwhile; its request starts nothing.
          guard host?.isAuthorized(peer) == true else {
            done()
            return
          }
          // Lists have no request ID; the iPhone would pair a late reply with the next refresh, so the connection is closed.
          if Self.uptime() - admitted >= Self.uncorrelatedExpiry, Self.isUncorrelated(message) {
            peer.close()
            done()
            return
          }
          // An iPhone that does not read replies would block the queue for its next connection too.
          // Screenshot result waiting to be sent; the watchdog takes it back out of the series before the queue lets the next one run.
          var pendingShot: UUID?
          let device = peer.deviceID
          let item = DispatchWorkItem { [weak peer] in
            if let id = pendingShot { self.acknowledge(id, device: device, delivered: false) }
            peer?.close()
            done()
          }
          watchdog = item
          // Batch end verifies and converts videos; the iPhone waits 120 s for the result.
          let limit: TimeInterval = {
            if case .batchEnd = message { return Self.batchEndLimit }
            return Self.requestLimit
          }()
          DispatchQueue.main.asyncAfter(deadline: .now() + limit, execute: item)
          self.handle(
            message, body: frame.body, device: peer.deviceID,
            reply: { reply in
              var shot: UUID?
              if case .captureResult(let result) = reply, result.failure == nil { shot = result.requestID }
              // Nothing is sent after the watchdog; a screenshot that came late is taken back out of the series.
              guard !finished else {
                if let shot { self.acknowledge(shot, device: peer.deviceID, delivered: false) }
                return
              }
              // A list the iPhone no longer waits for would be paired with the next refresh.
              if Self.isUncorrelated(message), Self.uptime() - admitted >= Self.uncorrelatedExpiry + 1 {
                peer.close()
                done()
                return
              }
              pendingShot = shot
              // A send stuck past the iPhone's limit closes the connection before the general watchdog; the screenshot is taken back out of the series.
              let cutoff: TimeInterval? =
                Self.isUncorrelated(message)
                ? Self.uncorrelatedExpiry + 1 : (shot != nil ? Self.captureBudget + 2 : nil)
              if let cutoff {
                ScreenCapture.after(cutoff, since: admitted) { [weak peer] in
                  guard !finished else { return }
                  if let shot { self.acknowledge(shot, device: device, delivered: false) }
                  peer?.close()
                  done()
                }
              }
              peer.send(Frame(reply)) { delivered in
                guard !finished else { return }
                // An undelivered screenshot is taken back out of the series; otherwise the iPhone would have a gap in the sequence.
                if let shot { self.acknowledge(shot, device: peer.deviceID, delivered: delivered) }
                pendingShot = nil
                done()
              }
            }, finished: done, authorized: { host?.isAuthorized(peer) == true }, waited: Self.uptime() - admitted)
        }
      }
    }
  }

  /// Locks the folder for this instance; the lock is held by an open file and disappears with the process.
  static func lockOwnership(of directory: URL) -> Int32 {
    let fd = open(directory.appendingPathComponent(".owner").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return -1 }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
      close(fd)
      return -1
    }
    return fd
  }

  /// Deletes folders of other instances that nobody holds locked; a PID may repeat, a lock does not.
  static func removeAbandoned(besides staging: URL) {
    let parent = staging.deletingLastPathComponent()
    // Only instance folders (named by process number); other files and folders stay.
    for name in (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
    where name != staging.lastPathComponent && !name.isEmpty && name.allSatisfy(\.isASCII)
      && name.allSatisfy(\.isNumber)
    {
      let directory = parent.appendingPathComponent(name)
      var isDirectory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue
      else { continue }
      let fd = open(directory.appendingPathComponent(".owner").path, O_RDONLY | O_CLOEXEC)
      // Only a folder without a lock or without a lock file is deleted; another error (e.g. EMFILE) leaves it alone.
      if fd >= 0 {
        let held = flock(fd, LOCK_EX | LOCK_NB) != 0
        close(fd)
        if held { continue }
      } else if errno != ENOENT {
        continue
      }
      try? FileManager.default.removeItem(at: directory)
    }
  }

  /// Counts the iPhone's requests in progress; nil = flooding. Returns a closure that releases the count.
  private func admit(device: UUID, release: @escaping () -> Void) -> (() -> Void)? {
    pendingLock.lock()
    defer { pendingLock.unlock() }
    guard pendingRequests[device, default: 0] < Self.maxPendingRequests else { return nil }
    pendingRequests[device, default: 0] += 1
    return { [weak self] in
      if let self {
        self.pendingLock.lock()
        self.pendingRequests[device, default: 1] -= 1
        self.pendingLock.unlock()
      }
      release()
    }
  }

  /// Request queue of one iPhone; the job gets `next`, which starts the following one.
  private func enqueue(_ device: UUID, _ job: @escaping (_ next: @escaping () -> Void) -> Void) {
    queues[device, default: []].append(job)
    if queues[device]!.count == 1 { run(device) }
  }

  private func run(_ device: UUID) {
    guard let job = queues[device]?.first else { return }
    var called = false
    job { [weak self] in
      guard !called else { return }
      called = true
      DispatchQueue.main.async {
        guard let self else { return }
        self.queues[device]?.removeFirst()
        if self.queues[device]?.isEmpty == true { self.queues[device] = nil }
        self.run(device)
      }
    }
  }

  /// Every request ends exactly once: with a reply via `reply`, or without one by calling `finished`.
  /// `authorized`: the iPhone is still allowed; a display list without an authorized waiter captures no further previews.
  /// `waited`: how long the request waited in the queue; shortens the refresh limit and does not start a stale screenshot.
  func handle(
    _ message: LinkMessage, body: Data = Data(), device: UUID, reply: @escaping (LinkMessage) -> Void,
    finished: @escaping () -> Void = {}, authorized: @escaping () -> Bool = { true }, waited: TimeInterval = 0
  ) {
    dispatchPrecondition(condition: .onQueue(.main))
    if batches.handle(message, body: body, device: device, authorized: authorized, reply: reply, finished: finished) {
      return
    }
    switch message {
    case .listDisplays:
      listDisplays(device: device, wanted: authorized, within: Self.listBudget - waited) { reply(.displays($0)) }
    case .capture(let request):
      if waited > Self.queueLimit {
        reply(.captureResult(CaptureResult(requestID: request.requestID, failure: .tooSoon)))
        return
      }
      capture(
        request, device: device, authorized: authorized, deadline: Self.uptime() + Self.captureBudget - waited,
        awaitsDelivery: true
      ) { [weak self] result in
        reply(.captureResult(result))
        // A Finish that arrived during a screenshot runs after it.
        let key = SeriesKey(device: device, series: request.seriesID)
        if let self, self.finishAfterShot.remove(key) != nil { self.finish(device: device, series: request.seriesID) }
      }
    case .listLibrary: reply(.library(library()))
    case .finishSeries(let id):
      finish(device: device, series: id)
      finished()
    default: finished()
    }
  }

  /// When the app quits: unfinished series are saved, the rest of staging disappears.
  func clear() {
    guard attached else { return }
    ScreenCapture.terminateAll()
    inFlight = nil
    for (key, s) in series { hand(key, s, open: false, now: true) }
    series.removeAll()
    orphans.removeAll()
    unacknowledged.removeAll()
    thumbnailCache = nil
    try? FileManager.default.removeItem(at: staging)
    if ownerLock >= 0 {
      close(ownerLock)
      ownerLock = -1
    }
  }

  /// Finish on the iPhone: the series goes into a session, which opens.
  func finish(device: UUID, series id: UUID) {
    let key = SeriesKey(device: device, series: id)
    // The screenshot being taken right now still belongs to the series.
    if inFlight == key {
      finishAfterShot.insert(key)
      return
    }
    guard let s = series[key] else { return }
    hand(key, s, open: true)
  }

  /// Hands the series to the receiver outside staging; `now` only when the app quits, otherwise after returning to the run loop.
  private func hand(_ key: SeriesKey, _ s: Series, open: Bool, now: Bool = false) {
    series[key] = nil
    unacknowledged[key] = nil
    finishAfterShot.remove(key)
    if let deliver, !s.files.isEmpty {
      let moved = handoverRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
      do {
        try FileManager.default.createDirectory(at: handoverRoot, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: s.directory, to: moved)
        let handover = Handover(
          device: key.device, series: key.series, target: s.target,
          files: s.files.map { moved.appendingPathComponent($0.lastPathComponent) }, directory: moved, open: open)
        if now { deliver(handover) } else { DispatchQueue.main.async { deliver(handover) } }
        return
      } catch {
        // Without a move it is handed over straight from staging; the screenshots are not deleted.
        NSLog("Screenshot Note: remote series not moved: %@", error.localizedDescription)
        let handover = Handover(
          device: key.device, series: key.series, target: s.target, files: s.files, directory: s.directory, open: open)
        if now { deliver(handover) } else { DispatchQueue.main.async { deliver(handover) } }
        return
      }
    }
    removeInBackground(s.directory, bytes: s.bytes)
  }
  /// Handed-over series outside staging; staging cleanup does not touch them.
  var handoverRoot: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("ScreenshotNote-RemoteSeries", isDirectory: true)
  }

  /// The series' screenshots in capture order.
  func files(device: UUID, series id: UUID) -> [URL] { series[SeriesKey(device: device, series: id)]?.files ?? [] }

  // MARK: Displays

  /// `within`: time left until the iPhone's limit; without a margin the list comes right away without capturing.
  /// `device`: who wants the previews; with confirmation on (outside the permission window) it gets the list without previews and the preview shows a card.
  func listDisplays(
    device: UUID? = nil, wanted: @escaping () -> Bool = { true }, within: TimeInterval = listBudget,
    _ reply: @escaping ([DisplayInfo]) -> Void
  ) {
    if let device, needsConfirmation(device) {
      reply(Self.fitted(system.displays().map { $0.info(thumbnail: nil) }))
      return
    }
    let completion: ([DisplayInfo]) -> Void = { [weak self] list in
      if let device, list.contains(where: { $0.thumbnail != nil }) { self?.previewTaken(device) }
      reply(list)
    }
    let plain = { completion(Self.fitted(self.system.displays().map { $0.info(thumbnail: self.cachedThumbnail($0)) })) }
    guard within >= 1 else {
      plain()
      return
    }
    // Concurrent refreshes share one capture; processes do not pile up.
    if displayWaiters != nil {
      // A running refresh ends within its limit; whoever has less time gets the list right away.
      guard displayWaiters!.count < Self.maxDisplayWaiters, within >= displayListDeadline else {
        plain()
        return
      }
      displayWaiters!.append((wanted, completion))
      return
    }
    displayWaiters = [(wanted, completion)]
    collectDisplays(
      deadline: min(displayListDeadline, within - 0.5),
      wanted: { [weak self] in self?.displayWaiters?.contains { $0.wanted() } ?? false }
    ) { [self] list in
      let waiters = displayWaiters ?? []
      displayWaiters = nil
      for waiter in waiters { waiter.completion(list) }
    }
  }

  private func collectDisplays(
    deadline: TimeInterval, wanted: @escaping () -> Bool, _ completion: @escaping ([DisplayInfo]) -> Void
  ) {
    let displays = system.displays()
    // Without permission, on a locked Mac or with a full disk, the list comes without previews.
    guard ownsStaging, system.hasScreenAccess, !system.isLocked, stagedBytes < stagingBudget, hasFreeSpace(),
      previewsRunning == 0
    else {
      completion(Self.fitted(displays.map { $0.info(thumbnail: cachedThumbnail($0)) }))
      return
    }
    // A frequent refresh gets recent previews if the display layout did not change.
    // Lock and permission again right before sending; the disk query may have taken a while.
    if let cache = thumbnailCache, now().timeIntervalSince(cache.at) < thumbnailReuse, cache.displays == displays,
      cache.locks == system.lockCount, cache.layout == system.layoutCount, !system.isLocked, system.hasScreenAccess
    {
      completion(Self.fitted(displays.map { $0.info(thumbnail: cache.thumbnails[$0.id]) }))
      return
    }
    let directory = staging.appendingPathComponent("displays-" + UUID().uuidString)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var thumbnails: [CGDirectDisplayID: Data] = [:]
    // Displays one after another; at most one full screenshot lies on disk.
    var queue = displays.filter { !$0.asleep }
    var done = false
    var blocked = false
    let locks = system.lockCount
    let layout = system.layoutCount
    // The whole refresh has one limit, the iPhone waits 15 s for the reply; after it the finished previews go out.
    // The clock and the limit run during Mac sleep too; the iPhone keeps waiting meanwhile.
    let end = Self.uptime() + deadline
    ScreenCapture.after(deadline, since: Self.uptime()) { finish() }
    func next() {
      guard !done else { return }
      // A lock or a lost permission during the refresh discards the whole batch, even if it comes back meanwhile.
      if system.isLocked || system.lockCount != locks || system.layoutCount != layout || !system.hasScreenAccess {
        blocked = true
      }
      // Without an authorized waiter (removed iPhone) the next display is not captured.
      // After the limit or with a full disk, whatever is finished goes out.
      guard !blocked, !queue.isEmpty, wanted(), Self.uptime() < end, stagedBytes < stagingBudget, hasFreeSpace() else {
        finish()
        return
      }
      let display = queue.removeFirst()
      let file = directory.appendingPathComponent("\(display.id).png")
      previewsRunning += 1
      system.capture(display, to: file) { [self] ok in
        // A display that moved meanwhile would show other content in the preview; nothing is decoded after the reply.
        let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        guard ok, !done, isUnchanged(display) else {
          discard(file, bytes: size)
          previewsRunning -= 1
          next()
          return
        }
        // The slot also holds the decoding; another refresh does not start while the full image is in memory.
        Self.makeThumbnail(file) { thumbnail in
          discard(file, bytes: size)
          previewsRunning -= 1
          if !done { thumbnails[display.id] = thumbnail }
          next()
        }
      }
    }
    func finish() {
      guard !done else { return }
      done = true
      discard(directory)
      // The Mac may have locked or rearranged displays meanwhile; such previews do not go out.
      let allowed =
        !blocked && system.lockCount == locks && system.layoutCount == layout && system.hasScreenAccess
        && !system.isLocked
      // Reply from a fresh list; a preview only for a display that did not change.
      let current = system.displays()
      // Listing displays may have taken a while; lock and permission again right before the reply.
      let permitted = allowed && !system.isLocked && system.hasScreenAccess
      let kept = thumbnails.filter { id, _ in permitted && displays.contains { $0.id == id && current.contains($0) } }
      // A refresh without a single preview is not stored; the next request tries again.
      thumbnailCache = permitted && !kept.isEmpty ? (now(), current, kept, locks, layout) : nil
      completion(Self.fitted(current.map { $0.info(thumbnail: kept[$0.id]) }))
    }
    next()
  }

  /// Previews above this total are left out so the reply fits the frame limit.
  static let maxThumbnailBytes = 600_000
  /// The list fits the frame: extra previews are left out from the end, all displays stay.
  static func fitted(_ list: [DisplayInfo]) -> [DisplayInfo] {
    var total = 0
    return list.map { info in
      var info = info
      let size = info.thumbnail?.count ?? 0
      if total + size > maxThumbnailBytes { info.thumbnail = nil } else { total += size }
      return info
    }
  }

  /// Takes the series' last screenshot back; only if it is still the last one.
  /// `previous`: time of the previous screenshot; after the rollback the series does not look newer than it is.
  private func rollBack(_ key: SeriesKey, file: URL, size: Int64, previous: Date) {
    guard var s = series[key], s.files.last == file else { return }
    s.files.removeLast()
    s.bytes -= size
    s.lastShot = previous
    series[key] = s.files.isEmpty ? nil : s
    discard(file, bytes: size)
    if s.files.isEmpty { discard(s.directory) }
  }

  /// The screenshot result went out; an undelivered one is taken back out of the series.
  func acknowledge(_ requestID: UUID, device: UUID, delivered: Bool) {
    guard let (key, shot) = unacknowledged.first(where: { $0.key.device == device && $0.value.request == requestID })
    else { return }
    unacknowledged[key] = nil
    if delivered {
      evictOverLimit(keeping: key)
    } else {
      rollBack(key, file: shot.file, size: shot.size, previous: shot.previous)
    }
  }

  /// A recent preview of a display that has not changed since; only on an unlocked Mac with permission.
  private func cachedThumbnail(_ display: RemoteDisplay) -> Data? {
    guard system.hasScreenAccess, !system.isLocked, let cache = thumbnailCache, cache.locks == system.lockCount,
      cache.layout == system.layoutCount, now().timeIntervalSince(cache.at) < thumbnailReuse,
      cache.displays.contains(display)
    else { return nil }
    return cache.thumbnails[display.id]
  }

  /// The display is still connected in the same place and awake.
  private func isUnchanged(_ display: RemoteDisplay) -> Bool {
    system.displays().contains { $0.id == display.id && $0.bounds == display.bounds && !$0.asleep }
  }

  /// The preview is computed off the main queue, the result comes back on it.
  private static func makeThumbnail(_ file: URL, _ completion: @escaping (Data?) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
      let thumbnail = ScreenCapture.thumbnail(of: file, maxPixels: thumbnailPixels)
      DispatchQueue.main.async { completion(thumbnail) }
    }
  }

  // MARK: Screenshot

  /// `deadline`: time per `uptime()` after which the iPhone no longer waits; a late screenshot is dropped.
  /// `awaitsDelivery`: the screenshot counts only after `acknowledge`; until then no series makes room because of it.
  func capture(
    _ request: ScreenshotNoteLink.CaptureRequest, device: UUID, authorized: @escaping () -> Bool = { true },
    deadline: TimeInterval = .infinity, awaitsDelivery: Bool = false, confirmed: Bool = false,
    completion: @escaping (CaptureResult) -> Void
  ) {
    func fail(_ failure: CaptureFailure) { completion(CaptureResult(requestID: request.requestID, failure: failure)) }
    let key = SeriesKey(device: device, series: request.seriesID)
    guard request.target.isWellFormed else {
      fail(.targetUnavailable)
      return
    }
    // The target is checked with the series' first screenshot; further screenshots just take it over.
    guard series[key] != nil || acceptsTarget(request.target) else {
      fail(.targetUnavailable)
      return
    }
    // An open question on the Mac: another screenshot would capture it, or would ask over it.
    guard !capturing, !isBusy(), !isAsking() else {
      fail(.tooSoon)
      return
    }
    guard !system.isLocked else {
      fail(.macLocked)
      return
    }
    guard system.hasScreenAccess else {
      fail(.noScreenPermission)
      return
    }
    guard let display = system.displays().first(where: { $0.id == request.displayID }) else {
      fail(.displayGone)
      return
    }
    guard !display.asleep else {
      fail(.macLocked)
      return
    }
    // Confirmation on: the Mac asks, after approval all checks run again.
    if !confirmed, let confirm, needsConfirmation(device) {
      let within = min(Self.confirmLimit, deadline - Self.uptime() - Self.captureReserve)
      guard within > 1 else {
        fail(.tooSoon)
        return
      }
      var answered = false
      confirm(device, within) { [weak self] ok in
        guard !answered else { return }
        answered = true
        guard let self, ok else {
          fail(.declinedOnMac)
          return
        }
        self.capture(
          request, device: device, authorized: authorized, deadline: deadline, awaitsDelivery: awaitsDelivery,
          confirmed: true, completion: completion)
      }
      return
    }
    expireSeries()
    // A new series always gets a new folder; an undeleted folder of an earlier attempt is never reused.
    let current =
      series[key]
      ?? Series(
        target: request.target,
        directory: staging.appendingPathComponent(
          device.uuidString + "-" + request.seriesID.uuidString + "-" + UUID().uuidString), files: [], lastShot: now())
    // A full series or an almost full disk: the Mac could not keep the screenshot anyway.
    guard ownsStaging, current.files.count < maxShotsPerSeries, stagedBytes < stagingBudget, hasFreeSpace() else {
      fail(.internalError)
      return
    }
    // The spacing is enforced on the Mac too, not only on the iPhone.
    guard throttle.allow(at: now()) else {
      fail(.tooSoon)
      return
    }
    do { try FileManager.default.createDirectory(at: current.directory, withIntermediateDirectories: true) } catch {
      fail(.internalError)
      return
    }
    // Preparation may have taken a while (sleep, slow disk): limit, permission and lock again right before starting.
    guard Self.uptime() <= deadline, authorized(), !system.isLocked, system.hasScreenAccess else {
      if series[key] == nil { discard(current.directory) }
      fail(system.isLocked ? .macLocked : (system.hasScreenAccess ? .internalError : .noScreenPermission))
      return
    }
    let file = current.directory.appendingPathComponent(UUID().uuidString + ".png")
    capturing = true
    inFlight = key
    onCapturing(true)
    let locks = system.lockCount
    let layout = system.layoutCount
    system.capture(Self.region(request.region, of: display), to: file) { [self] ok in
      capturing = false
      inFlight = nil
      onCapturing(false)
      // The display may have been disconnected or rearranged during the screenshot; the screenshot would then show something else.
      let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
      // The screenshot is accepted only from an unlocked Mac with permission, from an unchanged display and within the byte budget.
      // A removed iPhone no longer gets the screenshot and it is not added to the series.
      guard ok, authorized(), Self.uptime() <= deadline, isUnchanged(display), system.layoutCount == layout,
        !system.isLocked, system.lockCount == locks, system.hasScreenAccess, stagedBytes + size <= stagingBudget
      else {
        discard(file, bytes: size)
        // A series without a single screenshot would leave its folder outside cleanup.
        if series[key] == nil { discard(current.directory) }
        fail(failure(for: display, locks: locks, layout: layout))
        return
      }
      var updated = series[key] ?? current
      let previous = updated.lastShot
      updated.files.append(file)
      updated.lastShot = now()
      updated.bytes += size
      series[key] = updated
      // The screenshot waits for delivery from the moment it is in the series; nothing makes room because of it meanwhile.
      if awaitsDelivery { unacknowledged[key] = (request.requestID, file, size, previous) }
      scheduleCleanup()
      let index = updated.files.count
      var answered = false
      func answer(_ thumbnail: Data?) {
        guard !answered else { return }
        answered = true
        // The iPhone no longer waits (Mac sleep): the screenshot is taken back out of the series, otherwise the iPhone would have a gap in the sequence.
        if Self.uptime() > deadline {
          if unacknowledged[key]?.file == file { unacknowledged[key] = nil }
          rollBack(key, file: file, size: size, previous: previous)
          fail(.internalError)
          return
        }
        // Above the limit the oldest series makes room, only once the new one really has the screenshot.
        if !awaitsDelivery { evictOverLimit(keeping: key) }
        // The screenshot was taken on an unlocked Mac; the preview does not go out after a lock.
        let allowed = system.hasScreenAccess && !system.isLocked && system.lockCount == locks
        shotTaken(device, request.seriesID, index, updated.target)
        // The region used; without it the iPhone knows a full-display screenshot was taken.
        completion(
          CaptureResult(
            requestID: request.requestID, indexInSeries: index, thumbnail: allowed ? thumbnail : nil,
            region: Self.appliedRegion(request.region, of: display)))
      }
      // Slow preview decoding does not delay the confirmation past the iPhone's limit.
      ScreenCapture.after(max(0, min(Self.thumbnailWait, deadline - Self.uptime() - 1)), since: Self.uptime()) {
        answer(nil)
      }
      // At most one decoding runs; otherwise the screenshot goes out without a preview.
      guard decoding == 0 else {
        answer(nil)
        return
      }
      decoding += 1
      Self.makeThumbnail(file) { [self] thumbnail in
        decoding -= 1
        answer(thumbnail)
      }
    }
  }

  /// The region actually used; nil = whole display.
  static func appliedRegion(_ region: CaptureRegion?, of display: RemoteDisplay) -> CaptureRegion? {
    guard let region, region.rect(in: display.bounds) != nil else { return nil }
    return region
  }

  /// The iPhone's region as a display with smaller bounds; an invalid or missing region = whole display.
  static func region(_ region: CaptureRegion?, of display: RemoteDisplay) -> RemoteDisplay {
    guard let region, let rect = region.rect(in: display.bounds) else { return display }
    let scale = Double(display.pixelWidth) / max(display.bounds.width, 1)
    return RemoteDisplay(
      id: display.id, name: display.name, bounds: rect, pixelWidth: max(1, Int((rect.width * scale).rounded())),
      pixelHeight: max(1, Int((rect.height * scale).rounded())), asleep: display.asleep)
  }

  var stagedBytes: Int64 { series.values.reduce(0) { $0 + $1.bytes } + orphans.values.reduce(0, +) }
  /// Folders still being deleted in the background; `stagedBytes` drops when they are gone.
  var pendingRemovals: Int { removing.count }

  /// Deletes a file or folder; what cannot be deleted stays in the budget and cleanup retries it.
  func discard(_ url: URL, bytes: Int64 = 0) {
    do {
      try FileManager.default.removeItem(at: url)
      orphans[url] = nil
    } catch  where FileManager.default.fileExists(atPath: url.path) {
      NSLog("Screenshot Note: remote capture staging not removed: %@", error.localizedDescription)
      orphans[url] = max(orphans[url] ?? 0, bytes)
      scheduleCleanup()
    } catch { orphans[url] = nil }
  }

  /// Really free space (without purgeable caches) above the reserve, even after a full screenshot of the largest display.
  private func hasFreeSpace() -> Bool {
    // Querying a missing folder fails; measure on the nearest existing parent.
    var probe = staging
    while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
      probe = probe.deletingLastPathComponent()
    }
    let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityKey])
    let largest = system.displays().map { Int64($0.pixelWidth) * Int64($0.pixelHeight) * 4 }.max() ?? 0
    // Room also for screenshots being written right now.
    let writes = Int64(1 + previewsRunning + (capturing ? 1 : 0))
    // Unknown free space counts as a full disk.
    return (values?.volumeAvailableCapacity).map { Int64($0) >= Self.minimumFreeBytes + largest * writes } ?? false
  }

  /// Cleanup of abandoned series runs even without further screenshots.
  private func scheduleCleanup() {
    guard !cleanupScheduled else { return }
    cleanupScheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + min(seriesLifetime, 600)) { [weak self] in
      guard let self else { return }
      self.cleanupScheduled = false
      self.expireSeries()
      if !self.series.isEmpty || !self.orphans.isEmpty { self.scheduleCleanup() }
    }
  }

  /// A series without a screenshot for longer than `seriesLifetime` is saved without opening (deleted without a receiver); a running one is left alone.
  func expireSeries() {
    for (url, bytes) in orphans where !removing.contains(url) { removeInBackground(url, bytes: bytes) }
    let limit = now().addingTimeInterval(-seriesLifetime)
    for (old, s) in series where old != inFlight && s.lastShot < limit { remove(old, s) }
  }

  private func evictOverLimit(keeping key: SeriesKey) {
    // A series whose first screenshot has not been delivered yet does not count toward the limit; nothing makes room because of it.
    let committed = series.filter { $0.key == key || unacknowledged[$0.key] == nil || $0.value.files.count > 1 }.count
    let others = series.filter { $0.key != key && $0.key != inFlight && unacknowledged[$0.key] == nil }.sorted {
      $0.value.lastShot < $1.value.lastShot
    }
    for (old, s) in others.prefix(max(0, committed - maxSeries)) { remove(old, s) }
  }

  /// An expired or evicted series is saved without opening; the screenshots are not lost.
  private func remove(_ key: SeriesKey, _ s: Series) { hand(key, s, open: false) }

  /// Deletes folders off the main queue; until it ends, the bytes count toward the budget.
  private func removeInBackground(_ url: URL, bytes: Int64) {
    orphans[url] = max(orphans[url] ?? 0, bytes)
    removing.insert(url)
    DispatchQueue.global(qos: .utility).async { [weak self] in
      var removed = true
      do { try FileManager.default.removeItem(at: url) } catch  where FileManager.default.fileExists(atPath: url.path) {
        removed = false
        NSLog("Screenshot Note: remote capture staging not removed: %@", error.localizedDescription)
      } catch {}
      DispatchQueue.main.async {
        guard let self else { return }
        self.removing.remove(url)
        if removed { self.orphans[url] = nil } else { self.scheduleCleanup() }
      }
    }
  }

  /// Why the screenshot failed, from the Mac's state after the attempt.
  private func failure(for display: RemoteDisplay, locks: Int, layout: Int, fallback: CaptureFailure = .internalError)
    -> CaptureFailure
  {
    if system.isLocked || system.lockCount != locks { return .macLocked }
    // The displays were rearranged during the screenshot; the region may have captured another display.
    if system.layoutCount != layout { return .displayGone }
    if !system.hasScreenAccess { return .noScreenPermission }
    guard let live = system.displays().first(where: { $0.id == display.id }), live.bounds == display.bounds else {
      return .displayGone
    }
    return live.asleep ? .macLocked : fallback
  }
}
