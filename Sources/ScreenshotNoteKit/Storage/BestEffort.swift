import BridgeWire
import Foundation
import os

let stateLog = Logger(subsystem: AppEnvironment.current.bundleID, category: "state")

/// A state write whose failure should not stop the work (queue, index, Markdown migration).
/// The error is logged (Console.app, category `state`) and the caller decides from the result whether to continue.
/// The rule for when `try?` is enough is in CONTRIBUTING.md.
/// The label is fixed text without user data (StaticString), so it may be public in the log; the error text stays private.
@discardableResult func bestEffort(_ what: StaticString, _ body: () throws -> Void) -> Bool {
  do {
    try body()
    return true
  } catch {
    stateLog.error(
      "\(String(describing: what), privacy: .public) failed: \(error.localizedDescription, privacy: .private)")
    return false
  }
}

/// Moves all pairs or none: on error it moves back the ones already moved. A missing source is skipped.
/// The index should change only after `true` (M11).
func moveAll(_ pairs: [(URL, URL)], _ what: StaticString) -> Bool {
  var moved: [(URL, URL)] = []
  for (from, to) in pairs where FileManager.default.fileExists(atPath: from.path) {
    guard bestEffort(what, { try FileManager.default.moveItem(at: from, to: to) }) else {
      moveBack(moved)
      return false
    }
    moved.append((from, to))
  }
  return true
}
/// Reverts the moves in reverse order; a failure is only logged.
func moveBack(_ moved: [(URL, URL)]) {
  for (from, to) in moved.reversed() {
    bestEffort("move rollback") { try FileManager.default.moveItem(at: to, to: from) }
  }
}
