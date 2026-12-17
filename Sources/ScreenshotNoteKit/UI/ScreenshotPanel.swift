import AppKit
import Carbon
import ServiceManagement

// Nonactivating panels can take keyboard input without activating the app's old Space.
final class ScreenshotPanel: NSPanel {
  override init(
    contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool
  ) {
    let mask = style.subtracting([.titled, .closable, .miniaturizable, .fullSizeContentView]).union(.nonactivatingPanel)
    super.init(contentRect: contentRect, styleMask: mask, backing: backing, defer: flag)
    isOpaque = false
    backgroundColor = .clear
    hasShadow = true
    isMovableByWindowBackground = true
  }

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

var capturePresentationScreen: NSScreen?

func prepareScreenshotPanel(_ window: NSWindow) {
  window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]
  window.level = .floating
  if let panel = window as? NSPanel {
    panel.hidesOnDeactivate = false
    panel.isFloatingPanel = true
    panel.becomesKeyOnlyIfNeeded = false
  }
}

func presentScreenshotPanel(_ window: NSWindow) {
  prepareScreenshotPanel(window)
  let screen =
    NSApp.keyWindow?.screen ?? capturePresentationScreen ?? NSScreen.screens.first(where: {
      $0.frame.contains(NSEvent.mouseLocation)
    }) ?? NSScreen.main
  center(window, on: screen)
  if !isExportingDesign { orderFrontFading(window) }
}

private func center(_ window: NSWindow, on screen: NSScreen?) {
  guard let frame = screen?.visibleFrame else { return }
  window.setFrameOrigin(NSPoint(x: frame.midX - window.frame.width / 2, y: frame.midY - window.frame.height / 2))
}

/// A hidden window fades in; a visible one only comes to the front.
private func orderFrontFading(_ window: NSWindow) {
  let fresh = !window.isVisible
  if fresh && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { window.alphaValue = 0 }
  window.makeKeyAndOrderFront(nil)
  if fresh { animateDesign { window.animator().alphaValue = 1 } }
}

/// The open session (note or capture); AppDelegate sets it by the real state, not by window level.
var sessionIsOpen: () -> Bool = { false }
/// App windows (settings, cloud, guide, folder dialogs) are normal windows; they float only above an open session, so they do not disappear under it.
func presentAppWindow(_ window: NSWindow) {
  let sessionOpen = sessionIsOpen()
  if sessionOpen {
    presentScreenshotPanel(window)
    return
  }
  window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
  window.level = .normal
  if let panel = window as? NSPanel {
    panel.hidesOnDeactivate = false
    panel.isFloatingPanel = false
    panel.becomesKeyOnlyIfNeeded = false
  }
  let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
  if !window.isVisible { center(window, on: screen) }
  if isExportingDesign { return }
  // The menu bar app is not active; without activation the window would stay behind the others.
  NSApp.activate(ignoringOtherApps: true)
  orderFrontFading(window)
}

/// App-modal dialog: the close button and `cancel()` stop the modal loop; each dialog sets its own Esc/Return keys.
class ModalDialog: NSObject, NSWindowDelegate {
  var window: NSWindow!
  /// `ScreenshotPanel` adds `.nonactivatingPanel` and drops title-bar styles itself; `style` only matters for `.resizable`.
  func makeWindow(width: CGFloat, height: CGFloat, style: NSWindow.StyleMask = []) {
    window = ScreenshotPanel(
      contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: style, backing: .buffered,
      defer: false)
    window.delegate = self
  }
  /// In `--design-export` saves the PNG and returns false instead of running the modal loop.
  func runModal(export name: String) -> Bool {
    if isExportingDesign {
      exportDesignWindow(window, name: name)
      return false
    }
    NSApp.runModal(for: window)
    window.orderOut(nil)
    return true
  }
  @objc func cancel() { NSApp.stopModal() }
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    cancel()
    return false
  }
}
