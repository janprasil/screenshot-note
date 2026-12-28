import AppKit
import ScreenCaptureKit

enum RecordingTarget: String { case screen, window, region }

/// Region in display coordinates for SCStreamConfiguration.sourceRect (points, origin top left).
func displaySourceRect(_ rect: CGRect, screen: CGRect) -> CGRect {
  CGRect(x: rect.minX - screen.minX, y: screen.maxY - rect.maxY, width: rect.width, height: rect.height).integral
}

/// AppKit rectangle (origin bottom left) in global Quartz points (origin top left of the main display), whole points.
func quartzRect(_ rect: CGRect, primaryHeight: CGFloat = NSScreen.screens.first?.frame.height ?? 0) -> CGRect {
  CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height).integral
}

/// Region selection by dragging on any display (an overlay on each); Escape cancels. The region lies on the display where the drag began.
final class RegionSelection {
  fileprivate var windows: [RegionSelector] = []
  private var completion: ((CGRect?) -> Void)?
  private var keeper: CursorKeeper?
  init(screens: [NSScreen], minimum: CGFloat, frozen: FrozenScreens? = nil, completion: @escaping (CGRect?) -> Void) {
    self.completion = completion
    windows = screens.map {
      RegionSelector(screen: $0, minimum: minimum, group: self, frozen: frozen?.image(for: $0.frame))
    }
    // Without activating the app: the target app keeps focus, popovers and the active-window look.
    for window in windows { window.orderFrontRegardless() }
    let pointer = windows.first { $0.frame.contains(NSEvent.mouseLocation) } ?? windows.first
    pointer?.makeKeyAndOrderFront(nil)
    allowBackgroundCursor()
    NSCursor.crosshair.push()
    // The system sometimes resets an inactive app's cursor to the arrow; so the crosshair is restored.
    keeper = CursorKeeper { [weak self] in
      if self?.windows.contains(where: { $0.frame.contains(NSEvent.mouseLocation) }) == true {
        NSCursor.crosshair.set()
      }
    }
  }
  /// Cancel from outside (shortcut during selection): without calling completion.
  func cancel() {
    guard completion != nil else { return }
    completion = nil
    close()
  }
  fileprivate func finish(_ result: CGRect?) {
    guard let done = completion else { return }
    completion = nil
    close()
    done(result)
  }
  private func close() {
    keeper?.stop()
    keeper = nil
    NSCursor.pop()
    for window in windows {
      window.orderOut(nil)
      window.group = nil
    }
    // Released only after returning from the mouseUp/keyDown that triggered the close.
    let closed = windows
    windows = []
    DispatchQueue.main.async { withExtendedLifetime(closed) {} }
  }
}
final class RegionSelector: NSPanel {
  // The windows hold the selection strongly so it survives without the caller's reference; close() breaks the cycle.
  private var origin: NSPoint?
  fileprivate var group: RegionSelection?
  private var minimum: CGFloat = 40
  private let selection = CAShapeLayer()
  /// frozen: display snapshots the overlay shows instead of the live screen.
  @discardableResult static func choose(
    on screens: [NSScreen] = NSScreen.screens, minimum: CGFloat = 40, frozen: FrozenScreens? = nil,
    _ completion: @escaping (CGRect?) -> Void
  ) -> RegionSelection {
    RegionSelection(
      screens: screens.isEmpty ? NSScreen.screens : screens, minimum: minimum, frozen: frozen, completion: completion)
  }
  fileprivate convenience init(screen: NSScreen, minimum: CGFloat, group: RegionSelection, frozen: CGImage? = nil) {
    self.init(
      contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    becomesKeyOnlyIfNeeded = false
    // Selection must work over the app's modal dialog too (NSAlert, runModal), otherwise a click just beeps.
    worksWhenModal = true
    self.group = group
    self.minimum = minimum
    level = .screenSaver
    isOpaque = false
    backgroundColor = NSColor.black.withAlphaComponent(0.25)
    ignoresMouseEvents = false
    isReleasedWhenClosed = false
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    acceptsMouseMovedEvents = true
    let view = CrosshairView(frame: NSRect(origin: .zero, size: screen.frame.size))
    view.wantsLayer = true
    selection.fillColor = NSColor.white.withAlphaComponent(0.15).cgColor
    selection.strokeColor = NSColor.white.cgColor
    selection.lineWidth = 1.5
    if let frozen {
      // The frozen screen under the same dimming as the live overlay.
      // Own layer: AppKit overwrites the content of the view's backing layer when drawing.
      isOpaque = true
      let picture = CALayer()
      picture.frame = view.bounds
      picture.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
      picture.contents = frozen
      view.layer?.addSublayer(picture)
      let dim = CALayer()
      dim.frame = view.bounds
      dim.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
      dim.backgroundColor = NSColor.black.withAlphaComponent(0.25).cgColor
      view.layer?.addSublayer(dim)
    }
    view.layer?.addSublayer(selection)
    contentView = view
    setFrame(screen.frame, display: true)
    hint = overlayHint(L("capture.recording.dragSelectAreaEsc"), size: 15)
    view.addSubview(hint)
    hint.setFrameOrigin(
      NSPoint(x: (view.bounds.width - hint.frame.width) / 2, y: (view.bounds.height - hint.frame.height) / 2))
  }
  /// Hint in the middle of the display; disappears while dragging. The panel itself handles Esc here too.
  private(set) var hint = NSView()
  override var canBecomeKey: Bool { true }
  // The first click on another display activates the window right away and starts the selection.
  override func mouseDown(with event: NSEvent) {
    makeKey()
    origin = event.locationInWindow
    hint.isHidden = true
    NSCursor.crosshair.set()
  }
  override func mouseDragged(with event: NSEvent) {
    guard let origin else { return }
    NSCursor.crosshair.set()
    selection.path = CGPath(rect: rect(origin, event.locationInWindow), transform: nil)
  }
  override func mouseUp(with event: NSEvent) {
    guard let origin else { return }
    let local = rect(origin, event.locationInWindow)
    // A click without a drag does not count; a small region (screenshot) is fine, video checks its own limit.
    group?.finish(
      local.width >= minimum && local.height >= minimum ? local.offsetBy(dx: frame.minX, dy: frame.minY) : nil)
  }
  override func keyDown(with event: NSEvent) {
    if event.keyCode == 53 { group?.finish(nil) } else { super.keyDown(with: event) }
  }
  private func rect(_ a: NSPoint, _ b: NSPoint) -> CGRect {
    // A drag past the edge is clipped to this display.
    let bounds = CGRect(origin: .zero, size: frame.size)
    let c = CGPoint(x: min(max(b.x, 0), bounds.width), y: min(max(b.y, 0), bounds.height))
    return CGRect(x: min(a.x, c.x), y: min(a.y, c.y), width: abs(a.x - c.x), height: abs(a.y - c.y))
  }
}

// Called only from the main thread (region selection).
nonisolated(unsafe) private var backgroundCursorAllowed = false
/// An inactive app may change the cursor; without this the system returns the arrow on the first selection.
func allowBackgroundCursor() {
  guard !backgroundCursorAllowed, let handle = dlopen(nil, RTLD_NOW),
    let connection = dlsym(handle, "_CGSDefaultConnection"), let setter = dlsym(handle, "CGSSetConnectionProperty")
  else { return }
  typealias Connection = @convention(c) () -> Int32
  typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
  let id = unsafeBitCast(connection, to: Connection.self)()
  backgroundCursorAllowed =
    unsafeBitCast(setter, to: SetProperty.self)(id, id, "SetsCursorInBackground" as CFString, kCFBooleanTrue) == 0
}

/// Sets the cursor over the overlay repeatedly; the app is not active, so the system may overwrite it between mouse moves.
final class CursorKeeper {
  private var timer: Timer?
  init(interval: TimeInterval = 0.1, _ apply: @escaping () -> Void) {
    let timer = Timer(timeInterval: interval, repeats: true) { _ in apply() }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
    apply()
  }
  func stop() {
    timer?.invalidate()
    timer = nil
  }
  deinit { stop() }
}

/// Crosshair over the whole overlay; the app is not active, so no cursor rects, only a tracking area.
final class CrosshairView: NSView {
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    for area in trackingAreas { removeTrackingArea(area) }
    addTrackingArea(
      NSTrackingArea(
        rect: .zero, options: [.activeAlways, .inVisibleRect, .cursorUpdate, .mouseMoved, .mouseEnteredAndExited],
        owner: self))
  }
  override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
  // The window on the other display becomes key (only the key window gets mouse moves).
  override func mouseEntered(with event: NSEvent) {
    if window?.isKeyWindow == false { window?.makeKey() }
    NSCursor.crosshair.set()
  }
  override func mouseMoved(with event: NSEvent) { NSCursor.crosshair.set() }
}

/// The label does not take clicks; a drag can start on it too.
final class PassthroughView: NSView { override func hitTest(_ point: NSPoint) -> NSView? { nil } }

/// Dark label with text for the selection and countdown overlays.
func overlayHint(_ text: String, size: CGFloat) -> NSView {
  let label = NSTextField(labelWithString: text)
  label.font = .systemFont(ofSize: size, weight: .medium)
  label.textColor = .white
  label.alignment = .center
  label.sizeToFit()
  let padding = NSSize(width: 18, height: 10)
  let pill = PassthroughView(
    frame: NSRect(
      x: 0, y: 0, width: ceil(label.frame.width) + padding.width * 2,
      height: ceil(label.frame.height) + padding.height * 2))
  pill.wantsLayer = true
  pill.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.7).cgColor
  pill.layer?.cornerRadius = pill.frame.height / 2
  label.frame.origin = NSPoint(x: padding.width, y: padding.height)
  pill.addSubview(label)
  pill.setAccessibilityElement(true)
  pill.setAccessibilityRole(.staticText)
  pill.setAccessibilityLabel(text)
  return pill
}

/// Countdown in the middle of the screen; the window does not get into the recording (the filter excludes our own app).
final class CountdownOverlay {
  private var window: NSPanel?
  private var timer: Timer?
  func run(seconds: Int, on screen: NSScreen, escape: Bool = true, _ done: @escaping () -> Void) {
    let size = NSSize(width: 180, height: 180)
    let panel = NSPanel(
      contentRect: NSRect(
        x: screen.frame.midX - size.width / 2, y: screen.frame.midY - size.height / 2, width: size.width,
        height: size.height), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.level = .screenSaver
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.ignoresMouseEvents = true
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    let label = NSTextField(labelWithString: "\(seconds)")
    label.font = NSFont.monospacedDigitSystemFont(ofSize: 96, weight: .bold)
    label.textColor = .white
    label.alignment = .center
    label.frame = NSRect(x: 0, y: 42, width: size.width, height: 120)
    let hint = NSTextField(labelWithString: L("capture.recording.escCancels"))
    hint.font = .systemFont(ofSize: 13, weight: .medium)
    hint.textColor = NSColor.white.withAlphaComponent(0.8)
    hint.alignment = .center
    hint.frame = NSRect(x: 0, y: 22, width: size.width, height: 18)
    let back = NSView(frame: NSRect(origin: .zero, size: size))
    back.wantsLayer = true
    back.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
    back.layer?.cornerRadius = 36
    back.addSubview(label)
    if escape { back.addSubview(hint) }
    panel.contentView = back
    panel.orderFrontRegardless()
    window = panel
    back.setAccessibilityLabel(LF("capture.recording.recordingStartsS", seconds))
    var left = seconds
    let tick = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
      left -= 1
      if left > 0 {
        label.stringValue = "\(left)"
        return
      }
      timer.invalidate()
      self?.close()
      done()
    }
    // The countdown runs even with the menu bar menu open.
    RunLoop.main.add(tick, forMode: .common)
    timer = tick
  }
  func close() {
    timer?.invalidate()
    timer = nil
    window?.orderOut(nil)
    window = nil
  }
}

/// Darkens everything outside the recorded region from the choice of the region to the end of the recording.
/// Strips around the region instead of one window with a hole, so nothing of ours lies over the recorded area.
final class RecordingDim {
  /// AppKit would push the strip at the top down under the menu bar, over the recorded area.
  private final class Strip: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
  }
  private(set) var windows: [NSPanel] = []
  init(around region: CGRect, screens: [CGRect] = NSScreen.screens.map(\.frame)) {
    windows = screens.flatMap { Self.strips(of: $0, around: region) }.map { frame in
      let panel = Strip(
        contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
      // Under the app's floating windows and the menu bar, which stop the recording.
      panel.level = NSWindow.Level(NSWindow.Level.floating.rawValue - 1)
      panel.isOpaque = false
      panel.backgroundColor = NSColor.black.withAlphaComponent(0.25)
      panel.hasShadow = false
      panel.ignoresMouseEvents = true
      panel.hidesOnDeactivate = false
      panel.isReleasedWhenClosed = false
      panel.animationBehavior = .none
      // Not in screenshots taken meanwhile or in a shared screen.
      panel.sharingType = .none
      panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
      panel.setAccessibilityElement(false)
      panel.orderFrontRegardless()
      return panel
    }
  }
  /// The parts of the screen outside the region; the whole screen when the region is on another one.
  static func strips(of screen: CGRect, around region: CGRect) -> [CGRect] {
    let hole = screen.intersection(region)
    guard !hole.isEmpty else { return [screen] }
    return [
      CGRect(x: screen.minX, y: hole.maxY, width: screen.width, height: screen.maxY - hole.maxY),
      CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: hole.minY - screen.minY),
      CGRect(x: screen.minX, y: hole.minY, width: hole.minX - screen.minX, height: hole.height),
      CGRect(x: hole.maxX, y: hole.minY, width: screen.maxX - hole.maxX, height: hole.height),
    ].filter { !$0.isEmpty }
  }
  func close() {
    for window in windows { window.orderOut(nil) }
    windows = []
  }
  deinit { close() }
}

/// Recording: target choice, countdown, start and stop (by shortcut, from the menu bar or at the length limit).
/// Called only from the main thread (menu, shortcut, timers).
final class RecordingController {
  enum State {
    case idle, preparing, counting, recording, finishing
    /// States that Esc cancels or stops.
    var stopsOnEscape: Bool { self == .preparing || self == .counting || self == .recording }
  }
  /// Set only here and by the self-test.
  var state: State = .idle {
    didSet {
      let running = state != .idle
      recordingInProgress.withLock { $0 = running }
    }
  }
  private var recorder: ScreenRecorder?
  private var countdown: CountdownOverlay?
  private var setup: RecordingSetup?
  private var dim: RecordingDim?
  private var limit: Timer?
  private var ticker: Timer?
  private(set) var startedAt: Date?
  /// Countdown of the last recording in seconds (0 = started right away).
  private(set) var countdownSeconds = 0
  /// Attempt number; a cancelled start sets nothing after await.
  private var attempt = 0
  /// State change for the menu bar (icon, Stop item).
  var onChange: (() -> Void)?
  /// Whether the Esc shortcut is registered; otherwise hints do not mention Esc.
  var escapeAvailable: () -> Bool = { false }
  /// Browser element track of this recording (ADR 0007); collected by CaptureFlow.
  var elementTrack: VideoElementRecording?
  /// Starts the element track once the target is chosen, before the countdown (set by CaptureFlow).
  var startElementTrack: ((RecordingTarget) -> VideoElementRecording?)?
  /// The recorded area (global points, origin top left) and whether it is a region, once the target is chosen, before the countdown (set by CaptureFlow).
  var onTarget: ((CGRect, Bool) -> Void)?
  /// Whether the recording needs a cloud version (its folder syncs to the cloud); asked once the target is chosen.
  var makesCloudVersion: () -> Bool = { false }
  /// Whether the folder of the recording takes `mac.steps`; asked when the recording starts.
  var recordsSteps: () -> Bool = { false }
  private var clicks: ClickRecorder?
  /// Finished video: the result, or an error (cancelled = nil).
  var onFinish: ((Result<RecordingResult, Error>?) -> Void)?
  private var durationLimit = RecordingLimits.maxDuration
  /// Recording start for a Shortcuts action: started, cancelled by the user, or failed.
  enum StartOutcome { case started, cancelled, failed }
  /// The Shortcuts action waits for the recording to really start, or for its cancellation or failure.
  private var startObserver: ((StartOutcome) -> Void)?
  private func notifyStart(_ outcome: StartOutcome) {
    let observer = startObserver
    startObserver = nil
    observer?(outcome)
  }
  var elapsed: TimeInterval { startedAt.map { Date().timeIntervalSince($0) } ?? 0 }

  /// Shows the recording setup (target and countdown); after confirmation counts down and starts recording.
  /// maxDuration (Shortcuts action) shortens the recording below the fixed cap RecordingLimits.maxDuration.
  /// immediate (Shortcuts action) skips the setup and uses RecordingPreferences.remembered().
  func start(
    output: URL, maxDuration: TimeInterval? = nil, immediate: Bool = false, started: ((StartOutcome) -> Void)? = nil
  ) {
    guard state == .idle else { return }
    durationLimit = min(maxDuration ?? RecordingLimits.maxDuration, RecordingLimits.maxDuration)
    if !CGPreflightScreenCaptureAccess() {
      _ = CGRequestScreenCaptureAccess()
      onFinish?(
        .failure(
          NSError(
            domain: "ScreenshotNote", code: 44,
            userInfo: [
              NSLocalizedDescriptionKey: L(
                "capture.recording.allowScreenshotNoteSystem"
              )
            ])))
      return
    }
    attempt += 1
    let current = attempt
    startObserver = started
    state = .preparing
    onChange?()
    let proceed = { [weak self] (choice: RecordingSetup.Choice?) in
      // A stop during setup has already reset the state.
      guard let self, self.state == .preparing, self.attempt == current else { return }
      self.setup = nil
      guard let choice else {
        self.notifyStart(.cancelled)
        self.reset()
        self.onFinish?(nil)
        return
      }
      self.onTarget?(quartzRect(choice.region ?? choice.screen.frame), choice.region != nil)
      self.dim = choice.region.map { RecordingDim(around: $0) }
      self.elementTrack = self.startElementTrack?(choice.target)
      self.countdownSeconds = choice.countdown
      self.state = .counting
      self.onChange?()
      let begin = {
        Task { @MainActor in
          await self.begin(
            choice.target, screen: choice.screen, region: choice.region, window: nil, output: output, attempt: current)
        }
      }
      if choice.countdown == 0 {
        _ = begin()
        return
      }
      let overlay = CountdownOverlay()
      self.countdown = overlay
      overlay.run(seconds: choice.countdown, on: choice.screen, escape: self.escapeAvailable()) { _ = begin() }
    }
    if immediate {
      guard let choice = RecordingPreferences.remembered() else {
        reset()
        onFinish?(.failure(recordingError(L("capture.recording.displayNotFound"))))
        return
      }
      proceed(choice)
      return
    }
    let setup = RecordingSetup(completion: proceed)
    self.setup = setup
    setup.show()
  }

  /// On the main thread: state, menu bar and error messages; await returns here.
  @MainActor private func begin(
    _ target: RecordingTarget, screen: NSScreen, region: CGRect?, window: CGWindowID?, output: URL, attempt current: Int
  ) async {
    guard state == .counting, attempt == current else { return }
    countdown = nil
    let live = { self.state == .counting && self.attempt == current }
    do {
      let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
      let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
      let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
      let scale = Double(screen.backingScaleFactor)
      let filter: SCContentFilter
      var points: CGSize
      var source: CGRect?
      // Recorded area in global points for the element track and clicks; a window recording has none (it moves).
      var area: CGRect?
      if target == .window {
        guard let id = window, let scWindow = content.windows.first(where: { $0.windowID == id }) else {
          throw recordingError(L("capture.recording.frontWindowNotFound"))
        }
        filter = SCContentFilter(desktopIndependentWindow: scWindow)
        points = scWindow.frame.size
      } else {
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first
        else { throw recordingError(L("capture.recording.displayNotFound")) }
        filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        points = CGSize(width: display.width, height: display.height)
        let bounds = CGDisplayBounds(display.displayID)
        area = bounds
        if let region {
          source = displaySourceRect(region, screen: screen.frame)
          points = region.size
          area = source?.offsetBy(dx: bounds.minX, dy: bounds.minY)
        }
      }
      let size = recordingSize(width: points.width * scale, height: points.height * scale, maxSide: .max)
      let recorder = try ScreenRecorder(
        output: output,
        cloudOutput: makesCloudVersion() ? output.deletingPathExtension().appendingPathExtension("cloud.mp4") : nil,
        width: size.width, height: size.height, limit: durationLimit, region: area)
      recorder.onFailure = { [weak self] _ in Task { @MainActor in self?.stop() } }
      let clicks = area.map { ClickRecorder(area: $0, steps: recordsSteps(), trackedApp: elementTrack?.pid) }
      clicks?.start()
      try await recorder.begin(filter: filter, sourceRect: source)
      guard live() else {
        recorder.cancel()
        return
      }
      self.recorder = recorder
      self.clicks = clicks
      state = .recording
      startedAt = Date()
      onChange?()
      notifyStart(.started)
      // Common run loop modes: timers run even with the menu bar menu open.
      let limit = Timer(timeInterval: durationLimit, repeats: false) { [weak self] _ in
        Task { @MainActor in self?.stop() }
      }
      let ticker = Timer(timeInterval: 1, repeats: true) { [weak self] _ in Task { @MainActor in self?.onChange?() } }
      for timer in [limit, ticker] { RunLoop.main.add(timer, forMode: .common) }
      self.limit = limit
      self.ticker = ticker
    } catch {
      guard live() else { return }
      reset()
      onFinish?(.failure(error))
    }
  }

  /// Stops the recording or cancels the countdown.
  func stop() {
    switch state {
    case .counting, .preparing:
      notifyStart(.cancelled)
      countdown?.close()
      countdown = nil
      setup?.cancel()
      setup = nil
      reset()
      onFinish?(nil)
    case .recording:
      guard let recorder else {
        reset()
        return
      }
      // Another stop during completion is ignored; a new recording is possible only after the result is delivered.
      self.recorder = nil
      let clicks = clicks
      self.clicks = nil
      clicks?.stop()
      state = .finishing
      dim = nil
      limit?.invalidate()
      ticker?.invalidate()
      onChange?()
      Task { @MainActor in
        var result = await Result { try await recorder.finish() }
        if case .success(var recorded) = result, let clicks {
          (recorded.clicks, recorded.steps) = clicks.results(for: recorded)
          result = .success(recorded)
        }
        self.reset()
        self.onFinish?(result)
      }
    case .idle, .finishing: break
    }
  }
  private func reset() {
    notifyStart(.failed)
    attempt += 1
    state = .idle
    dim = nil
    startedAt = nil
    limit?.invalidate()
    ticker?.invalidate()
    limit = nil
    ticker = nil
    onChange?()
  }
  private func recordingError(_ message: String) -> NSError {
    NSError(domain: "ScreenshotNote", code: 45, userInfo: [NSLocalizedDescriptionKey: message])
  }
}

extension Result where Failure == Error {
  init(_ body: () async throws -> Success) async {
    do { self = .success(try await body()) } catch { self = .failure(error) }
  }
}
