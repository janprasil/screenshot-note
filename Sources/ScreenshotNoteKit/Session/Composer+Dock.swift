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
    // Sbalené okno se nesdílí do snímků obrazovky (záznam vlastní aplikaci vynechává i tak).
    window.sharingType = .none
  }
  /// Obsah sbaleného okna: Rozbalit, během záznamu navíc Zastavit; pravý horní roh zůstává na místě.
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
  /// Okno se ukazuje rovnou (Otevřít relaci): rozjetá animace k Docku i z něj skončí bez kopie navíc a snímek okno už nevrací.
  func cancelDockReturn() {
    guard returnProxy != nil else { return }
    returnGeneration += 1
    returnProxy?.orderOut(nil)
    returnProxy = nil
  }
  private var dockAnimated: Bool { !isExportingDesign && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
  /// Před snímkem: okno se zmenší a zprůhlední k Docku, pak zmizí. Ne miniaturize (zdržel by snímek a nechal dlaždici v Docku).
  func departToDock(_ done: @escaping () -> Void) {
    guard let window else {
      done()
      return
    }
    // Další snímek během návratu z Docku: návrat se zruší a okno zůstane schované.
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
    // Pole se neukládají tady: běžný snímek je uloží v AppDelegate, „Hned uložit“ rozepsaný text nesmí přerušit.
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
  /// Okno právě roste z Docku (skutečné okno je ještě schované).
  var isReturningFromDock: Bool { returnProxy != nil }
  /// Po snímku (expand) vyroste z Docku na plnou velikost; po zrušení se vrátí ve stavu před focením.
  func returnFromDock(expand: Bool) {
    guard let window else { return }
    let docked = dockedFrame != nil
    dockedFrame = nil
    // Zrušení během odletu: odlétající kopie zmizí hned, ať nejsou vidět dvě.
    departProxy?.orderOut(nil)
    departProxy = nil
    if expand { expandCompact() }
    guard docked else {
      if expand { window.makeKeyAndOrderFront(nil) }
      return
    }
    let focus = expand || dockedWasKey
    // Okno, které má klávesnici (Nastavení, nastavení záznamu), zůstane nahoře a s klávesnicí.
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
