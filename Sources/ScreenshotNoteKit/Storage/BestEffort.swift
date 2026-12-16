import BridgeWire
import Foundation
import os

let stateLog = Logger(subsystem: AppEnvironment.current.bundleID, category: "state")

/// Zápis stavu, jehož selhání nemá zastavit práci (fronta, index, migrace Markdownu).
/// Chyba se zapíše do logu (Console.app, kategorie `state`) a volající podle výsledku rozhodne, zda pokračovat.
/// Pravidlo, kdy stačí `try?`, je v CONTRIBUTING.md.
/// Popisek je pevný text bez uživatelských dat (StaticString), proto smí být v logu veřejně; text chyby zůstává soukromý.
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

/// Přesune všechny dvojice, nebo žádnou: při chybě vrátí už přesunuté zpět. Chybějící zdroj se přeskočí.
/// Index se má měnit až po `true` (M11).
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
/// Vrátí přesuny v opačném pořadí; selhání se jen zapíše do logu.
func moveBack(_ moved: [(URL, URL)]) {
  for (from, to) in moved.reversed() {
    bestEffort("move rollback") { try FileManager.default.moveItem(at: to, to: from) }
  }
}
