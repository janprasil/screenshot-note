import AppKit

/// Animates a window to the Dock and back using an image of the window in a helper window (the real window does not redraw meanwhile).
enum DockTransition {
  static let duration: TimeInterval = 0.25
  /// Small target near the Dock: the Dock side from the difference of frame and visibleFrame; with a hidden Dock, the bottom of the main display.
  static func target(for frame: NSRect) -> NSRect {
    let screens = NSScreen.screens
    let own = screens.first { $0.frame.intersects(frame) }
    let ordered = (own.map { [$0] } ?? []) + screens.filter { $0 != own }
    let size = NSSize(width: max(24, frame.width * 0.08), height: max(24, frame.height * 0.08))
    for screen in ordered {
      let f = screen.frame
      let v = screen.visibleFrame
      if v.minX - f.minX > 1 {
        return NSRect(x: f.minX, y: f.midY - size.height / 2, width: size.width, height: size.height)
      }
      if f.maxX - v.maxX > 1 {
        return NSRect(x: f.maxX - size.width, y: f.midY - size.height / 2, width: size.width, height: size.height)
      }
      if v.minY - f.minY > 1 {
        return NSRect(x: f.midX - size.width / 2, y: f.minY, width: size.width, height: size.height)
      }
    }
    let f = (screens.first ?? own)?.frame ?? frame
    return NSRect(x: f.midX - size.width / 2, y: f.minY, width: size.width, height: size.height)
  }
  static func snapshot(_ window: NSWindow) -> NSImage? {
    guard let view = window.contentView?.superview ?? window.contentView, view.bounds.width > 0, view.bounds.height > 0
    else { return nil }
    view.layoutSubtreeIfNeeded()
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
    view.cacheDisplay(in: view.bounds, to: rep)
    let image = NSImage(size: view.bounds.size)
    image.addRepresentation(rep)
    return image
  }
  /// appearing: the window grows and becomes visible (done before the helper window disappears), otherwise it disappears (done after).
  /// The helper window takes the real window's level and behavior (fullscreen spaces); returned so the animation can be interrupted.
  @discardableResult static func run(
    image: NSImage, from: NSRect, to: NSRect, appearing: Bool, like window: NSWindow, _ done: @escaping () -> Void
  ) -> NSWindow {
    let proxy = DockProxyWindow(contentRect: from, styleMask: .borderless, backing: .buffered, defer: false)
    proxy.isReleasedWhenClosed = false
    proxy.isOpaque = false
    proxy.backgroundColor = .clear
    proxy.hasShadow = false
    proxy.ignoresMouseEvents = true
    proxy.level = window.level
    proxy.sharingType = .none
    proxy.collectionBehavior = window.collectionBehavior.union(.ignoresCycle)
    let view = NSImageView(frame: NSRect(origin: .zero, size: from.size))
    view.image = image
    view.imageScaling = .scaleAxesIndependently
    view.autoresizingMask = [.width, .height]
    view.wantsLayer = true
    view.layer?.cornerRadius = 10
    view.layer?.masksToBounds = true
    proxy.contentView = view
    proxy.alphaValue = appearing ? 0 : 1
    proxy.orderFrontRegardless()
    NSAnimationContext.runAnimationGroup(
      { context in
        context.duration = duration
        context.timingFunction = CAMediaTimingFunction(name: appearing ? .easeOut : .easeIn)
        proxy.animator().setFrame(to, display: true)
        proxy.animator().alphaValue = appearing ? 1 : 0
      },
      completionHandler: {
        if appearing {
          done()
          proxy.orderOut(nil)
        } else {
          proxy.orderOut(nil)
          done()
        }
      })
    return proxy
  }
}

/// Animation helper window; capturing never hides or restores it.
final class DockProxyWindow: NSWindow {}
