import AppKit

/// Systémový zvuk spouště po pořízení snímku; přehrává se z macOS, appka ho nebalí.
enum CaptureSound {
  static let key = "captureSoundEnabled"
  /// Výchozí je zvuk zapnutý jako u systémového ⇧⌘4.
  static var enabled: Bool {
    get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
    set { UserDefaults.standard.set(newValue, forKey: key) }
  }
  private static let directory =
    "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/"
  // Chybějící soubor v jiné verzi macOS znamená ticho, ne chybu.
  private static let sound: NSSound? = {
    ["Screen Capture.aif", "Grab.aif"].lazy.compactMap { NSSound(contentsOfFile: directory + $0, byReference: true) }
      .first
  }()
  static func play() {
    guard enabled else { return }
    playAlways()
  }
  /// Bez ohledu na nastavení místních snímků; vzdálené mají vlastní přepínač.
  static func playAlways() {
    guard let sound else { return }
    if sound.isPlaying { sound.stop() }
    sound.play()
  }
}
