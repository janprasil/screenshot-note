import Foundation

@testable import ScreenshotNoteKit

/// Link from the web "Capture into session": only the environment's own scheme, the capture path and a single session parameter with a UUID.
func captureLinkTests() {
  let id = "0f8fad5b-d9cb-469f-a165-70867728950e"
  let parse = { (text: String, scheme: String?) in
    URL(string: text).flatMap { CaptureLink.session(from: $0, scheme: scheme) }
  }
  assert(parse("screenshotnote://capture?session=" + id, "screenshotnote")?.uuidString.lowercased() == id)
  assert(parse("SCREENSHOTNOTE://Capture/?session=" + id.uppercased(), "screenshotnote")?.uuidString.lowercased() == id)
  // A staging link does not open the production app and vice versa.
  assert(parse("screenshotnote-test://capture?session=" + id, "screenshotnote") == nil)
  assert(parse("screenshotnote://capture?session=" + id, "screenshotnote-test") == nil)
  assert(parse("screenshotnote://capture?session=" + id, nil) == nil)
  // Another action, path, extra parameters, credentials, fragment or an invalid ID are rejected.
  for bad in [
    "screenshotnote://open?session=" + id, "screenshotnote://capture/x?session=" + id,
    "screenshotnote://capture?session=" + id + "&save=1",
    "screenshotnote://capture?session=" + id + "&session=" + id, "screenshotnote://u:p@capture?session=" + id,
    "screenshotnote://capture?session=" + id + "#x",
    "screenshotnote://capture?session=not-a-uuid", "screenshotnote://capture?session=", "screenshotnote://capture",
    "screenshotnote://capture?session=0f8fad5bd9cb469fa16570867728950e",
  ] {
    assert(parse(bad, "screenshotnote") == nil, bad)
  }
  print("PASS: capture link accepts only the build scheme, capture host and one session UUID")
}
