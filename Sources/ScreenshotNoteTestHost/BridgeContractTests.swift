import BridgeWire
import Foundation

@testable import ScreenshotNoteKit

/// Golden fixtures z rozšíření (docs/fixtures, kopie v tests/fixtures/bridge): Mac čte stejné zprávy, verzi,
/// toleranci okna a limity seznamů jako rozšíření. Kopii obnoví scripts/sync-bridge-fixtures.sh.
func bridgeContractTests() throws {
  func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw BrowserBridgeError(message: message) }
  }
  let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("tests/fixtures/bridge")
  func load(_ name: String) throws -> [String: Any] {
    guard
      let object = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent(name)))
        as? [String: Any]
    else { throw BrowserBridgeError(message: "\(name) is not an object") }
    return object
  }
  let contract = try load("contract.json")
  try check(contract["protocol"] as? Int == BridgeWire.protocolVersion, "protocol differs from the extension")
  try check(
    (contract["windowTolerancePoints"] as? NSNumber).map { CGFloat($0.doubleValue) } == bridgeWindowTolerance,
    "window tolerance differs")
  try check(
    contract["maxListNames"] as? Int == ContextPolicy.maxNames
      && contract["maxNameChars"] as? Int == ContextPolicy.maxNameChars, "list limits differ")

  // Zprávy z rozšíření mají pole, která Mac čte.
  let hello = try load("hello.json")
  let pong = try load("pong.json")
  let error = try load("capture-error.json")
  let result = try load("capture-result.json")
  try check(
    hello["type"] as? String == "hello" && hello["protocol"] as? Int == BridgeWire.protocolVersion
      && hello["extensionVersion"] is String && hello["browser"] is String, "hello shape")
  try check(
    pong["type"] as? String == "pong" && pong["id"] is String && pong["protocol"] as? Int == BridgeWire.protocolVersion,
    "pong shape")
  try check(
    error["type"] as? String == "capture.error" && error["id"] is String
      && (contract["captureErrorCodes"] as? [String])?.contains(error["code"] as? String ?? "") == true,
    "capture.error code")
  guard result["type"] as? String == "capture.result", result["id"] is String, let bundle = result["bundle"] else {
    throw BrowserBridgeError(message: "capture.result shape")
  }
  let data = try JSONSerialization.data(withJSONObject: bundle)
  try check(CaptureContextFiles(bundle: data)?.har != nil, "capture.result bundle is not accepted")
  // Okno 100,50 1200×800: posun o toleranci projde, o bod víc ne.
  let edge = 100 + bridgeWindowTolerance
  try check(
    bundleMatches(data, bounds: ["x": edge, "y": 50, "width": 1200, "height": 800])
      && !bundleMatches(data, bounds: ["x": edge + 1, "y": 50, "width": 1200, "height": 800]), "window tolerance edge")

  // Seznamy politiky: stejné pravidlo jako rozšíření (oříznutí, řídicí znaky, velikost písmen, limit po filtrování).
  let policy = try load("policy.json")
  // Porovnání po scalarech: Swift == bere NFC a NFD jako shodné, rozšíření ale musí vrátit tytéž znaky.
  for key in ["redactHeaders", "redactQueryParams"] {
    guard let input = (policy["input"] as? [String: Any])?[key] as? [String],
      let normalized = (policy["normalized"] as? [String: Any])?[key] as? [String]
    else { throw BrowserBridgeError(message: "policy fixture \(key)") }
    // Rozšíření začíná svými výchozími jmény a přidaná jména s nimi deduplikuje; Mac výchozí jména nezná.
    guard let defaults = (policy["defaults"] as? [String: Any])?[key] as? [String], normalized.starts(with: defaults)
    else { throw BrowserBridgeError(message: "policy defaults \(key)") }
    let extra = Array(normalized.dropFirst(defaults.count))
    // Mac počítá limit i u jmen, která rozšíření jako výchozí přeskočí; pořadí a podoba jmen musí sedět.
    let mac = ContextPolicy.names(input).filter { name in
      !defaults.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }
    // Bez výchozích jmen musí seznamy sedět celé; s nimi rozšíření může přidat víc (limit počítá jen přidaná).
    try check(
      (defaults.isEmpty ? extra.count == mac.count : extra.count >= mac.count)
        && mac.map { Array($0.unicodeScalars) } == extra.prefix(mac.count).map { Array($0.unicodeScalars) },
      "\(key) differs from the extension: \(mac.prefix(5)) vs \(extra.prefix(5))")
  }
  print(
    "PASS: bridge golden fixtures from the extension: protocol, window tolerance edge, list limits and dedup, hello/pong/capture.result/capture.error shapes"
  )
}
