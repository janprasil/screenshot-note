import AVFoundation
import AppKit

@testable import ScreenshotNoteKit

/// Annotations bound to page elements in a folder that takes no page elements: they keep moving, nothing about the page
/// goes along. `small` is a real 640×400 recording, the cloud version of `recorded` is 1920×1246.
@MainActor func videoPositionsTests(root: URL, recorded: RecordingResult, small: RecordingResult) async throws {
  var problems: [String] = []
  func expect(_ condition: Bool, _ message: String) { if !condition { problems.append(message) } }
  func finish(_ line: String) {
    assert(problems.isEmpty, "\n" + problems.joined(separator: "\n"))
    print(line)
  }
  let policies = CloudContextPolicies.defaults
  CloudContextPolicies.defaults = UserDefaults(suiteName: "sn-test-" + UUID().uuidString)!
  defer { CloudContextPolicies.defaults = policies }
  let hevc = try Data(contentsOf: small.video)
  let standard = try Data(contentsOf: recorded.cloud!)

  // The contract's positions; everything that tells about the page has a mark, so it can be searched for.
  let secret = "zz-secret", named = secret + "-name"
  let page = ["selector": "#" + secret, "tag": secret, "role": secret, "name": named, "text": named]
  var object = json(try videoQualityFixture("local-sidecar"))
  object["elements"] = (object["elements"] as! [String: Any]).mapValues { _ in page }
  let sidecar = try JSONSerialization.data(withJSONObject: object)
  let spans = try VideoElementSidecar(data: sidecar).visible("e2")
  let size = VideoAnnotations.Video(width: 3024, height: 1964, durationMs: 4000)
  let bound = VideoAnnotations.Item(
    number: 1, kind: .element, color: "#FF9500", comment: "Button", rect: [300, 601, 333, 75], visible: spans,
    element: .init(key: "e2", selector: "#" + secret, name: named))
  let still = VideoAnnotations.Item(
    number: 2, kind: .rectangle, comment: "Edge", rect: [3000, 1900, 24, 64], visible: [[0, 4000]])
  /// What the editor leaves after annotating a recording made with page elements on.
  func annotate(_ poster: URL, _ items: [VideoAnnotations.Item], video: Bool = true) throws {
    if video {
      try JSONEncoder().encode(
        VideoInfo(durationMs: 4000, width: 3024, height: 1964, frames: [.init(file: "1.png", ms: 0)])
      ).write(to: videoSidecars(poster)[1].appendingPathComponent("video.json"))
      try sidecar.write(to: videoElementsSidecar(poster))
      try VideoLayerFiles(
        overlay: nil, annotations: items.isEmpty ? nil : VideoAnnotations(video: size, annotations: items)
      ).write(to: videoLayer(poster))
    }
    var mark = Mark(
      tool: .element, points: [NSPoint(x: 1, y: 1), NSPoint(x: 4, y: 4)], color: .systemOrange, width: 4,
      text: items.first?.comment ?? "", bold: false, italic: false, underline: false, fontSize: 28)
    mark.element = ElementInfo(number: 1, selector: "#" + secret, tag: secret, name: named, text: named, key: "e2")
    try JSONEncoder().encode(
      AnnotationDocument(
        marks: items.contains { $0.element != nil } ? [mark] : [], crop: NSRect(x: 0, y: 0, width: 8, height: 6))
    ).write(to: annotationSidecar(poster))
  }
  func leaks(_ data: Data) -> Bool { data.range(of: Data(secret.utf8)) != nil }
  func leaks(under folder: URL, _ mark: String = "zz-secret") -> [String] {
    (fm.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
      .filter { (try? Data(contentsOf: $0))?.range(of: Data(mark.utf8)) != nil }.map(\.lastPathComponent)
  }
  /// The page context of an item, with its elements; the caption of a cloud item has page data only next to one.
  func context(_ poster: URL) throws {
    try JSONSerialization.data(withJSONObject: ["elements": [page]]).write(to: contextSidecars(poster)[0])
  }
  func policy(_ change: (inout ContextPolicy) -> Void) -> ContextPolicy {
    var policy = ContextPolicy()
    change(&policy)
    return policy
  }
  let off = policy { $0.enabled = false }
  /// The reduced pair: positions of `e2` only, and the annotation bound to it by the key.
  func checkReduced(_ elements: Data?, _ annotations: Data?, _ name: String) throws {
    let positions = json(elements ?? Data())
    expect(
      positions["elements"] as? [String: [String: String]] == ["e2": [:]],
      "\(name): only the used key, empty: \(positions["elements"] ?? "no sidecar")")
    let frames = positions["frames"] as? [[String: Any]] ?? []
    expect(
      !frames.isEmpty
        && frames.allSatisfy {
          Set(($0["set"] as! [String: Any]).keys).union($0["gone"] as? [String] ?? []).isSubset(of: ["e2"])
        }, "\(name): frames of that key only: \(frames)")
    // Segment 1 has its first frame although the element is not in it.
    expect(
      frames.map { $0["t"] as? Int } == [0, 150, 300, 450, 600, 2000, 3000, 3150, 3300, 3450],
      "\(name): no frame without a change: \(frames.map { $0["t"] ?? "" })")
    let first = (json(annotations ?? Data())["annotations"] as? [[String: Any]])?.first ?? [:]
    expect(
      first["kind"] as? String == "element" && first["element"] as? [String: String] == ["key": "e2"]
        && first["color"] as? String == "#FF9500" && first["visible"] as? [[Int]] == spans,
      "\(name): the annotation follows the element: \(first)")
    expect(
      (try? VideoElementSidecar(data: elements ?? Data()))?.visible("e2") == spans
        && (try? VideoAnnotations(data: annotations ?? Data())) != nil, "\(name): this Mac reads both")
  }
  func inCloud(_ name: String, _ body: (VideoCloud) async throws -> Void) async throws {
    let web = try await VideoCloud(root: root.appendingPathComponent(name))
    web.limits = VideoCloud.limits
    web.media = ["duration_ms": 4000, "width": 1920, "height": 1246]
    defer { web.restore() }
    do { try await body(web) } catch { problems.append("\(name): \(error)") }
  }
  func item(_ web: VideoCloud, _ name: String, _ items: [VideoAnnotations.Item]) throws {
    try web.item(name, hevc, cloud: standard, ms: 4000)
    try annotate(web.shots.appendingPathComponent(name), items)
  }

  // Nothing is stored for a new cloud folder: its page context is off.
  try await inCloud("cloud") { web in
    try item(web, "a.png", [bound, still])
    let id = try await web.save(["a.png"], "Off")
    try checkReduced(
      web.attachments[id + "/1/elements"]?.0, web.attachments[id + "/1/annotations"]?.0, "cloud")
    expect(web.sent(id).contains("1/video") && !web.sent(id).contains("1/overlay"), "not drawn into the picture too")
    let caption = (web.manifests[id]?["captions"] as? [String])?.first ?? ""
    expect(caption.contains("<!-- sn:track e2 -->") && caption.contains(": Button"), caption)
    for _ in 1...2 { await web.store.refresh(web.c) }
    let files = assetVideoFiles(
      web.target.appendingPathComponent("assets"), try previousSessions(for: web.topic)[0].images[0])
    try checkReduced(try? Data(contentsOf: files[2]), try? Data(contentsOf: files[4]), "synced folder")
    expect(!fm.fileExists(atPath: files[3].path), "synced folder: no picture")
    let sent = web.attachments.values.map(\.0) + [try JSONSerialization.data(withJSONObject: web.manifests)]
    expect(!sent.contains(where: leaks) && leaks(under: web.target).isEmpty, "page data: \(leaks(under: web.target))")
    expect(web.library.pendingCount == 0, web.library.lastError ?? "")
    // An annotation without an element does not need the positions.
    try item(web, "b.png", [still])
    let plain = try await web.save(["b.png"], "Plain")
    expect(web.sent(plain).contains("1/annotations") && !web.sent(plain).contains("1/elements"), "no positions")
  }
  finish("PASS: annotations of a video saved to a cloud folder without page context follow their elements by key only")

  // Page context turned off while the video is being sent.
  try await inCloud("turned-off") { web in
    CloudContextPolicies.set(ContextPolicy(), for: web.topic.cloudFolderID!)
    try item(web, "a.png", [bound])
    var turned = false
    web.before = { [unowned web] _, path in
      if path.hasSuffix("/frame-1"), !turned {
        turned = true
        CloudContextPolicies.set(off, for: web.topic.cloudFolderID!)
      }
      return nil
    }
    // Looks at every accepted file, also one that a later request replaces.
    var leaked: [String] = []
    web.after = { [unowned web] _, path in
      leaked += web.attachments.filter { leaks($0.value.0) }.map(\.key)
      return nil
    }
    let id = try await web.save(["a.png"], "Turned")
    try checkReduced(
      web.attachments[id + "/1/elements"]?.0, web.attachments[id + "/1/annotations"]?.0, "turned off")
    expect(turned && leaked.isEmpty && web.library.pendingCount == 0, "\(leaked) \(web.library.lastError ?? "")")
    for _ in 1...2 { await web.store.refresh(web.c) }
    let files = assetVideoFiles(
      web.target.appendingPathComponent("assets"), try previousSessions(for: web.topic)[0].images[0])
    try checkReduced(try? Data(contentsOf: files[2]), try? Data(contentsOf: files[4]), "turned off, synced folder")
    expect(leaks(under: web.target).isEmpty, "synced folder: \(leaks(under: web.target))")
  }
  try await inCloud("texts-off") { web in
    CloudContextPolicies.set(ContextPolicy(), for: web.topic.cloudFolderID!)
    try item(web, "a.png", [bound])
    var leaked: [String] = []
    web.before = { [unowned web] _, path in
      if path.hasSuffix("/frame-1") {
        CloudContextPolicies.set(policy { $0.includeElementText = false }, for: web.topic.cloudFolderID!)
      }
      return nil
    }
    web.after = { [unowned web] _, _ in
      leaked += web.attachments.filter { $0.value.0.range(of: Data(named.utf8)) != nil }.map(\.key)
      return nil
    }
    let id = try await web.save(["a.png"], "Texts")
    for _ in 1...2 { await web.store.refresh(web.c) }
    expect(
      leaked.isEmpty && web.attachments[id + "/1/elements"].map { leaks($0.0) } == true
        && web.attachments[id + "/1/annotations"].map { leaks($0.0) } == true,
      "element texts turned off: selectors go, names do not: \(leaked) \(web.sent(id))")
    expect(
      leaks(under: web.target, named).isEmpty && !leaks(under: web.target).isEmpty,
      "element texts turned off, synced folder: \(leaks(under: web.target, named))")
  }
  // Whole positions the web took before an error do not stay there.
  for refused in [false, true] {
    try await inCloud("left-behind-\(refused)") { web in
      CloudContextPolicies.set(ContextPolicy(), for: web.topic.cloudFolderID!)
      try item(web, "a.png", refused ? [bound] : [still])
      var failed = false
      web.before = { method, path in
        guard method == "PUT" else { return nil }
        if path.hasSuffix("/annotations"), !failed {
          failed = true
          return (503, "service_unavailable")
        }
        return refused && failed && path.hasSuffix("/elements") ? (400, "invalid_parameters") : nil
      }
      let id = try await web.save(["a.png"], "Left")
      expect(web.attachments[id + "/1/elements"].map { leaks($0.0) } == true, "whole positions are there first")
      CloudContextPolicies.set(off, for: web.topic.cloudFolderID!)
      for _ in 1...2 { await web.tick(after: 4000) }
      expect(
        !web.attachments.values.contains { leaks($0.0) } && !web.sent(id).contains("1/elements")
          && web.sent(id).contains("1/annotations") && web.library.pendingCount == 0,
        "whole positions are deleted (refused \(refused)): \(web.sent(id)) \(web.library.lastError ?? "")")
    }
  }
  // What another Mac added to the same video between an error and the retry is not this job's to delete.
  for allowed in [true, false] {
    try await inCloud("another-mac-\(allowed)") { web in
      if allowed { CloudContextPolicies.set(ContextPolicy(), for: web.topic.cloudFolderID!) }
      try item(web, "a.png", [])
      try? fm.removeItem(at: videoElementsSidecar(web.shots.appendingPathComponent("a.png")))
      var failed = false
      web.before = { _, path in
        defer { failed = failed || path.hasSuffix("/frame-1") }
        return path.hasSuffix("/frame-1") && !failed ? (503, "service_unavailable") : nil
      }
      let id = try await web.save(["a.png"], "Another")
      for kind in ["overlay", "elements", "annotations"] {
        web.attachments[id + "/1/" + kind] = (Data(kind.utf8), [:])
      }
      for _ in 1...2 { await web.tick(after: 4000) }
      expect(
        failed && web.library.pendingCount == 0
          && web.sent(id) == ["1/annotations", "1/elements", "1/frame-1", "1/overlay", "1/video"],
        "the layer of another Mac stays (page elements \(allowed)): \(web.sent(id)) \(web.library.lastError ?? "")")
    }
  }
  // The page context waiting in the outbox follows the policy too; a retry sends the same file.
  for (name, texts) in [("texts", true), ("elements", false)] {
    try await inCloud("context-" + name) { web in
      let folder = web.topic.cloudFolderID!
      CloudContextPolicies.set(ContextPolicy(), for: folder)
      try cloudFixturePNG(0.3).write(to: web.shots.appendingPathComponent("s.png"))
      try context(web.shots.appendingPathComponent("s.png"))
      let id = try web.library.enqueue(
        Draft(images: ["s.png"], comment: "", title: "Context", topic: web.topic), root: web.shots, folders: [web.topic]
      ).uuidString.lowercased()
      CloudContextPolicies.set(
        policy {
          $0.includeElementText = !texts
          $0.includeElements = texts
        }, for: folder)
      var hashes: [String?] = []
      web.after = { [unowned web] _, path in
        guard path.hasSuffix("/context") else { return nil }
        hashes.append(web.attachments[id + "/1/context"].map { sessionFingerprint($0.0) })
        return hashes.count == 1 ? (503, "service_unavailable") : nil
      }
      await web.library.sync()
      let waiting = web.library.jobs().first?.0.appendingPathComponent("1.context.json")
      expect(waiting.flatMap { try? Data(contentsOf: $0) }.map(leaks) == true, "the file of the job stays whole")
      await web.tick(after: 4000)
      let sent = web.attachments[id + "/1/context"]?.0
      expect(
        sent.map { $0.range(of: Data(named.utf8)) == nil && leaks($0) == texts } == true && hashes.count == 2
          && Set(hashes).count == 1 && web.library.pendingCount == 0,
        "context by the current policy (\(name)): \(sent.map { String(decoding: $0, as: UTF8.self) } ?? "") \(hashes)")
    }
  }
  // The web took the captions, but its answer was lost; then the policy changed either way.
  for whole in [true, false] {
    try await inCloud("lost-manifest-\(whole)") { web in
      let folder = web.topic.cloudFolderID!
      CloudContextPolicies.set(ContextPolicy(), for: folder)
      try cloudFixturePNG(0.3).write(to: web.shots.appendingPathComponent("s.png"))
      try annotate(web.shots.appendingPathComponent("s.png"), [bound], video: false)
      try context(web.shots.appendingPathComponent("s.png"))
      let id = try web.library.enqueue(
        Draft(images: ["s.png"], comment: "", title: "Lost", topic: web.topic), root: web.shots, folders: [web.topic]
      ).uuidString.lowercased()
      if !whole { CloudContextPolicies.set(off, for: folder) }
      web.loseManifest = true
      await web.library.sync()
      let first = web.manifests[id]?["captions"] as? [String]
      expect(first.map { leaks(Data($0[0].utf8)) } == whole && web.library.pendingCount == 1, "the answer is lost")
      CloudContextPolicies.set(whole ? off : ContextPolicy(), for: folder)
      await web.tick(after: 4000)
      expect(
        web.manifests[id]?["captions"] as? [String] == first && web.library.pendingCount == 0
          && web.library.parkedItems.isEmpty,
        "the same captions go again (whole \(whole)): \(web.library.parkedItems.map(\.title)) \(web.library.lastError ?? "")"
      )
    }
  }
  // Never sent whole: a conflict of another kind does not bring the whole captions to the web.
  try await inCloud("foreign-manifest") { web in
    let folder = web.topic.cloudFolderID!
    CloudContextPolicies.set(ContextPolicy(), for: folder)
    try cloudFixturePNG(0.3).write(to: web.shots.appendingPathComponent("s.png"))
    try annotate(web.shots.appendingPathComponent("s.png"), [bound], video: false)
    try context(web.shots.appendingPathComponent("s.png"))
    let id = try web.library.enqueue(
      Draft(images: ["s.png"], comment: "", title: "Foreign", topic: web.topic), root: web.shots, folders: [web.topic]
    ).uuidString.lowercased()
    CloudContextPolicies.set(off, for: folder)
    web.manifests[id] = ["captions": ["other"]]
    web.strictManifests = true
    await web.library.sync()
    expect(
      web.library.parkedItems.count == 1 && !web.refusedManifests.contains { leaks($0) }
        && web.refusedManifests.count == 1, "parked: \(web.refusedManifests.count)")
  }
  // An original placed before the policy changed, but not yet marked so, is the job's own.
  for own in [true, false] {
    try await inCloud("placed-\(own)") { web in
      let folder = web.topic.cloudFolderID!
      CloudContextPolicies.set(ContextPolicy(), for: folder)
      try item(web, "a.png", [bound, still])
      web.before = { _, path in path.hasSuffix("/frame-1") ? (503, "service_unavailable") : nil }
      let id = try await web.save(["a.png"], "Placed")
      for _ in 1...2 { await web.store.refresh(web.c) }
      let files = assetVideoFiles(
        web.target.appendingPathComponent("assets"), try previousSessions(for: web.topic)[0].images[0])
      expect((try? Data(contentsOf: files[4])).map(leaks) == true, "placed whole")
      let base = try Topics.checkedDestination(web.target.path)
      // Element texts off, then page elements too, then all of it back on.
      for step in [policy { $0.includeElementText = false }, off, ContextPolicy()] {
        CloudContextPolicies.set(step, for: folder)
        if !own { try Data("changed".utf8).write(to: files[4]) }
        guard let job = web.library.videoJobs().first else {
          expect(false, "the job waits")
          break
        }
        try web.library.updateVideoJob(job.0) { $0.originals = .keep }
        _ = try await web.store.placeOriginals(UUID(uuidString: id)!, base: base)
        let placed = web.library.videoJobs().first?.1.originals == .onDisk
        let texts = leaks(under: web.target, named), all = leaks(under: web.target)
        if own {
          expect(
            placed && texts.isEmpty == !(step.enabled && step.includeElementText) && all.isEmpty == !step.enabled,
            "replaced by the current policy: \(placed) \(texts) \(all)")
          if !step.enabled {
            try checkReduced(try? Data(contentsOf: files[2]), try? Data(contentsOf: files[4]), "placed")
          }
        } else {
          expect(!placed && (try? Data(contentsOf: files[4])) == Data("changed".utf8), "a changed file stays")
        }
      }
      expect((try? Data(contentsOf: files[0])) == hevc, "the original stays")
    }
  }
  // Saved without a network: the captions and an edit wait with page data.
  try await inCloud("caption") { web in
    @MainActor func reduced(_ id: String, _ comment: String) -> Bool {
      let caption = (web.manifests[id]?["captions"] as? [String])?.first ?? ""
      return !leaks(Data(caption.utf8)) && caption.contains("- **[1] Element** <!-- sn:area ")
        && caption.hasSuffix(" <!-- sn:track e2 -->: " + comment)
    }
    let folder = web.topic.cloudFolderID!
    CloudContextPolicies.set(ContextPolicy(), for: folder)
    try item(web, "a.png", [bound])
    try context(web.shots.appendingPathComponent("a.png"))
    let id = try web.library.enqueue(
      Draft(images: ["a.png"], comment: "", title: "Offline", topic: web.topic), root: web.shots, folders: [web.topic])
    let slot = id.uuidString.lowercased()
    expect(
      web.library.jobs().first?.1.manifest.captions[0].contains("`#\(secret)` „\(named)“: Button") == true,
      "waits with page data")
    CloudContextPolicies.set(off, for: folder)
    await web.library.sync()
    await web.finishVideos()
    expect(reduced(slot, "Button"), "caption: \(web.manifests[slot]?["captions"] ?? "")")

    CloudContextPolicies.set(ContextPolicy(), for: folder)
    for _ in 1...2 { await web.store.refresh(web.c) }
    let work = web.root.appendingPathComponent("work")
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    var draft = try workingDraft(from: previousSessions(for: web.topic)[0], topic: web.topic, root: work)
    let poster = work.appendingPathComponent(draft.images[0])
    var other = bound
    other.comment = "Other"
    try annotate(poster, [other])
    try context(poster)
    let original = CloudLibrary.editFields(draft)
    draft.imageNotes = nil
    let record = SessionIndex.shared.cloud(id, base: try Topics.checkedDestination(web.target.path))!
    try web.library.enqueueEdit(
      draft, root: work, sessionID: id, base: record.shas!, original: original, revision: "1")
    expect(
      web.library.edits().first?.1.fields.captions[0].contains(named) == true, "the edit waits with page data")
    web.manifests[slot]?["captions"] = ["unchanged"]
    CloudContextPolicies.set(off, for: folder)
    // The edit knows its folder also without the session's record.
    SessionIndex.shared.remove(record)
    await web.library.sync()
    await web.finishVideos()
    expect(
      web.library.edits().isEmpty && reduced(slot, "Other"), "edit: \(web.manifests[slot]?["captions"] ?? "")")
  }
  finish(
    "PASS: page context or element texts turned off after saving reduce the positions, annotations, page context, captions and the copy in the synced folder; whole ones never leave or stay on the web, files of another Mac and changed ones stay"
  )

  // A web that does not know the reduced files: the annotations are in the picture and nothing is left to send.
  for kind in ["elements", "annotations"] {
    for (status, code) in [(400, "invalid_parameters")] + (kind == "elements" ? [(404, "not_found")] : []) {
      try await inCloud("refused-\(kind)-\(status)") { web in
        try item(web, "a.png", [bound])
        var slot = ""
        web.before = { [unowned web] method, path in
          guard method == "PUT", path.hasSuffix("/" + kind) else { return nil }
          // Static annotations are taken: then the web has no positions.
          return kind == "elements" || web.sent(slot).contains("1/elements") ? (status, code) : nil
        }
        // The session is known only after it was saved.
        let answer = web.before
        web.before = { [unowned web] in
          slot = web.order.last ?? ""
          return answer($0, $1)
        }
        let id = try await web.save(["a.png"], "Refused")
        let picture = web.attachments[id + "/1/overlay"].flatMap { NSBitmapImageRep(data: $0.0) }
        let there = web.attachments[id + "/1/annotations"].flatMap { try? VideoAnnotations(data: $0.0) }
        expect(
          web.sent(id) == ["1/annotations", "1/frame-1", "1/overlay", "1/video"]
            && there?.annotations.map(\.kind) == [.rectangle] && there?.annotations[0].comment == "Button"
            && (picture?.colorAt(x: 190, y: 400)?.alphaComponent ?? 0) > 0.5,
          "\(kind) \(status): \(web.sent(id)) \(web.library.lastError ?? "")")
        let requests = web.requests.count
        for _ in 1...3 { await web.tick(after: 4000) }
        expect(
          web.requests.count == requests && web.library.pendingCount == 0 && web.library.parkedItems.isEmpty,
          "\(kind) \(status): sent once: \(web.requests)")
      }
    }
  }
  // The picture of the first try is on the web, that of the second one too: an error in between loses neither.
  try await inCloud("refused-retry") { web in
    try item(web, "a.png", [bound, still])
    // The static one is drawn, so the first try sends a picture too.
    let drawn = try drawnLayer(CGSize(width: 3024, height: 1964)) {
      $0.fill(CGRect(x: 3000, y: 0, width: 24, height: 64))
    }
    try NSBitmapImageRep(cgImage: drawn).representation(using: .png, properties: [:])!.write(
      to: videoLayer(web.shots.appendingPathComponent("a.png")).overlay)
    var failed = false
    web.before = { [unowned web] method, path in
      guard method == "PUT", path.hasSuffix("/annotations") else { return nil }
      if web.sent(web.order.last ?? "").contains("1/elements") { return (400, "invalid_parameters") }
      defer { failed = true }
      return failed ? nil : (503, "service_unavailable")
    }
    let id = try await web.save(["a.png"], "Retry")
    for _ in 1...2 { await web.tick(after: 4000) }
    let picture = web.attachments[id + "/1/overlay"].flatMap { NSBitmapImageRep(data: $0.0) }
    expect(
      failed && web.library.pendingCount == 0 && (picture?.colorAt(x: 190, y: 400)?.alphaComponent ?? 0) > 0.5,
      "the retry keeps the bound annotation in the picture: \(web.sent(id)) \(web.library.lastError ?? "")")
  }
  // Whole annotations refused for another reason: nothing on the web is touched.
  try await inCloud("refused-whole") { web in
    CloudContextPolicies.set(ContextPolicy(), for: web.topic.cloudFolderID!)
    try item(web, "a.png", [bound])
    web.before = { method, path in
      method == "PUT" && path.hasSuffix("/annotations") ? (400, "invalid_parameters") : nil
    }
    let id = try await web.save(["a.png"], "Whole")
    expect(
      web.sent(id) == ["1/elements", "1/frame-1", "1/video"] && !web.requests.contains { $0.hasPrefix("DELETE") },
      "whole positions stay: \(web.sent(id)) \(web.requests)")
  }
  finish(
    "PASS: a web that refuses the reduced positions or annotations gets them in the picture, also after an error in between; whole ones are not touched"
  )

  // The reduced positions move exactly like the whole ones (ADR 0007, point 5), also in pixels of the cloud version.
  func positions(_ frames: [[String: Any]]) throws -> Data {
    var object = object
    object["elements"] = ["e2": page, "e5": page]
    object["frames"] = frames
    return try JSONSerialization.data(withJSONObject: object)
  }
  func frame(_ t: Int, _ e2: Int?, _ e5: Int?, segment: Int = 0) -> [String: Any] {
    var set: [String: Any] = [:]
    if let e2 { set["e2"] = [600, e2, 333, 75] }
    if let e5 { set["e5"] = [10, e5, 20, 20] }
    return ["t": t, "segment": segment, "set": set]
  }
  var random: UInt64 = 7
  func next(_ below: UInt64) -> Int {
    random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return Int((random >> 33) % below)
  }
  var long: [[String: Any]] = []
  var (t, e2, e5) = (0, 300, 300)
  while t < 3900 {
    let segment = t / 1500
    let first = long.last?["segment"] as? Int != segment
    // Also moves of a pixel, which the cloud version may round away.
    let (one, two) = (next(3) == 0, next(2) == 0)
    if one { e2 += 1 + next(2) * next(90) }
    if two || !one { e5 += 1 + next(2) * next(40) }
    long.append(frame(t, one || first ? e2 : nil, two || !one || first ? e5 : nil, segment: segment))
    t += [40, 150, 150, 450][next(4)]
  }
  for (name, frames) in [
    ("pause", [frame(0, 900, 5), frame(150, nil, 6), frame(300, 600, nil)]),
    ("jump", [frame(0, 900, 5), frame(900, nil, 6), frame(1050, 600, nil)]), ("random", long),
  ] {
    let whole = try positions(frames)
    let part = elementPositions(whole, of: ["e2"])!
    func cloud(_ data: Data) -> Data {
      cloudElements(data, from: (3024, 1964), to: (1920, 1246), limits: .standard) ?? Data()
    }
    for (pixels, whole, part) in [("local", whole, part), ("cloud", cloud(whole), cloud(part))] {
      let (all, own) = (try VideoElementSidecar(data: whole), try VideoElementSidecar(data: part))
      let wrong = stride(from: 0, through: 4000, by: 10).filter {
        all.rect("e2", at: Double($0)) != own.rect("e2", at: Double($0))
      }
      expect(wrong.isEmpty, "\(name) \(pixels): moves differently at \(wrong.prefix(5))")
    }
    let kept = (json(part)["frames"] as? [Any])?.count ?? 0
    expect(name != "random" || kept < frames.count, "\(name): \(kept) of \(frames.count) frames")
  }
  finish("PASS: reduced positions move exactly like the whole ones, before and after the rescale to the cloud version")

  // The same in a local folder, with page context off or only without page elements.
  let shots = root.appendingPathComponent("shots")
  func local(_ name: String, _ change: (inout ContextPolicy) -> Void) -> Topic {
    var topic = Topic(
      id: name, name: name, detail: "", folder: root.appendingPathComponent(name).path, combined: false,
      combinedFile: "N.md")
    var policy = ContextPolicy()
    change(&policy)
    topic.contextPolicy = policy
    return topic
  }
  func saved(_ topic: Topic) throws -> [URL] {
    assetVideoFiles(
      URL(fileURLWithPath: topic.folder).appendingPathComponent("assets"), try previousSessions(for: topic)[0].images[0]
    )
  }
  for topic in [local("off", { $0.enabled = false }), local("no-elements", { $0.includeElements = false })] {
    let name = topic.name
    let poster = shots.appendingPathComponent(name + ".png")
    try fm.createDirectory(at: videoSidecars(poster)[1], withIntermediateDirectories: true)
    try cloudFixturePNG(0.4).write(to: poster)
    try hevc.write(to: videoSidecars(poster)[0])
    try cloudFixturePNG(0.9).write(to: videoSidecars(poster)[1].appendingPathComponent("1.png"))
    try annotate(poster, [bound, still])
    try context(poster)
    try finishSession(
      Draft(
        images: [name + ".png"], comment: "", title: "T", topic: topic,
        contexts: [name + ".png": name + ".png.context.json"]), root: shots, folders: [topic])
    var files = try saved(topic)
    try checkReduced(try? Data(contentsOf: files[2]), try? Data(contentsOf: files[4]), name)
    let folder = URL(fileURLWithPath: topic.folder)
    expect(!fm.fileExists(atPath: files[3].path) && leaks(under: folder).isEmpty, "\(name): \(leaks(under: folder))")

    // Reopened: the player and the export move them, the editor binds another one, saving keeps both.
    let work = root.appendingPathComponent(name + "-work")
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    let draft = try workingDraft(from: previousSessions(for: topic)[0], topic: topic, root: work)
    let again = work.appendingPathComponent(draft.images[0])
    let layer = try VideoLayer(poster: again)
    func shown(_ ms: Double) throws -> Data? {
      try drawnLayer(CGSize(width: 640, height: 400)) {
        layer?.draw(in: $0, size: CGSize(width: 640, height: 400), at: ms)
      }.dataProvider?.data as Data?
    }
    let (start, hidden, later) = (try shown(0), try shown(2500), try shown(3000))
    expect(
      start != later && start != hidden && later != hidden && hidden?.allSatisfy { $0 == 0 } == true,
      "\(name): the player moves it")
    let video = root.appendingPathComponent(name + ".mp4")
    try exportVideoWithAnnotations(poster: again, to: video)
    expect(fm.fileExists(atPath: video.path), "\(name): export with annotations")
    func edited(_ number: Int) throws -> DrawingView {
      let canvas = DrawingView(
        image: NSImage(contentsOf: again)!, frame: NSRect(x: 0, y: 0, width: 600, height: 400))
      canvas.videoElements = VideoElementSidecar.load(poster: again)
      let target = ElementTarget(
        index: 2, selector: "", tag: "", name: "", text: "", depth: 0, rect: NSRect(x: 1, y: 1, width: 2, height: 2),
        key: "e2")
      canvas.marks = [canvas.elementMark(target, number: number)]
      let items = canvas.videoAnnotations(size)
      try commitVideoAnnotations(
        poster: again,
        prepared: prepareVideoAnnotations(
          poster: again, annotations: items, layer: VideoLayer(overlay: nil, bound: canvas.videoBoundMarks())))
      try JSONEncoder().encode(
        AnnotationDocument(marks: canvas.marks, crop: NSRect(origin: .zero, size: canvas.image.size))
      ).write(to: annotationSidecar(again))
      return canvas
    }
    let canvas = try edited(3)
    expect(
      canvas.videoElements?.targets(at: 0, imageSize: canvas.image.size).map(\.key) == ["e2"],
      "\(name): the editor offers the element")
    try finishSession(draft, root: work, folders: [topic])
    files = try saved(topic)
    try checkReduced(try? Data(contentsOf: files[2]), try? Data(contentsOf: files[4]), name + " edited")
    let there = try VideoAnnotations(data: Data(contentsOf: files[4])).annotations
    expect(
      there.map(\.element?.key) == ["e2", nil, "e2"] && there.map(\.number) == [1, 2, 3]
        && !fm.fileExists(atPath: files[3].path) && leaks(under: folder).isEmpty, "\(name) edited: \(there)")

    // Removing the page context takes the positions too: the annotations stay where they were made.
    let last = root.appendingPathComponent(name + "-last")
    try fm.createDirectory(at: last, withIntermediateDirectories: true)
    let composer = Composer(
      draft: try workingDraft(from: previousSessions(for: topic)[0], topic: topic, root: last), root: last)
    expect(composer.dropImageContext(composer.draft.images[0]), "\(name): context removed")
    try finishSession(composer.draft, root: last, folders: [topic])
    files = try saved(topic)
    let left = try VideoAnnotations(data: Data(contentsOf: files[4])).annotations
    expect(
      !fm.fileExists(atPath: files[2].path) && fm.fileExists(atPath: files[3].path)
        && left.allSatisfy { $0.element == nil && $0.kind == .rectangle && $0.visible == [[0, 4000]] },
      "\(name) without context: \(left)")
  }
  // Without element texts the selector stays and the texts go, in every file.
  let topic = local("no-texts") { $0.includeElementText = false }
  let poster = shots.appendingPathComponent("no-texts.png")
  try fm.createDirectory(at: videoSidecars(poster)[1], withIntermediateDirectories: true)
  try cloudFixturePNG(0.4).write(to: poster)
  try hevc.write(to: videoSidecars(poster)[0])
  try cloudFixturePNG(0.9).write(to: videoSidecars(poster)[1].appendingPathComponent("1.png"))
  try annotate(poster, [bound])
  try context(poster)
  try finishSession(
    Draft(
      images: ["no-texts.png"], comment: "", title: "T", topic: topic,
      contexts: ["no-texts.png": "no-texts.png.context.json"]), root: shots, folders: [topic])
  let folder = URL(fileURLWithPath: topic.folder)
  let texts = leaks(under: folder, named)
  expect(
    texts.isEmpty && leaks(under: folder, "`#\(secret)`: Button").contains { $0.hasSuffix(".md") },
    "without element texts: \(texts) \(leaks(under: folder))")
  // An annotation whose positions are gone and that never had a selector is written as a rectangle.
  let canvas = DrawingView(
    image: NSImage(data: try cloudFixturePNG(0.4))!, frame: NSRect(x: 0, y: 0, width: 600, height: 400))
  canvas.marks = [
    canvas.elementMark(
      ElementTarget(
        index: 2, selector: "", tag: "", name: "", text: "", depth: 0, rect: NSRect(x: 1, y: 1, width: 2, height: 2),
        key: "e2"), number: 1)
  ]
  let unbound = VideoAnnotations(video: size, annotations: canvas.videoAnnotations(size))
  expect(
    unbound.annotations[0].kind == .rectangle && (try? VideoAnnotations(data: unbound.data())) != nil,
    "\(unbound.annotations)")
  finish(
    "PASS: a local folder without page elements keeps bound annotations moving in the player, the export and the editor, without page data; one without element texts keeps the selector; removed context makes them static"
  )
}

private struct AnnotationDocument: Encodable {
  var marks: [Mark]
  var crop: NSRect
}
