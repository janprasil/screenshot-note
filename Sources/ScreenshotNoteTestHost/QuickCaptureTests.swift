import AppKit

@testable import ScreenshotNoteKit

/// Akce Zkratek: texty požadavku, nadpis jen do prázdné relace, poznámka ke snímku, volba záznamu bez nastavení.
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
  // Bez displeje není kam nahrávat; jinak cíl odpovídá zapamatované volbě.
  assert(RecordingPreferences.remembered(screens: []) == nil)
  if let screen = NSScreen.screens.first, let choice = RecordingPreferences.remembered(screens: [screen]) {
    assert(
      choice.countdown == RecordingPreferences.countdown
        && (choice.target == .screen ? choice.region == nil : choice.region != nil))
  }
  print("PASS: Shortcuts capture request texts, heading only for untitled sessions and remembered recording choice")
}
