import Foundation

@testable import ScreenshotNoteKit

/// Pages of a video (ADR 0013) over the shared fixtures: the bundle of the extension becomes the context the web reads.
@MainActor func recordedPagesTests() throws {
  var problems = Problems()
  let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("tests/fixtures")
  func load(_ name: String) throws -> [String: Any] {
    try JSONSerialization.jsonObject(with: Data(contentsOf: fixtures.appendingPathComponent(name))) as? [String: Any]
      ?? [:]
  }
  func json(_ data: Data?) -> NSDictionary? {
    data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? NSDictionary
  }
  func files(_ bundle: [String: Any]) throws -> CaptureContextFiles? {
    CaptureContextFiles(bundle: try JSONSerialization.data(withJSONObject: bundle))
  }
  let bundle = try load("bridge/pages-bundle.json")
  let received = try files(bundle)
  let recorded = [
    RecordedStep(t: 0, app: "Google Chrome"),
    RecordedStep(
      t: 11_500, app: "Google Chrome", click: .init(t: 11_500, x: 1, y: 1, button: .left),
      target: ClickTarget(role: "link", name: "Objednávka 42")),
  ]
  let steps = (recorded + (received?.pageSteps ?? [])).sorted { $0.t < $1.t }
  let context = CaptureContextFiles.combining(received, mac: ["steps": macSteps(steps, names: true)!], text: false)!
    .context
  problems.expect(json(context) == (try load("pages/context.json")) as NSDictionary, "context of a video with pages")
  let listed = ContextSummary(context)?.pages ?? []
  problems.expect(
    listed.map(\.title) == ["0:00  Přihlášení", "0:09  Objednávky", "0:12  Objednávka 42", "0:15  Nápověda"]
      && listed.last?.url == "https://docs.example.org/help", "pages listed in the context: \(listed)")
  var long = try load("pages/context.json")
  long["pages"] = (0..<12).map {
    [
      "title": $0 == 0 ? " " : "Page \($0)", "url": "https://example.com/\($0)",
      "visible": [[$0 * 1000, $0 * 1000 + 500]],
    ]
  }
  let rows = ContextSummary(try JSONSerialization.data(withJSONObject: long))?.pageRows() ?? []
  problems.expect(
    rows.count == 11 && rows.first?.title == "0:00  https://example.com/0" && rows[9].title == "0:09  Page 9"
      && rows.last?.title.contains("2") == true && rows.last?.tip == nil,
    "a long list of pages is cut and a blank title shows the address: \(rows)")
  var policy = ContextPolicy()
  policy.includeBodies = true
  func outgoing(_ policy: ContextPolicy) -> Data? {
    outgoingContext(context, policy: policy) { _ in nil }.flatMap {
      restrictedContext($0, har: false, policy: policy)
    }
  }
  policy.includeConsole = false
  problems.expect(
    json(outgoing(policy)) == (try load("pages/context-without-console.json")) as NSDictionary,
    "context without console")
  policy.includeNetwork = false
  let quiet = json(outgoing(policy))?["pages"] as? [[String: Any]] ?? []
  problems.expect(
    quiet.count == 4
      && quiet.allSatisfy { ($0["summary"] as? [String: Int])?.values.allSatisfy { $0 == 0 } == true },
    "counts of pages without console and network: \(quiet)")
  policy.includeSteps = false
  problems.expect(json(outgoing(policy))?["mac"] == nil, "steps to pages without the steps switch")

  // Without the browser part the steps have nothing to refer to.
  let own = json(macOnlyContext(context))?.value(forKeyPath: "mac.steps.items") as? [[String: Any]]
  problems.expect(
    own?.map { $0["kind"] as? String } == ["app", "click"], "steps without the browser part: \(own ?? [])")
  let pagesOnly = CaptureContextFiles.combining(
    received, mac: ["steps": macSteps(received?.pageSteps ?? [], names: true)!], text: false)!
  problems.expect(macOnlyContext(pagesOnly.context) == nil, "a context with nothing but steps to missing pages")

  problems.expect(
    ContextSummary(context)?.steps.contains { $0.hasSuffix("`Objednávka 42`") && $0.hasPrefix("0:12 ") } == true,
    "steps in Markdown: \(ContextSummary(context)?.steps ?? [])")

  // Invalid pages are left out and the rest stays as from an older extension.
  func changed(_ change: (inout [[String: Any]]) -> Void) throws -> CaptureContextFiles? {
    var bundle = bundle
    var pages = bundle["pages"] as? [[String: Any]] ?? []
    change(&pages)
    bundle["pages"] = pages
    return try files(bundle)
  }
  let invalid: [(String, (inout [[String: Any]]) -> Void)] = [
    ("no page", { $0 = [] }),
    ("another id", { $0[1]["id"] = "page_9" }),
    ("without an address", { $0[0]["url"] = nil }),
    ("never visible", { $0[0]["visible"] = [Any]() }),
    ("after the end", { $0[0]["visible"] = [[0, 9_000_000]] }),
    ("overlap", { $0[0]["visible"] = [[0, 10_000]] }),
    ("fraction", { $0[0]["visible"] = [[0.5, 100]] }),
    ("over the limit", { $0 = Array(repeating: $0[0], count: maxRecordedPages + 1) }),
  ]
  for (name, change) in invalid {
    let result = try changed(change)
    let object = json(result?.context)
    problems.expect(
      result?.pageSteps.isEmpty == true && object?["page"] != nil && object?["pages"] == nil
        && object?["recording"] == nil, "invalid pages kept: \(name)")
  }
  var single = bundle
  single["recording"] = nil
  problems.expect(json(try files(single)?.context)?["pages"] == nil, "pages without the recording")
  problems.report(
    "PASS: pages of a video: shared fixtures to the context, counts by policy, steps to pages only with the browser part, invalid pages left out"
  )
}
