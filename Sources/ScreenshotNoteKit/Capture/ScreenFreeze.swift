import AppKit
import UniformTypeIdentifiers

/// Snímky displejů pořízené před výběrem výřezu. Překryv výběru tak nezruší hover a podobné stavy stránky.
struct FrozenScreens {
  /// Rámec displeje v globálních bodech AppKit a jeho snímek v pixelech.
  let shots: [(frame: NSRect, image: CGImage)]

  /// Každý displej zvlášť přes `screencapture -R` s časovým limitem; nil, když se kterýkoli snímek nepovede. Jen z hlavní fronty.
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
    // Displeje se snímají souběžně, aby zmrazení nezdrželo výběr; zaseknutý snímek ukončí limit.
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
          // Dekódovat hned, soubory se po návratu mažou.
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

  /// Uloží výřez (globální body AppKit, v rámci jednoho displeje) jako PNG s DPI displeje, stejně jako `screencapture -R`.
  func crop(_ rect: NSRect, to file: URL) -> Bool {
    // Celé body jako u `screencapture -R`, jinak nesedí poměr pixelů a bodů pro mapu elementů.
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
