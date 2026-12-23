import AppKit
import BridgeWire
import CoreGraphics
import Darwin

struct Draft: Codable {
  var images: [String]
  var comment: String
  var title: String? = nil
  var topic: Topic? = nil
  var previous: PreviousSessionTarget? = nil
  var imageNotes: [String: String]? = nil
  // Session opened from the web only in a temporary folder (its cloud folder is not on this Mac): the base for filling in from
  // the server instead of the index of downloaded sessions. Saving uploads it to the cloud; nothing stays on the Mac after closing.
  var remote: RemoteBase? = nil
  // Texts of the pending cloud edit the draft came from; a new edit goes on top of them.
  var cloudBase: CloudLibrary.CloudEdit.Fields? = nil
  // Image → browser context file in the working folder (`<image>.context.json`, with `.har` next to it).
  var contexts: [String: String]? = nil
  // Names in assets/ of a reopened session whose context the user removed; deleted after saving.
  var removedContexts: [String]? = nil
  // Subfolder of a new session: ID (cloud) or relative path (local folder); nil = root.
  var subfolder: String? = nil
  // Image → source file in assets/ of the saved session; screenshots taken in the window are not in the map.
  var origins: [String: String]? = nil
  // Tags of a reopened session; written back to {tags}.
  var tags: [String]? = nil
  // ID of a new session given in advance (remote screenshots from the iPhone); without it a random one is made.
  var sessionID: String? = nil
  // Saved session that iPhone screenshots are waiting for; the window joins them with its current version only when it opens.
  var appendTo: String? = nil
  // Session in the Trash that this new one replaced for the iPhone screenshots; on opening it can be restored and merged.
  var replacing: String? = nil
  // Fingerprints of items from the iPhone's Photos; discarding the draft releases them so they can be sent again.
  var remoteKeys: [String]? = nil
  // File → fingerprint of the Photos item; a removed screenshot releases its item.
  var remoteFileKeys: [String: String]? = nil
  /// Screenshot origins; an older draft without the map derives them from the selected session's copied screenshots.
  var imageOrigins: [String: String] {
    if let origins { return origins }
    guard let previous else { return [:] }
    let assets = URL(fileURLWithPath: previous.path).deletingLastPathComponent().appendingPathComponent("assets")
    return previous.imported.mapValues { assets.appendingPathComponent($0).path }
  }
}
/// Fingerprint of the draft content (text, captions and screenshot bytes) to detect unsaved work.
func draftSignature(_ draft: Draft, root: URL) -> String {
  var parts = [draft.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", draft.comment]
  for image in draft.images {
    parts.append(draft.imageNotes?[image] ?? "")
    parts.append(fileHash(root.appendingPathComponent(image)) ?? image)
    if let hash = fileHash(annotationSidecar(root.appendingPathComponent(image))) { parts.append(hash) }
    if draft.contexts?[image] != nil { parts.append("context") }
    if let hash = fileHash(videoSidecars(root.appendingPathComponent(image))[0]) { parts.append(hash) }
    // The switch of the rings changes nothing else.
    if let hash = fileHash(videoLayer(root.appendingPathComponent(image)).annotations) { parts.append(hash) }
  }
  if let removed = draft.removedContexts, !removed.isEmpty { parts.append(removed.sorted().joined(separator: "/")) }
  return sessionFingerprint(Data(parts.joined(separator: "\u{0}").utf8))
}
let recoveryRoot = draftRoot.deletingLastPathComponent().appendingPathComponent("Draft Recovery", isDirectory: true)
/// Text from the server must not create an image or a session separator in Markdown.
/// The escaping is reversible: exactly one backslash is added before `[` after `!` and before `---` on its own line.
func escapeServerMarkdown(_ text: String) -> String {
  text.replacingOccurrences(of: "!(\\\\*)\\[", with: "!$1\\\\[", options: .regularExpression)
    .replacingOccurrences(of: "(?m)^(\\\\*)(---[ \\t]*)$", with: "$1\\\\$2", options: .regularExpression)
}
func unescapeServerMarkdown(_ text: String) -> String {
  text.replacingOccurrences(of: "!(\\\\*)\\\\\\[", with: "!$1[", options: .regularExpression)
    .replacingOccurrences(of: "(?m)^(\\\\*)\\\\(---[ \\t]*)$", with: "$1$2", options: .regularExpression)
}
private func oneLine(_ text: String) -> String {
  text.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ").replacingOccurrences(
    of: "\r", with: " ")
}
/// A commenter's name from the server is always one line and inserts no image (the session author goes through `titleWithoutLinks`).
func serverTitle(_ title: String) -> String { escapeServerMarkdown(oneLine(title)) }
/// Session and issue title without links and images (IN-2, same as the web's `titleWithoutLinks`): `\ [ ]` are escaped right from the input,
/// so the rendered title is the original text, backslashes included. Other Markdown (emphasis, autolinks) stays.
func titleWithoutLinks(_ title: String) -> String {
  oneLine(title).replacingOccurrences(of: "[\\\\\\[\\]]", with: "\\\\$0", options: .regularExpression)
    .replacingOccurrences(of: "(?m)^(\\\\*)(---[ \\t]*)$", with: "$1\\\\$2", options: .regularExpression)
}
/// Title read back from Markdown. Handles the `titleWithoutLinks` form and older files where only `![` and `---` were escaped.
func unescapeTitle(_ text: String) -> String {
  text.replacingOccurrences(of: "(?m)^(\\\\*)\\\\(---[ \\t]*)$", with: "$1$2", options: .regularExpression)
    .replacingOccurrences(of: "\\\\([\\\\\\[\\]])", with: "$1", options: .regularExpression)
}
let fm = FileManager.default
// App data is in the environment folder (Screenshot Note, … (Staging), … (Local)); other paths derive from it.
let draftRoot = AppEnvironment.current.supportDirectory.appendingPathComponent("Draft", isDirectory: true)
// Default folders have the environment in their name, so staging and local builds do not write to the production one (or sync it elsewhere).
private let environmentSuffix = AppEnvironment.current.label.map { " (\($0))" } ?? ""
var destination: URL {
  URL(
    fileURLWithPath: UserDefaults.standard.string(forKey: "destination")
      ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Documents/ScreenshotNote\(environmentSuffix)/Default")
      .path, isDirectory: true)
}
/// Former default folder; installs that already use it keep it.
let legacyDestination = fm.homeDirectoryForCurrentUser.appendingPathComponent(
  "Pictures/Screenshot Note\(environmentSuffix)", isDirectory: true)
/// An existing install without a saved path and folders stays with the old default folder if it exists on disk.
func pinLegacyDestination(_ defaults: UserDefaults = .standard, legacy: URL = legacyDestination) {
  // An empty folder list (everything moved to the cloud) counts as none; the default folder then still comes from destination.
  let topics = defaults.data(forKey: "topics").flatMap { try? JSONDecoder().decode([Topic].self, from: $0) }
  guard defaults.object(forKey: "destination") == nil,
    defaults.data(forKey: "topics") == nil || topics?.isEmpty == true, fm.fileExists(atPath: legacy.path)
  else { return }
  defaults.set(legacy.path, forKey: "destination")
}
func readDraft(_ root: URL) throws -> Draft {
  let file = root.appendingPathComponent("draft.json")
  guard fm.fileExists(atPath: file.path) else { return Draft(images: [], comment: "") }
  var draft = try JSONDecoder().decode(Draft.self, from: Data(contentsOf: file))
  // A context without an image or without a file is dropped; the screenshot stays.
  draft.contexts = draft.contexts?.filter {
    draft.images.contains($0.key) && $0.value == $0.key + ".context.json"
      && fm.fileExists(atPath: root.appendingPathComponent($0.value).path)
  }
  draft.removedContexts = draft.removedContexts?.filter { !$0.isEmpty && !$0.contains("/") && $0.hasSuffix(".png") }
  guard draft.images.allSatisfy({ !$0.contains("/") && fm.fileExists(atPath: root.appendingPathComponent($0).path) })
  else {
    throw NSError(
      domain: "ScreenshotNote", code: 1,
      userInfo: [NSLocalizedDescriptionKey: L("notes.someScreenshotsDraftMissing")])
  }
  return draft
}
func stage(_ draft: Draft, root: URL) throws {
  try JSONEncoder().encode(draft).write(to: root.appendingPathComponent("draft.json"), options: .atomic)
}
func filenameFromTitle(_ title: String?) -> String? {
  guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
  let plain = title.folding(options: .diacriticInsensitive, locale: Locale(identifier: "cs_CZ"))
  let forbidden = CharacterSet(charactersIn: "/\\:?*\"<>|[]#^").union(.controlCharacters)
  var safe = plain.unicodeScalars.map { forbidden.contains($0) ? "_" : String($0) }.joined().trimmingCharacters(
    in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
  while safe.utf8.count > 180 { safe.removeLast() }
  return safe.isEmpty ? nil : safe
}
/// `keepsText`: the text in the contexts was read from exactly these images (a queued job), it is not read again.
func finish(
  _ draft: Draft, root: URL, dest: URL, combinedFile: String? = nil, previous: PreviousSessionTarget? = nil,
  keepsText: Bool = false
) throws {
  try requireFinishedVideoSaves(draft, root: root)
  guard !draft.images.isEmpty else {
    throw NSError(
      domain: "ScreenshotNote", code: 2,
      userInfo: [NSLocalizedDescriptionKey: L("notes.addLeastOneScreenshot")])
  }
  if let file = combinedFile, URL(fileURLWithPath: file).lastPathComponent != file {
    throw NSError(
      domain: "ScreenshotNote", code: 3,
      userInfo: [NSLocalizedDescriptionKey: L("notes.invalidSharedMarkdownFilename")])
  }
  if let previous = previous { _ = try checkedPreviousFile(previous) }
  let assets = dest.appendingPathComponent("assets", isDirectory: true)
  try fm.createDirectory(at: assets, withIntermediateDirectories: true)
  // Flat folder: "YYYY-MM-DD Title.md" in the root and images "YYYY-MM-DD Title-N.png" in a shared assets/.
  let readable = readableSessionName(draft.title ?? "", created: Date(), fallback: DefaultTitle.resolve(draft.topic))
  let markdown =
    previous.map { URL(fileURLWithPath: $0.path) } ?? combinedFile.map { dest.appendingPathComponent($0) }
    ?? dest.appendingPathComponent(
      uniqueName(readable) { fm.fileExists(atPath: dest.appendingPathComponent($0 + ".md").path) } + ".md")
  let name = combinedFile == nil ? markdown.deletingPathExtension().lastPathComponent : readable
  var copied: [URL] = []
  var imageNames: [String] = []
  // Context removed from a reused image; deleted from assets/ only after the Markdown is written.
  var removedContext: [String: [URL]] = [:]
  // Its annotation layer without page data, written over the old one then too.
  var cleanedLayers: [String: VideoLayerFiles] = [:]
  let importedOriginals = Set(previous?.imported.values.map { $0 } ?? [])
  for original in draft.removedContexts ?? [] where importedOriginals.contains(original) && !original.contains("/") {
    // The element sidecar goes with the context it was removed with.
    let stale = (assetContextFiles(assets, original) + [assetElementsFile(assets, original)]).filter {
      fm.fileExists(atPath: $0.path)
    }
    if !stale.isEmpty { removedContext[original] = stale }
  }
  do {
    // Browser context goes only to local folders; for cloud folders it is dropped (the upload comes later).
    let policy = draft.topic?.effectiveContextPolicy
    let keepContext = policy != nil
    let textDeadline = DispatchTime.now() + ImageText.saveWait
    func copyContext(_ image: String, as filename: String) throws {
      guard let policy, draft.contexts?[image] != nil else { return }
      let sources = contextSidecars(root.appendingPathComponent(image))
      let targets = assetContextFiles(assets, filename)
      // Without this folder's own redaction only the Mac part of a recording goes, like the upload. What a saved note already
      // has in this folder stays.
      let covered = previous?.imported[image] != nil || contextRedactionCovers(sources[0], policy: policy)
      if fm.fileExists(atPath: sources[0].path), !fm.fileExists(atPath: targets[0].path) {
        // The text is read from the exported image; a video has none.
        let video = fm.fileExists(atPath: videoSidecars(root.appendingPathComponent(image))[0].path)
        let raw = try Data(contentsOf: sources[0])
        let stored = (covered ? raw : video ? macOnlyContext(raw) : nil).flatMap {
          withoutHiddenElementText($0, annotations: annotationSidecar(root.appendingPathComponent(image)))
        }
        let context = try stored.flatMap { data in
          try outgoingContext(data, policy: policy) { text in
            if keepsText { return text }
            return video
              ? nil
              : ImageText.shared.text(
                of: try Data(contentsOf: assets.appendingPathComponent(filename)), by: textDeadline)
          }
        }
        if let context {
          guard fm.createFile(atPath: targets[0].path, contents: context, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: targets[0].path])
          }
          copied.append(targets[0])
          // Captured for another folder it is trimmed by this one's policy, like the upload.
          if !restrictContextFile(targets[0], har: false, policy: policy) { try fm.removeItem(at: targets[0]) }
        }
      }
      if covered, fm.fileExists(atPath: sources[1].path), !fm.fileExists(atPath: targets[1].path) {
        try fm.copyItem(at: sources[1], to: targets[1])
        copied.append(targets[1])
        if !restrictContextFile(targets[1], har: true, policy: policy) { try fm.removeItem(at: targets[1]) }
      }
      adjustContextCapture(
        targets[0], annotations: annotationSidecar(root.appendingPathComponent(image)))
    }
    // Video always goes (it is not browser context): `<name>.mp4` and `<name>.frames/` next to the poster.
    func copyVideo(_ image: String, as filename: String) throws {
      let sources = videoSidecars(root.appendingPathComponent(image))
      let targets = assetVideoFiles(assets, filename)
      if fm.fileExists(atPath: sources[0].path) && !fm.fileExists(atPath: targets[0].path) {
        try fm.copyItem(at: sources[0], to: targets[0])
        copied.append(targets[0])
      }
      let clicks = assetClicksFile(assets, filename)
      if try copyVideoClicks(videoClicksFile(root.appendingPathComponent(image)), to: clicks) { copied.append(clicks) }
      guard fm.fileExists(atPath: sources[1].path), !fm.fileExists(atPath: targets[1].path) else { return }
      copied.append(targets[1])
      try copyVideoFrames(sources[1], to: targets[1])
    }
    // The annotation layer without the page data the policy keeps back.
    func outgoingLayer(_ image: String, track: Bool) throws -> VideoLayerFiles? {
      let poster = root.appendingPathComponent(image)
      return try VideoLayerFiles.read(poster: poster)?.outgoing(
        poster, policy: draft.topic?.effectiveContextPolicy, track: track)
    }
    func copyLayer(_ image: String, as filename: String) throws {
      let targets = assetVideoLayer(assets, filename)
      // The element positions were copied before it.
      let track = fm.fileExists(atPath: assetElementsFile(assets, filename).path)
      guard !targets.all.contains(where: { fm.fileExists(atPath: $0.path) }),
        let layer = try outgoingLayer(image, track: track)
      else { return }
      copied += targets.all
      try layer.write(to: targets)
    }
    // Element positions carry selectors and page texts: the same rule as the upload (`outgoingElements`).
    func copyElements(_ image: String, as filename: String) throws {
      let target = assetElementsFile(assets, filename)
      guard !fm.fileExists(atPath: target.path),
        let side = outgoingElements(
          root.appendingPathComponent(image), policy: policy)
      else { return }
      // Readable only by the owner from the start, like the sidecar next to the recording.
      guard fm.createFile(atPath: target.path, contents: side, attributes: [.posixPermissions: 0o600]) else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path])
      }
      copied.append(target)
    }
    for (index, image) in draft.images.enumerated() {
      if let originalName = previous?.imported[image], !originalName.contains("/"),
        let old = try? Data(contentsOf: assets.appendingPathComponent(originalName)),
        old == (try? Data(contentsOf: root.appendingPathComponent(image))),
        // An annotation that the poster does not show changes only the layer and the key frames; under a new name both go.
        // What only the removed context changed in the layer is written below.
        try !videoLayerChanged(
          root.appendingPathComponent(image), from: assetVideoLayer(assets, originalName),
          contextRemoved: draft.removedContexts?.contains(originalName) == true)
      {
        try copyContext(image, as: originalName)
        try copyVideo(image, as: originalName)
        try copyElements(image, as: originalName)
        if draft.removedContexts?.contains(originalName) == true {
          cleanedLayers[originalName] = try outgoingLayer(
            image,
            track: hasOutgoingElements(
              root.appendingPathComponent(image), policy: draft.topic?.effectiveContextPolicy))
        }
        imageNames.append(originalName)
        continue
      }
      // The name must be free for the image and every file that travels with it.
      let base = uniqueName(name + "-\(index+1)") { assetStemTaken(assets, $0) }
      let target = assets.appendingPathComponent(base + ".png")
      let filename = target.lastPathComponent
      try fm.copyItem(at: root.appendingPathComponent(image), to: target)
      copied.append(target)
      try copyContext(image, as: filename)
      try copyVideo(image, as: filename)
      try copyElements(image, as: filename)
      try copyLayer(image, as: filename)
      imageNames.append(filename)
    }
    // Element annotations are written under the image caption and stay in it for re-rendering.
    // Without context (removed or turned off by the policy) only numbers and descriptions go out, not page data.
    let captions = draft.images.map {
      captionWithElements(
        draft.imageNotes?[$0] ?? "", image: root.appendingPathComponent($0),
        pageData: draft.topic?.effectiveContextPolicy?.includeElements == true && draft.contexts?[$0] != nil,
        names: draft.topic?.effectiveContextPolicy?.includeElementText == true)
    }
    let rendered = screenshotsWithContext(
      imageNames, captions, assets: assets, without: Set(removedContext.keys), imageTemplate: draft.topic?.imageTemplate
    )
    let title =
      (draft.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
      ? draft.title!.replacingOccurrences(of: "\n", with: " ") : DefaultTitle.resolve(draft.topic)
    let template = draft.topic?.markdownTemplate ?? defaultMarkdownTemplate
    // Replace placeholders in a single pass so user content containing tokens stays literal.
    let tags = sortedTags(draft.tags ?? [])
    let body = renderSessionTemplate(
      template, title: title, screenshots: rendered.screenshots, text: draft.comment, context: rendered.context,
      tags: tags)
    var notes: [String: String] = [:]
    for (filename, caption) in zip(imageNames, captions) { notes[filename] = caption }
    // Markdown carries no hidden markers; the index and xattr hold the identity.
    let content = body
    let index = SessionIndex.shared
    let length = (content as NSString).length
    var hashes: [String: String] = [:]
    for name in imageNames {
      hashes["assets/" + name] = fileHash(assets.appendingPathComponent(name))
      if removedContext[name] != nil { continue }
      for (file, suffix) in zip(assetContextFiles(assets, name), [".context.json", ".har"]) {
        if let hash = fileHash(file) { hashes["assets/" + (name as NSString).deletingPathExtension + suffix] = hash }
      }
      if let hash = fileHash(assetVideoFiles(assets, name)[0]) {
        hashes["assets/" + (name as NSString).deletingPathExtension + ".mp4"] = hash
      }
    }
    var record = SessionRecord(
      id: previous?.session ?? draft.sessionID ?? UUID().uuidString, file: SessionIndex.key(markdown), start: 0,
      length: length, hash: sessionFingerprint(Data(content.utf8)), heading: firstLine(content), title: title,
      comment: draft.comment, template: template, images: imageNames, notes: notes, combined: false, footer: "",
      files: hashes, seen: 0)
    record.imageTemplate = draft.topic?.imageTemplate
    record.tags = tags.isEmpty ? nil : tags
    if let previous = previous {
      let original = try checkedPreviousFile(previous)
      let updated = (original as NSString).replacingCharacters(
        in: NSRange(location: previous.start, length: previous.length), with: content)
      try Data(updated.utf8).write(to: markdown, options: .atomic)
      let old = index.records(file: markdown).first { $0.id == record.id }
      record.start = previous.start
      record.footer = old?.footer ?? ""
      record.combined = old?.combined ?? !(previous.start == 0 && previous.length == (original as NSString).length)
      index.batch {
        if let old { index.remove(old) }
        index.shift(file: markdown, after: previous.start, by: length - previous.length)
        index.put(record)
      }
      if record.combined { tagCombinedFile(markdown) } else { writeSessionTag(markdown, record.id) }
    } else if combinedFile != nil {
      let folderText = combinedFolderText(draft.topic)
      let (header, footer) = combinedTemplateParts(
        draft.topic?.combinedTemplate ?? defaultCombinedTemplate, folderName: folderText.0,
        folderDescription: folderText.1)
      var data: Data
      var head: Data
      record.combined = true
      if fm.fileExists(atPath: markdown.path) {
        data = try boundedData(markdown, max: markdownReadLimit)
        let tail = Data(footer.utf8)
        // A new session goes before the template footer if the file still ends with it.
        if !tail.isEmpty, data.count >= tail.count, data.suffix(tail.count) == tail {
          head = Data(data.prefix(data.count - tail.count))
          if !head.isEmpty { head.append(Data("\n\n---\n\n".utf8)) }
          data = head + Data(content.utf8) + tail
          record.footer = footer
        } else {
          head = data
          if !head.isEmpty { head.append(Data("\n\n---\n\n".utf8)) }
          data = head + Data(content.utf8)
        }
      } else {
        head = Data(header.utf8)
        data = Data((header + content + footer).utf8)
        record.footer = footer
      }
      record.start = (String(decoding: head, as: UTF8.self) as NSString).length
      try data.write(to: markdown, options: .atomic)
      index.put(record)
      tagCombinedFile(markdown)
    } else {
      try Data(content.utf8).write(to: markdown, options: .withoutOverwriting)
      index.put(record)
      writeSessionTag(markdown, record.id)
    }
  } catch {
    for file in copied { try? fm.removeItem(at: file) }
    throw error
  }
  // Files that still have the page data the user removed.
  var left: [URL] = []
  for original in draft.removedContexts ?? [] where importedOriginals.contains(original) && !original.contains("/") {
    let layer = assetVideoLayer(assets, original)
    let clean = bestEffort("video layer without page data") {
      if let cleaned = cleanedLayers[original] {
        try cleaned.write(to: layer)
      } else if fm.fileExists(atPath: layer.annotations.path) {
        // The item went out under a new name; the old JSON still has the selectors.
        try fm.removeItem(at: layer.annotations)
      }
    }
    if !clean { left.append(layer.annotations) }
  }
  for file in removedContext.values.joined()
  where !bestEffort("removed browser context", { try fm.removeItem(at: file) }) {
    left.append(file)
  }
  clearDraft(draft, root: root)
  if !left.isEmpty {
    onPageDataLeft(LF("notes.pageDataLeft", left.map(\.path).sorted().joined(separator: "\n")))
  }
}
/// The session is saved, only the page data the user removed is still on disk and the user has to delete it.
var onPageDataLeft: (String) -> Void = { message in DispatchQueue.main.async { showError(message) } }

/// The annotations of a video of a saved cloud session changed. The poster may not show it (an element that is not visible
/// at the start), so the image alone looks unchanged.
func videoLayerChanged(_ draft: Draft, _ image: String, root: URL) -> Bool {
  let poster = root.appendingPathComponent(image)
  let layer = videoLayer(poster)
  // Neither a layer nor an edit: the folder may have got the original with its layer after opening.
  guard let origin = draft.imageOrigins[image].map({ URL(fileURLWithPath: $0) }), fm.fileExists(atPath: origin.path),
    fm.fileExists(atPath: videoSidecars(poster)[0].path),
    (layer.all + [annotationSidecar(poster), videoClicksFile(poster)]).contains(where: {
      fm.fileExists(atPath: $0.path)
    })
  else { return false }
  return !layer.same(as: assetVideoLayer(origin.deletingLastPathComponent(), origin.lastPathComponent))
}
/// The user changed the annotations, not only the rings of clicks or by removing the page context.
func hasNewVideoAnnotations(_ draft: Draft, _ image: String, root: URL) throws -> Bool {
  guard videoLayerChanged(draft, image, root: root), let path = draft.imageOrigins[image] else { return false }
  let origin = URL(fileURLWithPath: path)
  return try videoLayerChanged(
    root.appendingPathComponent(image),
    from: assetVideoLayer(origin.deletingLastPathComponent(), origin.lastPathComponent),
    contextRemoved: draft.removedContexts?.contains(origin.lastPathComponent) == true, rings: false)
}
/// Whether the layer of `poster` differs from the saved one by more than what removing the context did to it.
/// `rings`: whether shown clicks count.
private func videoLayerChanged(
  _ poster: URL, from saved: VideoLayerURLs, contextRemoved: Bool, rings: Bool = true
) throws -> Bool {
  let layer = videoLayer(poster)
  if layer.same(as: saved) { return false }
  if rings, !contextRemoved { return true }
  func content(_ files: VideoLayerURLs) throws -> VideoLayerFiles {
    let content = try VideoLayerFiles.read(files) ?? VideoLayerFiles()
    return rings ? content : content.withoutClicks
  }
  let (now, before) = (try content(layer), try content(saved))
  guard contextRemoved else { return now != before }
  return try now.annotations != before.outgoing(poster, pageData: false, names: false, track: false).annotations
}

func clearDraft(_ draft: Draft, root: URL) {
  // Remove the manifest first: a later cleanup error must not cause duplicate output.
  try? fm.removeItem(at: root.appendingPathComponent("draft.json"))
  for image in draft.images { removeAnnotatedImage(root.appendingPathComponent(image)) }
}

func finishSession(_ draft: Draft, root: URL, folders: [Topic]? = nil) throws {
  var draft = draft
  // Context by the folder's current settings, not by the copy in the draft.
  if let saved = draft.topic {
    draft.topic?.contextPolicy =
      saved.currentContextPolicy(in: folders ?? Topics.all)
      ?? {
        var off = ContextPolicy()
        off.enabled = false
        return off
      }()
  }
  let topic = draft.topic ?? Topics.defaultTopic
  // A nesting saved earlier does not block the screenshot; a new nesting is refused when configuring the folder.
  try Topics.validateDestination(
    topic,
    folder: draft.previous.map { URL(fileURLWithPath: $0.path).deletingLastPathComponent() } ?? topic.destination,
    nested: true)
  // A new session of a local folder goes to the chosen subfolder; an addition stays in its own file.
  let folder =
    try draft.previous.map { URL(fileURLWithPath: $0.path).deletingLastPathComponent() }
    ?? localSubfolderDirectory(topic, draft.subfolder)
  try finish(
    draft, root: root, dest: folder, combinedFile: topic.combined ? topic.combinedFile : nil, previous: draft.previous)
}

let defaultMarkdownTemplate =
  "# {title}\n\nTags: {tags}\n\n# Screenshots\n\n{screenshots}\n\n# Description\n\n{text}\n\n{comments}\n"
// Built-in template before tags; rendered like the current one.
let previousDefaultMarkdownTemplate =
  "# {title}\n\n# Screenshots\n\n{screenshots}\n\n# Description\n\n{text}\n\n{comments}\n"
// Former built-in template; saved templates are not changed.
let legacyDefaultMarkdownTemplate = "# {title}\n\n# Screenshots\n\n{screenshots}\n\n# Description\n\n{text}\n"
/// `{author}` is the cloud session author's name, otherwise empty; built-in templates do not have it.
/// `{context}` is the browser context summary for the session; built-in templates do not have it.
/// `{issues}` are the cloud session's links, empty locally.
/// `{tags}` are the sorted tags; without tags the whole template line disappears.
func renderSessionTemplate(
  _ template: String, title: String, screenshots: String, text: String, comments: String = "", author: String = "",
  context: String = "", issues: String = "", tags: [String] = []
) -> String {
  let template =
    tags.isEmpty ? templateWithoutTags(effectiveSessionTemplate(template)) : effectiveSessionTemplate(template)
  let values = [
    "{title}": title, "{screenshots}": screenshots, "{text}": text, "{comments}": comments, "{author}": author,
    "{context}": context, "{issues}": issues, "{tags}": tagsMarkdown(tags),
  ]
  var output = fillPlaceholders(template, values)
  // Without comments no empty lines stay at the end.
  if template.contains("{comments}") && comments.isEmpty {
    while let last = output.last, last.isWhitespace { output.removeLast() }
  }
  return output.hasSuffix("\n") ? output : output + "\n"
}
func fillPlaceholders(_ template: String, _ values: [String: String]) -> String {
  let expression = try! NSRegularExpression(
    pattern: values.keys.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|"))
  let source = template as NSString
  var output = template
  for match in expression.matches(in: template, range: NSRange(location: 0, length: source.length)).reversed() {
    output = (output as NSString).replacingCharacters(
      in: match.range, with: values[source.substring(with: match.range)]!)
  }
  return output
}
/// Header and footer of the combined file from the template with {sessions}.
func combinedTemplateParts(_ template: String, folderName: String, folderDescription: String) -> (String, String) {
  let pieces = template.components(separatedBy: "{sessions}")
  guard pieces.count == 2 else { return ("", "") }
  let values = ["{folderName}": folderName, "{folderDescription}": folderDescription]
  var header = fillPlaceholders(pieces[0], values)
  while header.contains("\n\n\n") { header = header.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
  return (header, fillPlaceholders(pieces[1], values))
}
/// The cloud folder's name and description are data from the server; local folders stay unchanged.
func combinedFolderText(_ topic: Topic?) -> (String, String) {
  guard let topic else { return ("", "") }
  return topic.cloudFolderID == nil
    ? (topic.name, topic.detail) : (serverTitle(topic.name), escapeServerMarkdown(topic.detail))
}
func validCombinedTemplate(_ template: String) -> Bool {
  template.components(separatedBy: "{sessions}").count == 2 && template.count <= 20000 && !template.contains("\0")
}

/// State of a cloud session when downloaded to a temporary folder: screenshot fingerprints, texts and revision from the server, the right to add to it.
struct RemoteBase: Codable, Equatable {
  var title: String
  var shas: [String]
  var original: CloudLibrary.CloudEdit.Fields
  var revision: String?
  var mayChange: Bool
}
