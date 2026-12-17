import AppKit

/// Screenshot scroll arrow: neither clicks nor hover pass through to the screenshot under it, even when it is disabled.
final class ShotArrowButton: AppButton {
  override func hitTest(_ point: NSPoint) -> NSView? { isHidden ? nil : (frame.contains(point) ? self : nil) }
  override func mouseDown(with event: NSEvent) { if isEnabled { super.mouseDown(with: event) } }
}

final class ScreenshotThumbnailButton: NSButton {
  /// Card number attributes made once: a font created on every draw came back nil while the row scrolled (macOS 26) and CoreText crashed.
  static let numberAttributes: [NSAttributedString.Key: Any] = [
    .font: nonNilFont(NSFont.monospacedSystemFont(ofSize: 10, weight: .medium), fallback: 10),
    .foregroundColor: AppPalette.secondary,
  ]
  let notePreview = NSTextField(labelWithString: "")
  var imageDisplayRect: NSRect {
    // Removal and video or context badges at the top, number and note at the bottom.
    let space = NSRect(x: 7, y: 34, width: bounds.width - 14, height: bounds.height - 68)
    guard let image, image.size.width > 0, image.size.height > 0 else { return space }
    let scale = min(space.width / image.size.width, space.height / image.size.height)
    let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
    return NSRect(
      x: space.midX - size.width / 2, y: space.midY - size.height / 2, width: size.width, height: size.height)
  }
  private var hover = false
  private var hoverTracking: NSTrackingArea?
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let area = hoverTracking { removeTrackingArea(area) }
    let area = NSTrackingArea(
      rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate],
      owner: self, userInfo: nil)
    addTrackingArea(area)
    hoverTracking = area
  }
  // A removed thumbnail deletes its mouse tracking, so AppKit does not send events to a freed object.
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    if newWindow == nil, let area = hoverTracking {
      removeTrackingArea(area)
      hoverTracking = nil
    }
  }
  func setHovered(_ value: Bool) {
    hover = value
    needsDisplay = true
  }
  /// Hover only when the cursor points at the card, not at the arrow or the cross above it.
  private func covered(_ event: NSEvent) -> Bool {
    guard let content = window?.contentView,
      let hit = content.hitTest(content.convert(event.locationInWindow, from: nil))
    else { return true }
    return !hit.isDescendant(of: self)
  }
  override func mouseEntered(with event: NSEvent) { setHovered(!covered(event)) }
  override func mouseMoved(with event: NSEvent) {
    let value = !covered(event)
    if value != hover { setHovered(value) }
  }
  /// A click opens the editor; holding and dragging sideways scrolls the screenshot row like a hidden scroller.
  override func mouseDown(with event: NSEvent) {
    guard let scroll = enclosingScrollView, let window else {
      super.mouseDown(with: event)
      return
    }
    let clip = scroll.contentView
    let start = event.locationInWindow.x
    let origin = clip.bounds.origin.x
    let limit = max(0, (scroll.documentView?.frame.width ?? 0) - clip.bounds.width)
    var dragging = false
    while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
      if next.type == .leftMouseUp {
        if !dragging { sendAction(action, to: target) }
        break
      }
      let dx = next.locationInWindow.x - start
      if !dragging, abs(dx) > 4, limit > 0 {
        dragging = true
        NSCursor.closedHand.push()
      }
      if dragging {
        clip.scroll(to: NSPoint(x: min(limit, max(0, origin - dx)), y: clip.bounds.origin.y))
        scroll.reflectScrolledClipView(clip)
      }
    }
    if dragging { NSCursor.pop() }
  }
  override func cursorUpdate(with event: NSEvent) { (covered(event) ? NSCursor.arrow : NSCursor.pointingHand).set() }
  override func mouseExited(with event: NSEvent) { setHovered(false) }
  override func draw(_ dirtyRect: NSRect) {
    let card = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
    AppPalette.raised.setFill()
    card.fill()
    if let image { image.draw(in: imageDisplayRect) }
    // The number sits on the baseline of the note next to it.
    let font = Self.numberAttributes[.font] as? NSFont
    let baseline =
      notePreview.superview === self
      ? notePreview.frame.minY + notePreview.firstBaselineOffsetFromTop : bounds.height - 11
    (String(format: "%02d", tag + 1) as NSString).draw(
      at: NSPoint(x: 10, y: baseline - (font?.ascender ?? 9)), withAttributes: Self.numberAttributes)
    if hover {
      AppPalette.accent.withAlphaComponent(0.8).setStroke()
      card.lineWidth = 1.5
      card.stroke()
    }
  }

}

/// Scaled-down copy of the screenshot for the thumbnail strip; large PNGs would slow down drawing while scrolling.
func thumbnailImage(_ url: URL, maxPixel: Int = 480) -> NSImage? {
  guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
    let image = CGImageSourceCreateThumbnailAtIndex(
      source, 0,
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        kCGImageSourceCreateThumbnailWithTransform: true,
      ] as CFDictionary)
  else { return NSImage(contentsOf: url) }
  return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
}

/// The system font API is annotated as non-null but can return nil; nil in an attributes dictionary crashes CoreText.
func nonNilFont(_ font: NSFont, fallback size: CGFloat) -> NSFont {
  unsafeBitCast(font, to: Int.self) == 0 ? (NSFont(name: "Menlo", size: size) ?? NSFont.systemFont(ofSize: size)) : font
}
