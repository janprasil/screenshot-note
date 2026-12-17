import AppKit

extension Composer {
  @objc func toggleCompact() { if isCompact { expandCompact() } else { collapseCompact() } }
  func collapseCompact() {
    guard !isCompact, let window = window else { return }
    snapshotFields()
    expandedFrame = window.frame
    expandedContent = window.contentView
    isCompact = true
    layoutCompact(
      window,
      animate: window.isVisible && !isExportingDesign && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    // The collapsed window is not shared into screenshots (recording leaves out the app's own windows anyway).
    window.sharingType = .none
  }
  /// Content of the collapsed window: Expand, plus Stop while recording; the top right corner stays in place.
  func layoutCompact(_ window: NSWindow, animate: Bool) {
    let recording = recordingState != .idle
    let width: CGFloat = recording ? 230 + 150 : 230
    let compact = DesignSurface(frame: NSRect(x: 0, y: 0, width: width, height: 42))
    let restore = styledButton(
      L("session.expandNote"), symbol: "arrow.up.left.and.arrow.down.right", role: .quiet,
      frame: NSRect(x: 6, y: 5, width: 218, height: 32), target: self, action: #selector(toggleCompact))
    restore.toolTip = L("session.restoreScreenshotsTitleComment")
    compact.addSubview(restore)
    if recording {
      let stop = AppButton(title: stopTitle, target: nil, action: nil)
      configureStopButton(stop)
      stop.frame = NSRect(x: 230, y: 5, width: 144, height: 32)
      stop.isEnabled = recordingState != .finishing
      compact.addSubview(stop)
    }
    let old = window.frame
    window.contentView = compact
    let size = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: 42)).size
    window.setFrame(
      NSRect(x: old.maxX - size.width, y: old.maxY - size.height, width: size.width, height: size.height),
      display: true, animate: animate)
  }
  func expandCompact() {
    guard isCompact, let content = expandedContent, let frame = expandedFrame else { return }
    window.sharingType = .readOnly
    let visible = window.isVisible
    let current = window.frame
    let destination = NSRect(
      x: current.maxX - frame.width, y: current.maxY - frame.height, width: frame.width, height: frame.height)
    window.contentView = content
    window.setFrame(
      destination, display: true,
      animate: visible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && !isExportingDesign)
    isCompact = false
    expandedContent = nil
    expandedFrame = nil
    if visible { window.makeKeyAndOrderFront(nil) }
  }
  func reveal() {
    cancelDockReturn()
    departProxy?.orderOut(nil)
    departProxy = nil
    dockedFrame = nil
    expandCompact()
    presentScreenshotPanel(window)
  }
  /// The window is shown right away (Open session): a running animation to or from the Dock ends without an extra copy, and the screenshot no longer brings the window back.
  func cancelDockReturn() {
    guard returnProxy != nil else { return }
    returnGeneration += 1
    returnProxy?.orderOut(nil)
    returnProxy = nil
  }
  private var dockAnimated: Bool { !isExportingDesign && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
  /// Before a screenshot: the window shrinks and fades toward the Dock, then disappears. Not miniaturize (it would delay the screenshot and leave a tile in the Dock).
  func departToDock(_ done: @escaping () -> Void) {
    guard let window else {
      done()
      return
    }
    // Another screenshot while returning from the Dock: the return is cancelled and the window stays hidden.
    if returnProxy != nil {
      cancelDockReturn()
      window.orderOut(nil)
      dockedFrame = window.frame
      done()
      return
    }
    guard window.isVisible, dockedFrame == nil else {
      done()
      return
    }
    // Fields are not saved here: a normal screenshot saves them in AppDelegate, "Save right away" must not interrupt text being typed.
    let frame = window.frame
    dockedFrame = frame
    dockedWasKey = window.isKeyWindow
    let image = dockAnimated ? DockTransition.snapshot(window) : nil
    window.orderOut(nil)
    guard let image else {
      done()
      return
    }
    var proxy: NSWindow?
    proxy = DockTransition.run(
      image: image, from: frame, to: DockTransition.target(for: frame), appearing: false, like: window
    ) { [weak self] in
      if self?.departProxy === proxy { self?.departProxy = nil }
      done()
    }
    departProxy = proxy
  }
  /// The window is growing out of the Dock right now (the real window is still hidden).
  var isReturningFromDock: Bool { returnProxy != nil }
  /// After a screenshot (expand) it grows from the Dock to full size; after cancel it returns in the state from before the capture.
  func returnFromDock(expand: Bool) {
    guard let window else { return }
    let docked = dockedFrame != nil
    dockedFrame = nil
    // Cancel during the departure: the departing copy disappears right away, so two are not visible.
    departProxy?.orderOut(nil)
    departProxy = nil
    if expand { expandCompact() }
    guard docked else {
      if expand { window.makeKeyAndOrderFront(nil) }
      return
    }
    let focus = expand || dockedWasKey
    // A window that has the keyboard (Settings, recording setup) stays on top and keeps the keyboard.
    let show = {
      if let key = NSApp.keyWindow, key !== window, key.isVisible {
        window.order(.below, relativeTo: key.windowNumber)
      } else if focus {
        window.makeKeyAndOrderFront(nil)
      } else {
        window.orderFront(nil)
      }
    }
    guard dockAnimated, let image = DockTransition.snapshot(window) else {
      show()
      return
    }
    returnGeneration += 1
    let generation = returnGeneration
    returnProxy = DockTransition.run(
      image: image, from: DockTransition.target(for: window.frame), to: window.frame, appearing: true, like: window
    ) { [weak self] in
      guard let self, self.returnGeneration == generation else { return }
      self.returnProxy = nil
      show()
    }
  }
}
