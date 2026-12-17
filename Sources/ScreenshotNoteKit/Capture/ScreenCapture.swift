import AppKit
import CoreGraphics

/// System screen capture; local and remote captures both go through here.
enum ScreenCapture {
  /// Running full-display captures; main queue only.
  private static var running: [ObjectIdentifier: Process] = [:]

  /// Stops running captures, e.g. when the app quits.
  /// A process still running 1 s after SIGTERM is killed; the app leaves no capture running.
  static func terminateAll() {
    let processes = running.values.filter(\.isRunning)
    running.removeAll()
    for process in processes { process.terminate() }
    let deadline = Date().addingTimeInterval(1)
    while processes.contains(where: \.isRunning), Date() < deadline { usleep(20_000) }
    for process in processes where process.isRunning { kill(process.processIdentifier, SIGKILL) }
  }
  static func process(arguments: [String], file: URL) -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-x"] + arguments + [file.path]
    return process
  }

  /// Region in global Quartz points; identifies a whole display unambiguously, unlike `-D`.
  static func regionArguments(_ bounds: CGRect) -> [String] {
    [
      "-R",
      [bounds.minX, bounds.minY, bounds.width, bounds.height].map { String(Int($0.rounded())) }.joined(separator: ","),
    ]
  }

  /// Captures a display area (bounds) to a file; `completion` runs once on the main queue and reports whether the file exists.
  /// A stuck process is stopped after `timeout` and the capture fails.
  static func captureDisplay(
    bounds: CGRect, to file: URL, timeout: TimeInterval = 10, completion: @escaping (Bool) -> Void
  ) {
    let process = process(arguments: regionArguments(bounds), file: file)
    var finished = false
    func finish(_ ok: Bool) {
      guard !finished else { return }
      finished = true
      completion(ok)
    }
    var timedOut = false
    let id = ObjectIdentifier(process)
    process.terminationHandler = { p in
      DispatchQueue.main.async {
        running[id] = nil
        // After the timeout the file is deleted only once the process has really ended, so a late write does not survive.
        if timedOut {
          try? FileManager.default.removeItem(at: file)
          finish(false)
          return
        }
        finish(p.terminationStatus == 0 && FileManager.default.fileExists(atPath: file.path))
      }
    }
    do { try process.run() } catch {
      DispatchQueue.main.async { finish(false) }
      return
    }
    running[id] = process
    let started = uptime()
    func expire() {
      guard !finished, !timedOut, process.isRunning else { return }
      timedOut = true
      process.terminate()
      // A process that ignores even SIGTERM is killed.
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
      }
    }
    after(timeout, since: started) { expire() }
  }

  /// Monotonic time including Mac sleep, independent of clock changes.
  static func uptime() -> TimeInterval { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9 }

  /// Runs `action` once on the main queue when `limit` has elapsed since `start` per `uptime()`.
  /// Two timers: the monotonic one does not count sleep, the wall one jumps with clock changes; real elapsed time decides.
  static func after(_ limit: TimeInterval, since start: TimeInterval, _ action: @escaping () -> Void) {
    var fired = false
    func check() {
      guard !fired else { return }
      let left = limit - (uptime() - start)
      if left > 0.001 {
        DispatchQueue.main.asyncAfter(deadline: .now() + left) { check() }
        return
      }
      fired = true
      action()
    }
    let left = max(0, limit - (uptime() - start))
    DispatchQueue.main.asyncAfter(deadline: .now() + left) { check() }
    DispatchQueue.main.asyncAfter(wallDeadline: .now() + left) { check() }
  }

  /// Downscaled JPEG of an image, longer side at most `maxPixels`.
  static func thumbnail(of file: URL, maxPixels: Int) -> Data? {
    guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxPixels,
      kCGImageSourceCreateThumbnailWithTransform: true,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    let data = NSMutableData()
    guard let target = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
    return CGImageDestinationFinalize(target) ? data as Data : nil
  }
}
