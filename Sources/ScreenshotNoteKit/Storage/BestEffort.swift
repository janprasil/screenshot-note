import BridgeWire
import Foundation
import os

let stateLog = Logger(subsystem: AppEnvironment.current.bundleID, category: "state")

/// Zápis stavu, jehož selhání nemá zastavit práci (fronta, index, migrace Markdownu).
/// Chyba se zapíše do logu (Console.app, kategorie `state`) a volající podle výsledku rozhodne, zda pokračovat.
/// Pravidlo, kdy stačí `try?`, je v CONTRIBUTING.md.
/// Popisek je pevný text bez uživatelských dat (StaticString), proto smí být v logu veřejně; text chyby zůstává soukromý.
@discardableResult func bestEffort(_ what: StaticString, _ body: () throws -> Void) -> Bool {
 do { try body(); return true }
 catch { stateLog.error("\(String(describing: what), privacy: .public) failed: \(error.localizedDescription, privacy: .private)"); return false }
}
