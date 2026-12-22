import AppKit

@testable import ScreenshotNoteKit

/// The JSON of a video's annotations by the ADR 0009 fixtures, and the layer files in assets/.
@MainActor func videoLayerTests() throws {
  let fixture = try videoQualityFixture("video-annotations")
  let valid = try VideoAnnotations(data: fixture)
  assert(valid.annotations.map(\.kind) == [.element, .rectangle, .text, .arrow] && valid.annotations[2].number == nil)
  assert(valid.annotations.map(\.color) == ["#FF9500", nil, nil, nil])
  // Another color space is converted, alpha is dropped, and only the contract's form is read.
  assert(
    NSColor(displayP3Red: 0, green: 0, blue: 1, alpha: 0.5).hex == "#0000FF"
      && NSColor(white: 0.5, alpha: 1).usingColorSpace(.sRGB)?.hex == NSColor(white: 0.5, alpha: 1).hex
      && NSColor(srgbRed: 1, green: 149 / 255, blue: 0, alpha: 0.3).hex == "#FF9500"
      && NSColor(hex: "#FF9500")?.hex == "#FF9500")
  assert(["FF9500", "#FF950", "#GG9500", "#ff9500", "#+F9500"].allSatisfy { NSColor(hex: $0) == nil })
  let again = try VideoAnnotations(data: valid.data())
  assert(again == valid)
  // Every invalid document of the contract: one value of the fixture changed or removed.
  func patched(_ node: Any, _ path: ArraySlice<Any>, _ value: Any?) -> Any {
    guard let key = path.first else { return value! }
    if let index = key as? Int, var list = node as? [Any] {
      list[index] = patched(list[index], path.dropFirst(), value)
      return list
    }
    var object = node as! [String: Any]
    if path.count == 1 {
      object[key as! String] = value
    } else {
      object[key as! String] = patched(object[key as! String]!, path.dropFirst(), value)
    }
    return object
  }
  let invalid = try json(videoQualityFixture("cases"))["invalidAnnotations"] as! [[String: Any]]
  for item in invalid {
    let changed = patched(json(fixture), (item["path"] as! [Any])[...], item["value"])
    let data = try JSONSerialization.data(withJSONObject: changed)
    assert((try? VideoAnnotations(data: data)) == nil, "accepted: \(item["name"]!)")
  }
  assert(invalid.count == 25)
  // An element needs a key or a selector.
  for (element, readable) in [
    (["key": "e2"], true), (["selector": "#save"], true), (["name": "Save"], false), ([:], false),
  ] {
    let changed = patched(json(fixture), ["annotations", 0, "element"], element)
    let data = try JSONSerialization.data(withJSONObject: changed)
    assert(((try? VideoAnnotations(data: data)) != nil) == readable, "\(element)")
  }
  // The positions take an element whole or empty.
  for (element, readable) in [
    ([:], true), (["selector": "#save", "tag": "button"], true), (["selector": "#save"], false),
    (["tag": "button"], false), (["name": "Save"], false),
  ] {
    let changed = patched(json(try videoQualityFixture("local-sidecar")), ["elements", "e2"], element)
    let data = try JSONSerialization.data(withJSONObject: changed)
    assert(((try? VideoElementSidecar(data: data)) != nil) == readable, "\(element)")
  }
  // Visible intervals by the element track.
  let samples = try json(videoQualityFixture("samples"))["visible"] as! [String: [String: [[Int]]]]
  for (kind, expected) in samples {
    let track = try VideoElementSidecar(data: videoQualityFixture(kind + "-sidecar"))
    for (key, spans) in expected { assert(track.visible(key) == spans, "\(kind) \(key): \(track.visible(key))") }
  }
  let local = try VideoElementSidecar(data: videoQualityFixture("local-sidecar"))
  // Over the limit the shortest gap closes first: e1 has gaps of 750 and 1000 ms.
  assert(local.visible("e1", limit: 2) == [[0, 2000], [3000, 3450]] && local.visible("e1", limit: 1) == [[0, 3450]])
  assert(local.visible("e999").isEmpty)
  // What this Mac writes stays within the limits.
  let long = VideoAnnotations(
    video: valid.video,
    annotations: (0..<500).map {
      .init(
        number: $0 == 1 ? 1 : $0, kind: .text, text: String(repeating: "ž", count: 60_000), rect: [0, 0, 1, 1],
        visible: [])
    })
  let written = try long.data()
  let limited = try VideoAnnotations(data: written)
  assert(written.count <= VideoAnnotations.bytes && limited.annotations.count == 500)
  assert(limited.annotations[0].number == nil && limited.annotations[1].number == 1)
  let twice = VideoAnnotations(video: valid.video, annotations: [valid.annotations[0], valid.annotations[0]])
  assert(twice.annotations.map(\.number) == [1, nil])
  print(
    "PASS: video annotations JSON accepts the ADR 0009 fixture, rejects its invalid documents, has the contract's visible times and stays within the limits"
  )

  // Session files: the layer goes to assets/ by the folder's context policy, with a link in the Markdown.
  let root = fm.temporaryDirectory.appendingPathComponent("video-layer-\(UUID().uuidString)", isDirectory: true)
  let shots = root.appendingPathComponent("shots")
  try fm.createDirectory(at: shots, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let sidecar = try videoQualityFixture("local-sidecar")
  let overlay = try cloudFixturePNG(0.3)
  let file = VideoAnnotations(
    video: .init(width: 3024, height: 1964, durationMs: 4000),
    annotations: [
      .init(
        number: 1, kind: .element, color: "#0000FF", comment: "Broken", rect: [300, 601, 333, 75],
        visible: local.visible("e2"),
        element: .init(key: "e2", selector: "#save", name: "Save")),
      .init(number: 2, kind: .arrow, rect: [500, 500, 200, 1], visible: [[0, 4000]]),
    ])
  func item(_ name: String) throws -> [URL] {
    let sides = videoSidecars(shots.appendingPathComponent(name))
    try cloudFixturePNG(0.5).write(to: shots.appendingPathComponent(name))
    try Data([1]).write(to: sides[0])
    try fm.createDirectory(at: sides[1], withIntermediateDirectories: true)
    try JSONEncoder().encode(VideoInfo(durationMs: 4000, width: 3024, height: 1964, frames: [])).write(
      to: sides[1].appendingPathComponent("video.json"))
    try sidecar.write(to: sides[2])
    try overlay.write(to: sides[3])
    try file.data().write(to: sides[4])
    return sides
  }
  func topic(_ name: String, _ policy: ContextPolicy) -> Topic {
    var topic = Topic(
      id: name, name: name, detail: "", folder: root.appendingPathComponent(name).path, combined: false,
      combinedFile: "N.md")
    topic.contextPolicy = policy
    return topic
  }
  func assets(_ topic: Topic) throws -> [String: Data] {
    let folder = URL(fileURLWithPath: topic.folder).appendingPathComponent("assets")
    var result: [String: Data] = [:]
    for name in try fm.contentsOfDirectory(atPath: folder.path) {
      for ext in videoLayerExtensions where name.hasSuffix("." + ext) {
        assert(result[ext] == nil, "two layers: \(name)")
        result[ext] = try Data(contentsOf: folder.appendingPathComponent(name))
      }
    }
    return result
  }
  func markdown(_ topic: Topic) throws -> String {
    let name = try fm.contentsOfDirectory(atPath: topic.folder).first { $0.hasSuffix(".md") }!
    return try String(contentsOf: URL(fileURLWithPath: topic.folder).appendingPathComponent(name), encoding: .utf8)
  }
  // Saving empties the draft.
  _ = try item("A.png")
  let open = topic("open", ContextPolicy())
  try finish(
    Draft(images: ["A.png"], comment: "", title: "T", topic: open), root: shots,
    dest: URL(fileURLWithPath: open.folder))
  let exported = try assets(open)
  let exportedFile = try VideoAnnotations(data: exported["video-annotations.json"]!)
  assert(exported["overlay.png"] == overlay && exportedFile == file)
  let text = try markdown(open)
  assert(text.contains("-1.video-annotations.json>)") && text.contains("[![Video"), text)
  // The link is not a part of the caption when the session is read again.
  let work = root.appendingPathComponent("work")
  try fm.createDirectory(at: work, withIntermediateDirectories: true)
  let reopened = try workingDraft(from: previousSessions(for: open)[0], topic: open, root: work)
  let image = reopened.images[0]
  assert((reopened.imageNotes?[image] ?? "").isEmpty, "\(reopened.imageNotes ?? [:])")
  let back = layerFiles(work.appendingPathComponent(image))
  assert(back?.overlay == overlay && back?.annotations == file)
  // Removing the context takes the page data out of the layer too, in the draft and after saving in assets/.
  let composer = Composer(draft: reopened, root: work)
  assert(composer.dropImageContext(image))
  try finishSession(composer.draft, root: work, folders: [open])
  let cleaned = try assets(open)
  let cleanedFile = try VideoAnnotations(data: cleaned["video-annotations.json"]!)
  assert(
    cleanedFile.annotations.map(\.kind) == [.rectangle, .arrow] && cleanedFile.annotations[0].comment == "Broken"
      && cleaned["overlay.png"] != overlay && cleaned["overlay.png"] != nil)
  assert(!String(decoding: cleaned["video-annotations.json"]!, as: UTF8.self).contains("#save"))
  // A folder without page elements keeps only the key into the positions; one without element texts the selector too.
  var noElements = ContextPolicy()
  noElements.includeElements = false
  var noText = ContextPolicy()
  noText.includeElementText = false
  for (name, policy) in [("closed", noElements), ("textless", noText)] {
    let folder = topic(name, policy)
    _ = try item("A.png")
    try finish(
      Draft(images: ["A.png"], comment: "", title: "T", topic: folder), root: shots,
      dest: URL(fileURLWithPath: folder.folder))
    let first = try VideoAnnotations(data: assets(folder)["video-annotations.json"]!).annotations[0]
    assert(
      name == "closed"
        ? first.kind == .element && first.element == .init(key: "e2") && first.visible == local.visible("e2")
        : first.element == .init(key: "e2", selector: "#save"))
  }
  print(
    "PASS: the annotation layer goes to assets/ with a Markdown link by the folder's context policy, comes back with a reopened session and loses page data with removed context"
  )
}

/// The layer of a video as the app reads it; an unreadable one ends the test.
func layerFiles(_ poster: URL) -> VideoLayerFiles? { try! VideoLayerFiles.read(poster: poster) }
func playedLayer(_ poster: URL) -> VideoLayer? { try! VideoLayer(poster: poster) }
