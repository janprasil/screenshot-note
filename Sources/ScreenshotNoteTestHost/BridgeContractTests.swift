import BridgeWire
import Foundation

@testable import ScreenshotNoteKit

/// Golden fixtures from the extension (docs/fixtures, copied to tests/fixtures/bridge): the Mac reads the same messages, version,
/// window tolerance and list limits as the extension. scripts/sync-bridge-fixtures.sh refreshes the copy.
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

  // Messages from the extension have the fields the Mac reads.
  let hello = try load("hello.json")
  let pong = try load("pong.json")
  let error = try load("capture-error.json")
  let result = try load("capture-result.json")
  try check(
    hello["type"] as? String == "hello" && hello["protocol"] as? Int == BridgeWire.protocolVersion
      && hello["extensionVersion"] is String && hello["browser"] is String, "hello shape")
  // ADR 0007: the extension announces element recording; the Mac sends record.* only then.
  try check((hello["features"] as? [String])?.contains("record") == true, "hello does not announce record")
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
  // ADR 0007: record.error uses the capture codes; record.result carries the ADR track that the sidecar test maps.
  let recordError = try load("record-error.json")
  try check(
    recordError["type"] as? String == "record.error" && recordError["id"] is String
      && (contract["captureErrorCodes"] as? [String])?.contains(recordError["code"] as? String ?? "") == true,
    "record.error code")
  let recordResult = try load("record-result.json")
  let adrTrack = try JSONSerialization.jsonObject(
    with: Data(contentsOf: dir.deletingLastPathComponent().appendingPathComponent("video-elements/track.json")))
  try check(
    recordResult["type"] as? String == "record.result" && recordResult["id"] is String
      && recordResult["track"] as? NSDictionary == (try load("record-track.json")) as NSDictionary
      && recordResult["track"] as? NSDictionary == adrTrack as? NSDictionary,
    "record.result track differs from the ADR 0007 fixture")
  let data = try JSONSerialization.data(withJSONObject: bundle)
  try check(CaptureContextFiles(bundle: data)?.har != nil, "capture.result bundle is not accepted")
  // Window 100,50 1200×800: a shift by the tolerance passes, one point more does not.
  let edge = 100 + bridgeWindowTolerance
  try check(
    bundleMatches(data, bounds: ["x": edge, "y": 50, "width": 1200, "height": 800])
      && !bundleMatches(data, bounds: ["x": edge + 1, "y": 50, "width": 1200, "height": 800]), "window tolerance edge")

  // Policy lists: the same rule as the extension (trimming, control characters, letter case, limit after filtering).
  let policy = try load("policy.json")
  // Compare by scalars: Swift == treats NFC and NFD as equal, but the extension must return the same characters.
  for key in ["redactHeaders", "redactQueryParams"] {
    guard let input = (policy["input"] as? [String: Any])?[key] as? [String],
      let normalized = (policy["normalized"] as? [String: Any])?[key] as? [String]
    else { throw BrowserBridgeError(message: "policy fixture \(key)") }
    // The extension starts with its default names and deduplicates added names against them; the Mac does not know the default names.
    guard let defaults = (policy["defaults"] as? [String: Any])?[key] as? [String], normalized.starts(with: defaults)
    else { throw BrowserBridgeError(message: "policy defaults \(key)") }
    let extra = Array(normalized.dropFirst(defaults.count))
    // The Mac counts the limit also for names the extension skips as defaults; the order and form of names must match.
    let mac = ContextPolicy.names(input).filter { name in
      !defaults.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }
    // Without default names the lists must match in full; with them the extension may add more (the limit counts only added names).
    try check(
      (defaults.isEmpty ? extra.count == mac.count : extra.count >= mac.count)
        && mac.map { Array($0.unicodeScalars) } == extra.prefix(mac.count).map { Array($0.unicodeScalars) },
      "\(key) differs from the extension: \(mac.prefix(5)) vs \(extra.prefix(5))")
  }
  print(
    "PASS: bridge golden fixtures from the extension: protocol, window tolerance edge, list limits and dedup, hello/pong/capture.result/capture.error/record.result/record.error shapes"
  )
}
