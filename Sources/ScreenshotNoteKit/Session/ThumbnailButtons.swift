import AppKit

/// Šipka posunu snímků: klik ani hover neprojdou na snímek pod ní, ani když je vypnutá.
final class ShotArrowButton: AppButton {
  override func hitTest(_ point: NSPoint) -> NSView? { isHidden ? nil : (frame.contains(point) ? self : nil) }
  override func mouseDown(with event: NSEvent) { if isEnabled { super.mouseDown(with: event) } }
}

final class ScreenshotThumbnailButton: NSButton {
  /// Atributy čísla karty jednou: font vytvářený při každém kreslení se při posunu řady (macOS 26) vrátil jako nil a CoreText spadl.
  static let numberAttributes: [NSAttributedString.Key: Any] = [
    .font: nonNilFont(NSFont.monospacedSystemFont(ofSize: 10, weight: .medium), fallback: 10),
    .foregroundColor: AppPalette.secondary,
  ]
  let notePreview = NSTextField(labelWithString: "")
  var imageDisplayRect: NSRect {
    // Nahoře odebrání a odznaky videa či kontextu, dole číslo a poznámka.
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
  // Odebraný náhled si sledování myši smaže, aby AppKit neposílal události uvolněnému objektu.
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
  /// Hover jen když kurzor míří na kartu, ne na šipku nebo křížek nad ní.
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
  /// Klik otevře editor; podržení a tažení do strany posouvá řadu snímků jako skrytý posuvník.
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
    // Číslo sedí na účaří poznámky vedle něj.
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

/// Zmenšená kopie snímku pro pruh náhledů; velké PNG by při posunu zpomalovaly kreslení.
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

/// Systémové API fontů je anotované jako nenulové, ale může vrátit nil; nil ve slovníku atributů shodí CoreText.
func nonNilFont(_ font: NSFont, fallback size: CGFloat) -> NSFont {
  unsafeBitCast(font, to: Int.self) == 0 ? (NSFont(name: "Menlo", size: size) ?? NSFont.systemFont(ofSize: size)) : font
}
