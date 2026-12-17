import AppKit

@testable import ScreenshotNoteKit

/// Shortcuts actions: request texts, a heading only into an empty session, a note for the screenshot, recording choice without settings.
@MainActor func quickCaptureTests() {
  let request = CaptureRequest(folderID: "f", title: "  Přihlášení  ", note: "\n", saveNow: true)
  assert(request.title == "Přihlášení" && request.note == nil && request.saveNow && request.folderID == "f")
  var empty = Draft(images: ["a.png"], comment: "")
  applyCaptureTexts(CaptureRequest(title: "Nový", note: "Chyba v menu"), image: "a.png", to: &empty)
  assert(empty.title == "Nový" && empty.imageNotes == ["a.png": "Chyba v menu"])
  var titled = Draft(images: ["a.png", "b.png"], comment: "", title: "Původní", imageNotes: ["a.png": "stará"])
  applyCaptureTexts(CaptureRequest(title: "Nový", note: "nová"), image: "b.png", to: &titled)
  assert(titled.title == "Původní" && titled.imageNotes == ["a.png": "stará", "b.png": "nová"])
  var untouched = Draft(images: ["a.png"], comment: "", title: " ")
  applyCaptureTexts(nil, image: "a.png", to: &untouched)
  assert(untouched.title == " " && untouched.imageNotes == nil)
  // Without a display there is nowhere to record; otherwise the target matches the remembered choice.
  assert(RecordingPreferences.remembered(screens: []) == nil)
  if let screen = NSScreen.screens.first, let choice = RecordingPreferences.remembered(screens: [screen]) {
    assert(
      choice.countdown == RecordingPreferences.countdown
        && (choice.target == .screen ? choice.region == nil : choice.region != nil))
  }
  print("PASS: Shortcuts capture request texts, heading only for untitled sessions and remembered recording choice")
}
