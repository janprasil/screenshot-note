import AppKit

/// Directory picker that can create folders; `prompt: nil` keeps the system button title.
func directoryPanel(prompt: String? = L("ui.choose"), message: String? = nil, start: URL? = nil) -> NSOpenPanel {
  let panel = NSOpenPanel()
  panel.canChooseDirectories = true
  panel.canChooseFiles = false
  panel.canCreateDirectories = true
  if let prompt { panel.prompt = prompt }
  if let message { panel.message = message }
  if let start { panel.directoryURL = start }
  return panel
}

/// App-modal directory picker; nil = cancelled.
func chooseDirectory(prompt: String? = L("ui.choose"), message: String? = nil, start: URL? = nil) -> URL? {
  let panel = directoryPanel(prompt: prompt, message: message, start: start)
  return panel.runModal() == .OK ? panel.url : nil
}

/// Picker for a directory the app manages: only an empty one or one with Screenshot Note files only; nil = cancelled.
func chooseLibraryDirectory(prompt: String? = L("ui.choose"), message: String? = nil, start: URL? = nil) -> URL? {
  var start = start
  while let url = chooseDirectory(prompt: prompt, message: message, start: start) {
    if Topics.isLibraryCandidate(url) { return url }
    ask(
      L("folders.library.chooseEmpty"), LF("folders.library.notEmpty", url.lastPathComponent),
      buttons: [L("session.title.ok")])
    start = url
  }
  return nil
}

/// Plain alert with buttons in order; `escape` gives the last button Esc, `onTop` shows it above floating panels.
/// Cancel in the first place is the default button and takes Esc as well.
func makeAlert(_ title: String, _ info: String = "", buttons: [String], escape: Bool = false, onTop: Bool = false)
  -> NSAlert
{
  let alert = NSAlert()
  alert.messageText = title
  alert.informativeText = info
  for button in buttons { alert.addButton(withTitle: button) }
  if escape { alert.buttons.last?.keyEquivalent = "\u{1b}" }
  // AppKit gives a button titled "Cancel" Esc instead of Return and any other first button (also a translated Cancel) only Return.
  if buttons.first == L("common.cancel"), let cancel = alert.buttons.first {
    cancel.keyEquivalent = "\r"
    let esc = NSButton(title: "", target: cancel, action: #selector(NSButton.performClick(_:)))
    esc.keyEquivalent = "\u{1b}"
    esc.isTransparent = true
    esc.refusesFirstResponder = true
    esc.setAccessibilityElement(false)
    esc.frame = .zero
    alert.window.contentView?.addSubview(esc)
  }
  if onTop { alert.window.level = .modalPanel }
  return alert
}

/// Runs a plain alert; returns the index of the clicked button (0 = first).
@discardableResult func ask(
  _ title: String, _ info: String = "", buttons: [String], escape: Bool = false, onTop: Bool = false
) -> Int {
  let response = makeAlert(title, info, buttons: buttons, escape: escape, onTop: onTop).runModal()
  return response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
}
