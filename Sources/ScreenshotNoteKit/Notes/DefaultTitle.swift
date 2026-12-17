import Foundation

/// Built-in session title when neither the user nor the settings set one.
let builtInSessionTitle = "Screenshot"

/// Same rules as the server: one line without surrounding spaces, 1–100 characters.
func validDefaultTitle(_ value: String) -> Bool {
  value == value.trimmingCharacters(in: .whitespacesAndNewlines) && (1...100).contains(value.unicodeScalars.count)
    && value.utf8.count <= 400
    // Same ranges as the server: C0 and C1 control characters, not format characters (ZWJ).
    && !value.unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }
}

/// Default title of an untitled session: the folder, then the global setting, then "Screenshot".
enum DefaultTitle {
  static let key = "defaultSessionTitle"
  static let changed = Notification.Name("ScreenshotNoteDefaultTitleChanged")
  static var global: String? {
    get { UserDefaults.standard.string(forKey: key).flatMap { validDefaultTitle($0) ? $0 : nil } }
    set {
      // An invalid value is ignored; nil returns the built-in title.
      if let newValue, !validDefaultTitle(newValue) { return }
      let value = newValue
      guard value != global else { return }
      if let value {
        UserDefaults.standard.set(value, forKey: key)
      } else {
        UserDefaults.standard.removeObject(forKey: key)
      }
      NotificationCenter.default.post(name: changed, object: nil)
    }
  }
  static func resolve(_ topic: Topic?) -> String {
    topic?.defaultTitle.flatMap { validDefaultTitle($0) ? $0 : nil } ?? global ?? builtInSessionTitle
  }
  /// Title sent to the cloud: the typed one, empty for an AI suggestion, otherwise the default.
  static func cloudTitle(_ typed: String?, topic: Topic?, allowAI: Bool) -> String {
    let text = (typed ?? "").trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
    if !text.isEmpty { return text }
    return allowAI && topic?.aiTitle == true ? "" : resolve(topic)
  }
}
