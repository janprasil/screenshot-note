import AppKit
import UniformTypeIdentifiers

/// Display snapshots taken before region selection, so the selection overlay does not cancel hover and similar page states.
struct FrozenScreens {
  /// Display frame in global AppKit points and its snapshot in pixels.
  let shots: [(frame: NSRect, image: CGImage)]

  /// Each display separately via `screencapture -R` with a timeout; nil if any snapshot fails. Main queue only.
  static func capture(_ screens: [NSScreen], timeout: TimeInterval = 5, _ done: @escaping (FrozenScreens?) -> Void) {
    let frames = screens.map(\.frame)
    let primary = NSScreen.screens.first?.frame.height ?? 0
    let folder = fm.temporaryDirectory.appendingPathComponent("freeze-" + UUID().uuidString)
    guard !frames.isEmpty, (try? fm.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else {
      done(nil)
      return
    }
    let files = frames.indices.map { folder.appendingPathComponent("\($0).png") }
    var left = frames.count
    var ok = true
    // Displays are captured concurrently so freezing does not delay selection; a stuck capture ends at the timeout.
    for (frame, file) in zip(frames, files) {
      ScreenCapture.captureDisplay(bounds: quartzRect(frame, primaryHeight: primary), to: file, timeout: timeout) {
        success in
        ok = ok && success
        left -= 1
        guard left == 0 else { return }
        guard ok else {
          try? fm.removeItem(at: folder)
          done(nil)
          return
        }
        DispatchQueue.global(qos: .userInitiated).async {
          defer { try? fm.removeItem(at: folder) }
          // Decode now, the files are deleted after return.
          let images = files.map { file in
            CGImageSourceCreateWithURL(file as CFURL, nil).flatMap {
              CGImageSourceCreateImageAtIndex($0, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            }
          }
          let result =
            images.allSatisfy { $0 != nil }
            ? FrozenScreens(shots: zip(frames, images.compactMap { $0 }).map { ($0, $1) }) : nil
          DispatchQueue.main.async { done(result) }
        }
      }
    }
  }

  func image(for frame: NSRect) -> CGImage? { shots.first { $0.frame == frame }?.image }

  /// Saves a region (global AppKit points, within one display) as PNG with the display's DPI, like `screencapture -R`.
  func crop(_ rect: NSRect, to file: URL) -> Bool {
    // Whole points like `screencapture -R`, otherwise the pixel-to-point ratio for the element map is off.
    let rect = rect.integral
    guard let shot = shots.max(by: { area($0.frame.intersection(rect)) < area($1.frame.intersection(rect)) }),
      area(shot.frame.intersection(rect)) > 0
    else { return false }
    let local = shot.frame.intersection(rect)
    let scale = CGFloat(shot.image.width) / shot.frame.width
    let pixels = CGRect(
      x: (local.minX - shot.frame.minX) * scale, y: (shot.frame.maxY - local.maxY) * scale, width: local.width * scale,
      height: local.height * scale
    ).integral
    guard let cropped = shot.image.cropping(to: pixels),
      let out = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { return false }
    CGImageDestinationAddImage(
      out, cropped, [kCGImagePropertyDPIWidth: 72 * scale, kCGImagePropertyDPIHeight: 72 * scale] as CFDictionary)
    return CGImageDestinationFinalize(out)
  }

  private func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }
}
