import AppKit

/// System shutter sound after a capture; played from macOS, not bundled with the app.
enum CaptureSound {
  static let key = "captureSoundEnabled"
  /// On by default, like the system ⇧⌘4.
  static var enabled: Bool {
    get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
    set { UserDefaults.standard.set(newValue, forKey: key) }
  }
  private static let directory =
    "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/"
  // A file missing in another macOS version means silence, not an error.
  private static let sound: NSSound? = {
    ["Screen Capture.aif", "Grab.aif"].lazy.compactMap { NSSound(contentsOfFile: directory + $0, byReference: true) }
      .first
  }()
  static func play() {
    guard enabled else { return }
    playAlways()
  }
  /// Ignores the local capture setting; remote captures have their own switch.
  static func playAlways() {
    guard let sound else { return }
    if sound.isPlaying { sound.stop() }
    sound.play()
  }
}
