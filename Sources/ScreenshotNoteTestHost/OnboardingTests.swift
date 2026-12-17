import BridgeWire
import Foundation

@testable import ScreenshotNoteKit

/// First-launch guide: only a new install or an unfinished guide; an existing install is marked as done.
func onboardingTests() throws {
  func store() -> UserDefaults {
    let name = "sn-onboarding-" + UUID().uuidString
    let d = UserDefaults(suiteName: name)!
    d.removePersistentDomain(forName: name)
    return d
  }
  let fresh = store()
  assert(Onboarding.pending(fresh) && !fresh.bool(forKey: Onboarding.doneKey))
  for key in ["topics", "destination", "defaultTopic", "lastTopic", "shortcutOnboardingDone"] {
    let existing = store()
    existing.set("x", forKey: key)
    assert(!Onboarding.pending(existing) && existing.bool(forKey: Onboarding.doneKey))
  }
  let shortcut = store()
  shortcut.set(Data([1]), forKey: "shortcut2")
  assert(!Onboarding.pending(shortcut))
  // An unfinished guide continues even after the folder is saved (relaunch after allowing screen recording).
  let resumed = store()
  resumed.set(Onboarding.Step.permissions.rawValue, forKey: Onboarding.stepKey)
  resumed.set("/tmp/x", forKey: "destination")
  assert(Onboarding.pending(resumed))
  let done = store()
  done.set(true, forKey: Onboarding.doneKey)
  done.set(1, forKey: Onboarding.stepKey)
  assert(!Onboarding.pending(done))
  // New default folder; the old one stays only for an install that has it on disk and no other path saved.
  // Staging and local builds have the environment name in their default folders, production the original path.
  let suffix = AppEnvironment.current.label.map { " (\($0))" } ?? ""
  assert(
    destination.path.hasSuffix("/Documents/ScreenshotNote\(suffix)/Default")
      || UserDefaults.standard.string(forKey: "destination") != nil)
  assert(legacyDestination.lastPathComponent == "Screenshot Note\(suffix)")
  let legacy = fm.temporaryDirectory.appendingPathComponent("sn-legacy-" + UUID().uuidString, isDirectory: true)
  let missing = store()
  pinLegacyDestination(missing, legacy: legacy)
  assert(missing.object(forKey: "destination") == nil)
  try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: legacy) }
  let pinned = store()
  pinLegacyDestination(pinned, legacy: legacy)
  assert(pinned.string(forKey: "destination") == legacy.path)
  let custom = store()
  custom.set("/tmp/own", forKey: "destination")
  pinLegacyDestination(custom, legacy: legacy)
  assert(custom.string(forKey: "destination") == "/tmp/own")
  let topics = store()
  topics.set(Data([1]), forKey: "topics")
  pinLegacyDestination(topics, legacy: legacy)
  assert(topics.object(forKey: "destination") == nil)
  // An empty folder list (all in the cloud) counts as none: the old folder is pinned.
  let emptied = store()
  emptied.set(try JSONEncoder().encode([Topic]()), forKey: "topics")
  pinLegacyDestination(emptied, legacy: legacy)
  assert(emptied.string(forKey: "destination") == legacy.path)
  // An existing or finished install must not turn the recommended defaults on again (guide from Settings).
  let upgraded = store()
  upgraded.set("/tmp/x", forKey: "destination")
  _ = Onboarding.pending(upgraded)
  assert(upgraded.bool(forKey: Onboarding.defaultsKey))
  let finished = store()
  finished.set(true, forKey: Onboarding.doneKey)
  _ = Onboarding.pending(finished)
  assert(finished.bool(forKey: Onboarding.defaultsKey))
  let newcomer = store()
  _ = Onboarding.pending(newcomer)
  assert(!newcomer.bool(forKey: Onboarding.defaultsKey))
}
