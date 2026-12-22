import AVFoundation
import AppKit

@testable import ScreenshotNoteKit

/// Annotations of a video and its clean recording are never lost without a word. `small` is a real 640×400 recording.
@MainActor func videoLayerSafetyTests(root: URL, recorded: RecordingResult, small: RecordingResult) async throws {
  var problems: [String] = []
  func expect(_ condition: Bool, _ message: String) { if !condition { problems.append(message) } }
  func report(_ line: String) {
    assert(problems.isEmpty, "\n" + problems.joined(separator: "\n"))
    print(line)
  }
  func fails(_ body: () throws -> Void) -> Bool {
    do { try body() } catch { return true }
    return false
  }
  let data: (URL) -> Data? = { try? Data(contentsOf: $0) }
  let mp4 = try Data(contentsOf: small.video)
  let size = CGSize(width: 640, height: 400)
  let picture = try drawnLayer(size) {
    $0.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    $0.fill(CGRect(x: 0, y: 200, width: 320, height: 200))
  }
  func mark(_ number: Int, _ comment: String) -> VideoAnnotations.Item {
    .init(
      number: number, kind: .rectangle, comment: comment, rect: [0, 0, 320, 200], visible: [[0, small.durationMs]])
  }
  func annotate(_ poster: URL, _ items: [VideoAnnotations.Item]) throws {
    try commitVideoAnnotations(
      poster: poster,
      prepared: prepareVideoAnnotations(poster: poster, annotations: items, layer: VideoLayer(overlay: picture)))
  }
  /// A video item in `folder`; `annotated` = with a layer and without the editable document, like a reopened one.
  @discardableResult func item(_ folder: URL, _ name: String, tint: CGFloat = 0.4, annotated: Bool = false) throws
    -> URL
  {
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let poster = folder.appendingPathComponent(name)
    let sides = videoSidecars(poster)
    try cloudFixturePNG(tint).write(to: poster)
    try mp4.write(to: sides[0])
    try fm.createDirectory(at: sides[1], withIntermediateDirectories: true)
    try cloudFixturePNG(0.9).write(to: sides[1].appendingPathComponent("1.png"))
    try JSONEncoder().encode(
      VideoInfo(durationMs: small.durationMs, width: 640, height: 400, frames: [.init(file: "1.png", ms: 0)])
    ).write(to: sides[1].appendingPathComponent("video.json"))
    if annotated {
      try annotate(poster, [mark(1, "first")])
      try fm.removeItem(at: videoOriginals(poster))
    }
    return poster
  }
  func addClicks(_ poster: URL) throws {
    try writeVideoClicks(
      [.init(t: 1, x: 2, y: 3, button: .left)], .init(width: 640, height: 400, durationMs: small.durationMs),
      poster: poster)
  }
  func addKey(_ file: URL) throws {
    var object = json(try Data(contentsOf: file))
    object["reviewed"] = true
    try JSONSerialization.data(withJSONObject: object).write(to: file)
  }
  func folder(_ name: String) -> Topic {
    var topic = Topic(
      id: name, name: name, detail: "", folder: root.appendingPathComponent(name).path, combined: false,
      combinedFile: "N.md")
    topic.contextPolicy = ContextPolicy()
    return topic
  }

  // A layer that cannot be read (another tool added a key, a damaged picture) is not taken for a missing one.
  let shots = root.appendingPathComponent("shots")
  for (n, name) in [(3, "picture.png"), (4, "json.png")] {
    let poster = try item(shots, name, annotated: true)
    let file = videoSidecars(poster)[n]
    if n == 3 { try Data([1, 2, 3]).write(to: file) } else { try addKey(file) }
    let before = videoSidecars(poster)[3...].map(data)
    expect(fails { try annotate(poster, [mark(2, "second")]) }, "\(name): the next edit is refused")
    expect(videoSidecars(poster)[3...].map(data) == before, "\(name): the unreadable layer stays as it is")
    let target = folder("refused-" + name)
    expect(
      fails {
        try finishSession(Draft(images: [name], comment: "", title: "T", topic: target), root: shots, folders: [target])
      },
      "\(name): saving it as a new item is refused")
    expect(videoSidecars(poster)[3...].map(data) == before, "\(name): and the draft stays")
  }
  // A saved session whose JSON another tool changed: a text edit saves and keeps the file.
  let open = folder("open")
  try item(shots, "a.png", annotated: true)
  try finishSession(Draft(images: ["a.png"], comment: "", title: "T", topic: open), root: shots, folders: [open])
  let assets = URL(fileURLWithPath: open.folder).appendingPathComponent("assets")
  let saved = try previousSessions(for: open)[0].images[0]
  try addKey(assetVideoFiles(assets, saved)[4])
  let changed = data(assetVideoFiles(assets, saved)[4])
  let work = root.appendingPathComponent("work")
  try fm.createDirectory(at: work, withIntermediateDirectories: true)
  var reopened = try workingDraft(from: previousSessions(for: open)[0], topic: open, root: work)
  reopened.comment = "Text"
  expect(!fails { try finishSession(reopened, root: work, folders: [open]) }, "a text edit of that session is saved")
  expect(
    try previousSessions(for: open)[0].images == [saved] && data(assetVideoFiles(assets, saved)[4]) == changed,
    "with the changed file kept")
  report("PASS: an unreadable annotation layer is reported and kept, never replaced by one without its annotations")

  // The parked clean recording replaces the playable video only when it really is that recording.
  let cut = root.appendingPathComponent("cut.mp4")
  let cutter = AVAssetExportSession(asset: AVURLAsset(url: small.video), presetName: AVAssetExportPresetPassthrough)!
  cutter.outputURL = cut
  cutter.outputFileType = .mp4
  cutter.timeRange = CMTimeRange(start: .zero, duration: CMTime(value: 2, timescale: 10))
  await cutter.export()
  for (name, parked) in [
    ("empty", Data()), ("half", mp4.prefix(mp4.count / 2)), ("size", try Data(contentsOf: recorded.cloud!)),
    ("short", try Data(contentsOf: cut)),
  ] {
    for items in [[mark(1, "first")], []] {
      let poster = try item(root.appendingPathComponent("burned"), name + ".png")
      try fm.createDirectory(at: videoOriginals(poster), withIntermediateDirectories: true)
      try parked.write(to: videoOriginals(poster).appendingPathComponent("video.mp4"))
      try cloudFixturePNG(0.9).write(to: videoOriginals(poster).appendingPathComponent("1.png"))
      expect(fails { try annotate(poster, items) }, "\(name): a wrong clean recording is an error")
      expect(
        data(videoSidecars(poster)[0]) == mp4 && !fm.fileExists(atPath: videoSidecars(poster)[4].path)
          && hasBurnedAnnotations(poster), "\(name): the playable video stays")
      try fm.removeItem(at: root.appendingPathComponent("burned"))
    }
  }
  report("PASS: a damaged, cut or different clean recording never replaces the playable video of an old annotated item")

  // A save that did not end is not sent out.
  let unfinished = try item(shots, "half.png", annotated: true)
  try fm.createDirectory(
    at: videoSidecars(unfinished)[1].appendingPathComponent(".backup-x"), withIntermediateDirectories: true)
  let halfTopic = folder("half")
  expect(
    fails {
      try finishSession(
        Draft(images: ["half.png"], comment: "", title: "T", topic: halfTopic), root: shots, folders: [halfTopic])
    } && fm.fileExists(atPath: unfinished.path), "an interrupted save of annotations is not exported")

  // The editor finishes it without another change and keeps the annotation from before; a save that fails and is taken back leaves no mark.
  let editor = AnnotationEditor()
  editor.canvas = DrawingView(
    image: NSImage(contentsOf: unfinished)!, frame: NSRect(x: 0, y: 0, width: 600, height: 400))
  editor.canvas.marks = [
    Mark(
      tool: .rectangle, points: [NSPoint(x: 10, y: 10), NSPoint(x: 40, y: 30)], color: .red, width: 3, text: "",
      bold: false, italic: false, underline: false, fontSize: 12)
  ]
  editor.recordInitialState()
  editor.baseData = try Data(contentsOf: unfinished)
  editor.workingURL = unfinished
  editor.isVideo = true
  editor.interrupted = isVideoSaveInterrupted(unfinished)
  try Data().write(to: videoSaveMarker(unfinished))
  expect(editor.hasUnsavedChanges, "an interrupted save counts as a change")
  try editor.saveWorkingImage()
  expect(
    !isVideoSaveInterrupted(unfinished) && layerFiles(unfinished)?.annotations?.annotations.count == 2,
    "saving again finishes it")
  editor.interrupted = false
  editor.canvas.marks = []
  let document = annotationSidecar(unfinished)
  try fm.removeItem(at: document)
  try fm.createDirectory(at: document, withIntermediateDirectories: true)
  expect(fails { try editor.saveWorkingImage() }, "a document that cannot be written is an error")
  expect(
    !isVideoSaveInterrupted(unfinished) && layerFiles(unfinished)?.annotations?.annotations.count == 2,
    "and the item is as before")

  // Links next to a renamed image.
  let links = [
    videoMarkdown("S-1.png", durationMs: 1000), "> [!bug]- X",
    "> - [A](<assets/S-1.video-annotations.json>) · [HAR](<assets/S-1.har>) · [C](<assets/S-1.context.json>)",
    videoMarkdown("S-2.png", durationMs: 1000), "> - [A](<assets/S-2.video-annotations.json>)",
  ].joined(separator: "\n")
  let renamed = rewriteImageLinks(
    links, order: ["S-1.png", "S-2.png"], rename: ["S-1.png": "S-2.png", "S-2.png": "S-1 2.png"])
  expect(
    renamed
      == links.replacingOccurrences(of: "S-2", with: "S-1 2").replacingOccurrences(of: "S-1.", with: "S-2."),
    "links follow the image: \(renamed)")

  // An annotation of a cloud image that the poster does not show.
  let web = try await VideoCloud(root: root.appendingPathComponent("web"))
  defer { web.restore() }
  try item(web.shots, "a.png", annotated: true)
  let id = try await web.save(["a.png"], "Annotated")
  await web.tick()
  await web.store.refresh(web.c)
  func reopen(_ name: String) throws -> (Draft, URL) {
    let work = web.root.appendingPathComponent(name)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    return (try workingDraft(from: previousSessions(for: web.topic)[0], topic: web.topic, root: work), work)
  }
  func edit(_ draft: Draft, _ work: URL) throws {
    let record = SessionIndex.shared.cloud(UUID(uuidString: id)!, base: try Topics.checkedDestination(web.target.path))!
    try web.library.enqueueEdit(
      draft, root: work, sessionID: UUID(uuidString: id)!, base: record.shas!, original: CloudLibrary.editFields(draft),
      revision: "1")
  }
  var (draft, workCloud) = try reopen("text")
  draft.comment = "Text"
  expect(!fails { try edit(draft, workCloud) }, "a text edit of an annotated cloud video is sent")
  (draft, workCloud) = try reopen("marks")
  try annotate(workCloud.appendingPathComponent(draft.images[0]), [mark(2, "second")])
  expect(fails { try edit(draft, workCloud) }, "a new annotation of a cloud video is refused, not lost")
  (draft, workCloud) = try reopen("removed")
  let bare = workCloud.appendingPathComponent(draft.images[0])
  for file in videoLayer(bare).all { try fm.removeItem(at: file) }
  try Data().write(to: annotationSidecar(bare))
  expect(fails { try edit(draft, workCloud) }, "so is removing all annotations")
  (draft, workCloud) = try reopen("interrupted")
  try Data().write(to: videoSaveMarker(workCloud.appendingPathComponent(draft.images[0])))
  expect(fails { try edit(draft, workCloud) }, "an interrupted save of a cloud video is refused")
  let waiting = try item(web.shots, "i.png", tint: 0.3, annotated: true)
  try Data().write(to: videoSaveMarker(waiting))
  var refused = false
  do { _ = try await web.save(["i.png"], "Interrupted") } catch { refused = true }
  expect(refused, "an interrupted save is not uploaded")

  // The same MP4 already lies in the folder, its layer does not: the layer is placed too.
  let placed = web.target.appendingPathComponent("assets")
  try addClicks(item(web.shots, "b.png", tint: 0.7, annotated: true))
  web.gate.paused = true
  let other = try await web.save(["b.png"], "Layer")
  await web.store.refresh(web.c)
  let record = SessionIndex.shared.cloud(UUID(uuidString: other)!, base: try Topics.checkedDestination(web.target.path))
  let layer = Array(assetVideoFiles(placed, record?.images[0] ?? "")[3...])
  expect(layer.allSatisfy { fm.fileExists(atPath: $0.path) }, "the layer and the clicks are placed with their video")
  if let (directory, _) = web.library.videoJobs().first(where: { $0.1.sessionID.uuidString.lowercased() == other }) {
    try web.library.updateVideoJob(directory) { $0.originals = .keep }
    for file in layer { try? fm.removeItem(at: file) }
    await web.store.refresh(web.c)
    expect(layer.allSatisfy { fm.fileExists(atPath: $0.path) }, "also next to the same video without it")
  } else {
    expect(false, "the video waits")
  }
  // Stopping sync takes the layer for a file of the app.
  let known = web.store.knownFiles(try Topics.checkedDestination(web.target.path))
  expect(layer.allSatisfy { known.contains(SessionIndex.key($0)) }, "stopping sync knows the layer")
  report("PASS: links, folder and cloud keep the annotation layer; unfinished and unsendable annotations are refused")

  // Save Locally of a parked item.
  let parkedWeb = try await VideoCloud(root: root.appendingPathComponent("parked"))
  try addClicks(item(parkedWeb.shots, "k.png", tint: 0.6, annotated: true))
  let kept = videoLayer(parkedWeb.shots.appendingPathComponent("k.png")).all.map(data)
  let trashedID = try await parkedWeb.save(["k.png"], "Kept")
  parkedWeb.trashed = [trashedID]
  await parkedWeb.store.refresh(parkedWeb.c)
  let export = root.appendingPathComponent("saved-locally")
  if let parked = parkedWeb.parked("Kept") {
    try parkedWeb.library.saveParkedLocally(parked, to: export)
  } else {
    expect(false, "the trashed session is parked")
  }
  parkedWeb.restore()
  let saves = (fm.enumerator(at: export, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
  func content(_ suffix: String) -> [Data?] { saves.filter { $0.path.hasSuffix(suffix) }.map(data) }
  expect(content(".mp4") == [mp4], "the clean original")
  expect(
    videoLayerExtensions.map { content("." + $0) } == kept.map { [$0] } && !kept.contains(nil),
    "its layer: \(saves.map(\.lastPathComponent))")
  expect(content(".clicks.json").count == 1, "its recorded clicks")
  expect(
    content(".md").compactMap { $0.map { String(decoding: $0, as: UTF8.self) } }.contains {
      $0.contains(".video-annotations.json>)")
    }, "the Markdown links the annotations")
  report("PASS: Save Locally of a parked video brings its clean original with the annotation layer and its link")

  // Moving a local folder to the cloud takes the layer along.
  let local = folder("transfer")
  try item(shots, "t.png", tint: 0.2, annotated: true)
  try finishSession(Draft(images: ["t.png"], comment: "", title: "Moved", topic: local), root: shots, folders: [local])
  let localFiles = assetVideoLayer(
    URL(fileURLWithPath: local.folder).appendingPathComponent("assets"), try previousSessions(for: local)[0].images[0])
  let moved = localFiles.all.map(data)
  /// Videos in the outbox with this layer; the cloud version gets it burned in from there.
  func queued() -> Int {
    let files = fm.enumerator(at: web.library.queue, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
    return files.filter { $0.path.hasSuffix(".overlay.png") && data($0) == moved[0] }.count
  }
  let before = queued()
  _ = try await FolderTransfers(directory: root.appendingPathComponent("transfers")).move(
    local, to: web.topic, library: web.library, folders: web.store)
  expect(!moved.contains(nil) && queued() == before + 1, "the transfer queues the video with its layer")
  expect(localFiles.all.map(data) == moved, "and leaves the local files")
  report("PASS: a transferred folder takes the annotation layer along")

  // The same from a subfolder (#233), and the note is then moved to another one on the web.
  let tree = try await VideoCloud(root: root.appendingPathComponent("tree"), mapped: false)
  let nested = folder("nested")
  tree.local = [nested]
  try item(tree.shots, "n.png", tint: 0.3, annotated: true)
  let bugs = URL(fileURLWithPath: nested.folder).appendingPathComponent("Bugs")
  try fm.createDirectory(at: bugs, withIntermediateDirectories: true)
  var inside = Draft(images: ["n.png"], comment: "", title: "Nested", topic: nested)
  inside.subfolder = "Bugs"
  try finishSession(inside, root: tree.shots, folders: [nested])
  /// The layer next to the only video in a directory.
  func layerBeside(_ directory: URL) -> [Data?] {
    let assets = directory.appendingPathComponent("assets")
    let videos = ((try? fm.contentsOfDirectory(atPath: assets.path)) ?? []).filter { $0.hasSuffix(".mp4") }
    guard videos.count == 1 else { return [] }
    return assetVideoLayer(assets, (videos[0] as NSString).deletingPathExtension + ".png").all.map(data)
  }
  let nestedLayer = layerBeside(bugs)
  let transfers = FolderTransfers(directory: tree.root.appendingPathComponent("plans"))
  let done = try await transfers.move(nested, to: tree.topic, library: tree.library, folders: tree.store)
  await tree.tick()
  for _ in 1...2 { await tree.store.refresh(tree.c) }
  expect(
    done && nestedLayer.count == 2 && !nestedLayer.contains(nil) && layerBeside(bugs) == nestedLayer,
    "a transferred subfolder keeps the layer")
  for id in tree.order { tree.manifests[id]?["subfolder_id"] = nil }
  for _ in 1...2 { await tree.store.refresh(tree.c) }
  expect(
    layerBeside(URL(fileURLWithPath: nested.folder)) == nestedLayer && layerBeside(bugs).isEmpty,
    "and it goes with its note: \(tree.store.lastError ?? "")")
  tree.restore()
  report("PASS: the annotation layer stays with its video in a transferred subfolder and follows its note")

  // Launch recovery takes the layer along, without page data: the note may go to another folder.
  let left = root.appendingPathComponent("left")
  let held = try item(left.appendingPathComponent(UUID().uuidString), UUID().uuidString + ".png", annotated: true)
  var found = try VideoLayerFiles.read(poster: held)!
  found.annotations!.annotations[0].kind = .element
  found.annotations!.annotations[0].element = .init(key: nil, selector: "#save", name: "Save")
  try found.write(to: videoLayer(held))
  let unsaved = root.appendingPathComponent("unsaved")
  let app = AppDelegate()
  let recovered = app.recoverRecordings(from: left, into: unsaved) { _ in }
  let note = app.unsavedQuickSessions(in: unsaved).first
  let recoveredLayer = note.flatMap { layerFiles($0.root.appendingPathComponent($0.draft.images[0])) }
  expect(
    recovered == (1, 0, 0) && recoveredLayer?.overlay != nil
      && recoveredLayer?.annotations?.annotations.map(\.comment) == ["first"],
    "a recovered video has its layer: \(recovered)")
  expect(recoveredLayer?.annotations?.annotations.contains { $0.element != nil } == false, "without page data")
  expect(try fm.contentsOfDirectory(atPath: left.path).isEmpty, "and nothing is left behind")
  report("PASS: a video recovered on launch keeps its annotation layer without page data")

  // A new annotation that the poster does not show, saved together with a removed context: the key frames have it too.
  let hidden = folder("hidden")
  try item(shots, "h.png", annotated: true)
  try finishSession(Draft(images: ["h.png"], comment: "", title: "T", topic: hidden), root: shots, folders: [hidden])
  let hiddenWork = root.appendingPathComponent("hidden-work")
  try fm.createDirectory(at: hiddenWork, withIntermediateDirectories: true)
  var again = try workingDraft(from: previousSessions(for: hidden)[0], topic: hidden, root: hiddenWork)
  let hiddenPoster = hiddenWork.appendingPathComponent(again.images[0])
  let blue = try drawnLayer(size) {
    $0.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
    $0.fill(CGRect(x: 320, y: 0, width: 320, height: 200))
  }
  try commitVideoAnnotations(
    poster: hiddenPoster,
    prepared: prepareVideoAnnotations(
      poster: hiddenPoster, annotations: [mark(2, "second")], layer: VideoLayer(overlay: blue)))
  again.removedContexts = try [previousSessions(for: hidden)[0].images[0]]
  let frame = data(videoSidecars(hiddenPoster)[1].appendingPathComponent("1.png"))
  try finishSession(again, root: hiddenWork, folders: [hidden])
  let hiddenAssets = URL(fileURLWithPath: hidden.folder).appendingPathComponent("assets")
  let hiddenImage = try previousSessions(for: hidden)[0].images[0]
  expect(
    try VideoLayerFiles.read(assetVideoLayer(hiddenAssets, hiddenImage))?.annotations?.annotations.count == 2,
    "both annotations are saved")
  expect(
    frame != nil && data(assetVideoFiles(hiddenAssets, hiddenImage)[1].appendingPathComponent("1.png")) == frame,
    "the key frame has the new annotation")
  // Over the limit nothing is left out: the save is refused and the item stays.
  let full = try item(shots, "full.png", annotated: true)
  let fullLayer = videoLayer(full).all.map(data)
  let many = (2...501).map { mark($0, "") }
  expect(fails { try annotate(full, many) }, "501 annotations are refused")
  expect(videoLayer(full).all.map(data) == fullLayer, "and the saved ones stay")
  expect(!fails { try annotate(full, Array(many.dropLast())) }, "500 are saved")
  report("PASS: key frames get an annotation saved with a removed context; over 500 annotations are refused, not cut")

  // The user learns that the page data they removed is still on disk.
  let page = folder("page")
  try item(shots, "p.png", annotated: true)
  try finishSession(Draft(images: ["p.png"], comment: "", title: "T", topic: page), root: shots, folders: [page])
  let pageImage = try previousSessions(for: page)[0].images[0]
  let locked = assetVideoLayer(URL(fileURLWithPath: page.folder).appendingPathComponent("assets"), pageImage)
    .annotations
  let pageWork = root.appendingPathComponent("page-work")
  try fm.createDirectory(at: pageWork, withIntermediateDirectories: true)
  var without = try workingDraft(from: previousSessions(for: page)[0], topic: page, root: pageWork)
  without.removedContexts = [pageImage]
  try fm.setAttributes([.immutable: true], ofItemAtPath: locked.path)
  var messages: [String] = []
  let show = onPageDataLeft
  onPageDataLeft = { messages.append($0) }
  defer { onPageDataLeft = show }
  try finishSession(without, root: pageWork, folders: [page])
  try fm.setAttributes([.immutable: false], ofItemAtPath: locked.path)
  expect(messages.count == 1 && messages[0].contains(locked.lastPathComponent), "\(messages)")
  report("PASS: page data that could not be removed is reported with its file")

  // The player: VoiceOver reads the annotations where they are, and closing asks before it stops an export.
  let view = VideoLayerView(
    VideoLayer(
      overlay: picture,
      annotations: VideoAnnotations(
        video: .init(width: 640, height: 400, durationMs: small.durationMs),
        annotations: [
          mark(1, "Broken"),
          .init(number: nil, kind: .text, text: "Here", rect: [320, 200, 320, 200], visible: [[0, 1]]),
        ])))
  view.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
  let read = (view.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }
  expect(
    read.map { $0.accessibilityLabel() ?? "" }
      == [LF("annotations.video.annotationNumber", 1) + ", Broken", L("annotations.video.annotation") + ", Here"]
      && read.map { $0.accessibilityFrameInParentSpace() }
        == [NSRect(x: 0, y: 100, width: 160, height: 100), NSRect(x: 160, y: 0, width: 160, height: 100)],
    "VoiceOver: \(read.map { ($0.accessibilityLabel() ?? "", $0.accessibilityFrameInParentSpace()) })")
  // The sentence that the MP4 has no annotations; an older burned video has no layer at all (videoAnnotationTests).
  let none = VideoAnnotations(video: .init(width: 640, height: 400, durationMs: 1), annotations: [])
  expect(
    VideoLayer(overlay: picture).hasAnnotations && !VideoLayer(overlay: nil, annotations: none).hasAnnotations,
    "only a layer with annotations has the sentence")
  let dialog = AnnotatedVideoDialog()
  let running = AnnotatedVideoDialog.Export()
  var asked = 0
  dialog.export = running
  dialog.confirmStop = {
    asked += 1
    return asked == 2
  }
  dialog.cancel()
  expect(asked == 1 && !running.cancelled, "the export continues")
  dialog.cancel()
  expect(asked == 2 && running.cancelled, "the export stops after the answer")
  report("PASS: the video player reads annotations to VoiceOver and asks before closing stops an export")
}
