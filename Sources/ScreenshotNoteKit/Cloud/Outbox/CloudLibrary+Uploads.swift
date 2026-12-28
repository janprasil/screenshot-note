import CryptoKit
import Foundation

private struct UploadStatus: Decodable {
  let session_id: UUID
  let state: String
  let manifest_digest: String
  let confirmed_indices: [Int]
}
/// Trims an attachment by the folder policy (rewrites the JSON in place); false = skip the attachment.
func restrictContextFile(_ url: URL, har: Bool, policy: ContextPolicy) -> Bool {
  guard let data = try? Data(contentsOf: url), let output = restrictedContext(data, har: har, policy: policy) else {
    return false
  }
  return output == data || (try? output.write(to: url, options: .atomic)) != nil
}
/// The same for data; nil = nothing of it may go out.
func restrictedContext(_ data: Data, har: Bool, policy: ContextPolicy) -> Data? {
  if har && !policy.includeNetwork { return nil }
  guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
  // Rewritten only on a real change, otherwise the bytes and hash stay.
  var changed = false
  if har {
    guard !policy.includeBodies, var log = object["log"] as? [String: Any],
      let entries = log["entries"] as? [[String: Any]]
    else { return data }
    log["entries"] = entries.map { entry -> [String: Any] in
      var entry = entry
      if var request = entry["request"] as? [String: Any], request.removeValue(forKey: "postData") != nil {
        request["bodySize"] = 0
        entry["request"] = request
        changed = true
      }
      if var response = entry["response"] as? [String: Any], var content = response["content"] as? [String: Any],
        content.removeValue(forKey: "text") != nil
      {
        content["size"] = 0
        response["content"] = content
        entry["response"] = response
        changed = true
      }
      return entry
    }
    object["log"] = log
  } else {
    // The bundle has everything the global setting collects; the file says only what this folder alone would have got.
    func set(_ part: String, _ values: [String: Any]) {
      guard var current = object[part] as? [String: Any] else { return }
      for (key, value) in values where current[key].map({ !($0 as AnyObject).isEqual(value) }) == true {
        current[key] = value
        changed = true
      }
      object[part] = current
    }
    /// The same counts of every page of a video.
    func setPages(_ values: [String: Int]) {
      guard var pages = object["pages"] as? [[String: Any]] else { return }
      for index in pages.indices {
        guard var summary = pages[index]["summary"] as? [String: Any] else { continue }
        for (key, value) in values where (summary[key] as? NSNumber).map({ $0.intValue != value }) == true {
          summary[key] = value
          changed = true
        }
        pages[index]["summary"] = summary
      }
      object["pages"] = pages
    }
    let used = object["policy"] as? [String: Any] ?? [:]
    set("policy", policy.protocolJSON.filter { $0.value as? Bool == false && used[$0.key] as? Bool == true })
    if !policy.includeConsole {
      if (object["console"] as? [Any])?.isEmpty == false {
        object["console"] = []
        changed = true
      }
      set("summary", ["consoleErrors": 0, "consoleWarnings": 0, "uncaughtErrors": 0])
      setPages(["consoleErrors": 0, "consoleWarnings": 0, "uncaughtErrors": 0])
      set("trimmed", ["console": 0])
    }
    if !policy.includeNetwork {
      set("summary", ["failedRequests": [Any](), "requestCount": 0])
      setPages(["failedCount": 0, "requestCount": 0])
      set("trimmed", ["network": 0])
    }
    if !policy.includeNetwork || !policy.includeBodies { set("trimmed", ["bodies": false, "largeBodies": 0]) }
    if !policy.includeElements {
      set("trimmed", ["elements": 0])
      // The place of the browser window on the display is there only for the elements.
      for key in ["capture", "elementsOutsideCapture"] where object.removeValue(forKey: key) != nil { changed = true }
    }
    if !policy.includeElements, (object["elements"] as? [Any])?.isEmpty == false {
      object["elements"] = []
      changed = true
    } else if policy.includeElements, !policy.includeElementText, let elements = object["elements"] as? [[String: Any]],
      elements.contains(where: { $0["name"] != nil || $0["text"] != nil })
    {
      object["elements"] = elements.map {
        var e = $0
        e.removeValue(forKey: "name")
        e.removeValue(forKey: "text")
        return e
      }
      changed = true
    }
  }
  // Sorted: trimmed again for another attempt it has the same hash.
  return changed ? try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys) : data
}
/// The context of an image in a draft (`raw`) as the folder of the note gets it; the export, the upload and the badge in the
/// note window share it. Without all the redaction (not `covered`) only the Mac part of a recording is left.
/// `restrictedContext` then trims the browser part.
func draftContext(
  _ raw: Data, image: URL, policy: ContextPolicy, covered: Bool, text: (_ video: Bool, Any?) throws -> Any?
) rethrows -> Data? {
  let video = fm.fileExists(atPath: videoSidecars(image)[0].path)
  guard let part = covered ? raw : video ? macOnlyContext(raw) : nil,
    let shown = withoutHiddenElementText(part, annotations: annotationSidecar(image))
  else { return nil }
  return try outgoingContext(shown, policy: policy) { try text(video, $0) }
}
/// The custom headers and query parameters to hide must already be in the policy the extension captured the context with.
func contextRedactionCovers(_ bundle: URL, policy: ContextPolicy) -> Bool {
  let wanted = { (names: [String]) in Set(names.map { $0.lowercased() }) }
  if policy.redactHeaders.isEmpty && policy.redactQueryParams.isEmpty { return true }
  guard let data = try? boundedData(bundle, max: maxContextBytes),
    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  else { return false }
  // Without a browser bundle there are no headers or parameters to hide.
  if isMacOnlyContext(object) { return true }
  guard let used = object["policy"] as? [String: Any] else { return false }
  let headers = wanted(used["redactHeaders"] as? [String] ?? [])
  let params = wanted(used["redactQueryParams"] as? [String] ?? [])
  return wanted(policy.redactHeaders).isSubset(of: headers) && wanted(policy.redactQueryParams).isSubset(of: params)
}
/// Element positions without element texts (folder policy `includeElementText` off): no `name` and no `text`, like
/// `restrictContextFile`; unreadable JSON = nil.
func elementsWithoutText(_ data: Data) -> Data? {
  guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
    let elements = object["elements"] as? [String: [String: Any]]
  else { return nil }
  object["elements"] = elements.mapValues { $0.filter { $0.key != "name" && $0.key != "text" } }
  // Sorted: always the same file, so the job knows its own.
  return try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
}
/// The element sidecar of a video as it leaves the draft (export and upload alike): whole while the folder policy includes
/// page elements, without element texts when they are off. Otherwise only the positions its annotations are bound to.
/// It does not depend on the page context; removing the context deletes it.
func outgoingElements(_ poster: URL, policy: ContextPolicy?) -> Data? {
  outgoingElements(
    poster, pageData: policy?.includeElements == true, names: policy?.includeElementText == true)
}
func outgoingElements(_ poster: URL, pageData: Bool, names: Bool) -> Data? {
  guard let raw = try? boundedData(videoElementsSidecar(poster), max: .max) else { return nil }
  if pageData { return names ? raw : elementsWithoutText(raw) }
  // An unreadable layer stops the save on its own.
  let annotations = (try? VideoLayerFiles.read(poster: poster))?.annotations?.annotations ?? []
  return elementPositions(raw, of: Set(annotations.compactMap { $0.element?.key }))
}
/// Whether `outgoingElements` has something to send; whole positions are not read for it.
func hasOutgoingElements(_ poster: URL, policy: ContextPolicy?) -> Bool {
  guard fm.fileExists(atPath: videoElementsSidecar(poster).path) else { return false }
  return policy?.includeElements == true || outgoingElements(poster, policy: policy) != nil
}
/// Selectors, and with `texts` also element names and texts, are sent only while the target folder still allows them.
func cloudElementsAllowed(folder: UUID?, texts: Bool = false) -> Bool {
  guard let folder else { return true }
  let policy = CloudContextPolicies.effective(folder)
  return policy.enabled && policy.includeElements && (!texts || policy.includeElementText)
}
/// Whether the folder still allows everything an `elements` or `annotations` file tells about page elements.
private func pageDataAllowed(_ file: URL, kind: String, folder: UUID?) -> Bool {
  if cloudElementsAllowed(folder: folder, texts: true) { return true }
  let selectors = cloudElementsAllowed(folder: folder)
  guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return false }
  if kind == "annotations" {
    guard let file = try? VideoAnnotations(data: data) else { return false }
    return file.annotations.compactMap(\.element).allSatisfy { $0.name == nil && (selectors || $0.selector == nil) }
  }
  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  guard let elements = object?["elements"] as? [String: [String: Any]] else { return false }
  return elements.values.allSatisfy { selectors ? $0["name"] == nil && $0["text"] == nil : $0.isEmpty }
}
/// Whether an `annotations` file binds one by the key alone, which an older web does not know.
private func hasBareKey(_ data: Data) -> Bool {
  (try? VideoAnnotations(data: data))?.annotations.contains { $0.element != nil && $0.element?.selector == nil } == true
}
/// Checked again by the current folder policy before sending; the user may have turned context off or added redaction meanwhile.
func cloudAttachmentAllowed(_ directory: URL, index: Int, folder: UUID?) -> Bool {
  guard let folder else { return true }
  let policy = CloudContextPolicies.effective(folder)
  let context = directory.appendingPathComponent("\(index).context.json")
  return policy.enabled && contextRedactionCovers(context, policy: policy)
}
/// Cloud attachment of an item: context (`.context.json`, `.har`), video (`.mp4`), its element positions (`.elements.json`),
/// annotation layer (`.overlay.png`, `.video-annotations.json`) or key frame (`.frame-N.png`), file `<index>.<extension>` in the job folder.
struct CloudAttachment: Codable, Equatable {
  static let limit = 16 * 1024 * 1024, frameLimit = 4 * 1024 * 1024
  let index: Int
  let kind: String
  let bytes: Int
  let sha256: String
  /// Frame: time in the video and the sha256 of the video it belongs to; element positions and the layer: that sha256 too.
  var timestampMs: Int? = nil
  var video: String? = nil
  /// Video: duration and dimensions, so a parked job can be saved locally with its video.
  var durationMs: Int? = nil
  var width: Int? = nil
  var height: Int? = nil
  var startedAtMs: Int64? = nil
  var filename: String {
    "\(index)."
      + (kind == "har"
        ? "har"
        : kind == "context"
          ? "context.json"
          : kind == "video"
            ? "mp4"
            : kind == "elements"
              ? videoElementsExtension : kind == "annotations" ? videoLayerExtensions[1] : kind + ".png")
  }
  var isContext: Bool { kind == "context" || kind == "har" }
  static func validKind(_ kind: String) -> Bool {
    ["context", "har", "video", "elements", "overlay", "annotations"].contains(kind)
      || kind.range(of: "^frame-\(RecordingLimits.frameNumber)$", options: .regularExpression) != nil
  }
  static func sizeLimit(_ kind: String, _ web: CloudVideoLimits) -> Int {
    switch kind {
    case "video": return web.maxBytes
    case "elements": return web.elementsMaxBytes
    case "annotations": return VideoAnnotations.bytes
    case "context", "har": return limit
    default: return frameLimit
    }
  }
  var contentType: String {
    kind == "video"
      ? "video/mp4" : isContext || ["elements", "annotations"].contains(kind) ? "application/json" : "image/png"
  }
}
/// The web does not take the element positions, or the annotations bound to them (`kind`).
struct PositionsRefused: Error { let kind: String }
/// The folder stopped allowing page data while a video was being sent; its files are made again.
struct PageDataTurnedOff: Error {}
private struct CommittedUpload: Codable {
  let owner: UUID
  let origin: String
  let id: UUID
  let folder: UUID?
  let digest: String
}
extension CloudLibrary {
  private func committedFile(_ id: UUID, _ c: CloudConnection) -> URL {
    let name = SHA256.hash(data: Data((c.endpoint + (c.ownerID?.uuidString ?? "") + id.uuidString).utf8)).map {
      String(format: "%02x", $0)
    }.joined()
    return queue.appendingPathComponent(".committed").appendingPathComponent(name)
  }
  func isCommitted(_ id: UUID, folder: UUID?) -> Bool {
    guard let c = connection, let data = try? Data(contentsOf: committedFile(id, c)), data.count < 1024,
      let receipt = try? JSONDecoder().decode(CommittedUpload.self, from: data)
    else { return false }
    return receipt.owner == c.ownerID && receipt.origin == c.endpoint && receipt.id == id && receipt.folder == folder
      && receipt.digest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
  }
  /// filesStay: the session's files stay in a local folder (folder move), so its originals need no other place.
  @discardableResult func enqueue(
    _ draft: Draft, root: URL, sessionID: UUID = UUID(), folders: [Topic]? = nil, base: [String]? = nil,
    revision: String? = nil, original: CloudEdit.Fields? = nil, filesStay: Bool = false
  ) throws -> UUID {
    try requireAccount()
    guard let c = connection, let owner = c.ownerID else { throw CloudFailure.invalid }
    guard (1...30).contains(draft.images.count) else {
      throw CloudFailure(L("cloud.uploads.screenshotCountLimit"))
    }
    let id = sessionID
    let title = draft.title?.trimmingCharacters(in: .whitespacesAndNewlines)
    if stopped(draft.topic?.cloudFolderID, id) { throw Self.stoppedFailure }
    // A new cloud session must belong to a cloud folder.
    guard base != nil || draft.topic?.cloudFolderID != nil else {
      throw CloudFailure(
        L("cloud.uploads.cloudSavesNeedCloud"),
        code: .folderRequired)
    }
    if base == nil && isCommitted(id, folder: draft.topic?.cloudFolderID) { return id }
    if let base {
      guard draft.images.count > base.count else {
        throw CloudFailure(L("cloud.uploads.addLeastOneNew"))
      }
    }
    // The selector and element texts go to the cloud only with the folder context turned on.
    let policy = draft.topic?.effectiveContextPolicy
    let withContext = policy != nil
    // The selector and element texts only when the target folder allows them.
    let pageData = policy.map { $0.includeElements && $0.includeElementText } ?? false
    let captions = draft.images.map {
      captionWithElements(
        draft.imageNotes?[$0] ?? "", image: root.appendingPathComponent($0),
        pageData: pageData && fm.fileExists(atPath: contextSidecars(root.appendingPathComponent($0))[0].path),
        areas: true,
        track: hasOutgoingElements(root.appendingPathComponent($0), policy: policy))
    }
    let captionData = pageData ? draft.images.flatMap { captionPageData(root.appendingPathComponent($0)) } : []
    func valid(_ s: String, _ points: Int, _ bytes: Int) -> Bool {
      !s.contains("\0") && s.unicodeScalars.count <= points && s.utf8.count <= bytes
    }
    // Without a given title: empty for an AI suggestion for a new session, otherwise the folder's default title.
    // Adding to an AI session without a title leaves the title empty so AI can supply it.
    let heading = DefaultTitle.cloudTitle(title, topic: draft.topic, allowAI: true)
    let config = draft.topic?.name ?? ""
    let template = draft.topic?.markdownTemplate ?? defaultMarkdownTemplate
    guard valid(heading, 500, 2000), valid(draft.comment, 100000, 100000), valid(config, 200, 800),
      valid(template, 100000, 100000),
      captions.allSatisfy(CloudManifest.captionWithinLimits)
    else { throw CloudFailure(L("cloud.sessionTextExceedsCloud")) }
    let staging = queue.appendingPathComponent("." + id.uuidString, isDirectory: true)
    try? fm.removeItem(at: staging)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: staging) }
    try requireFinishedVideoSaves(draft, root: root)
    var images: [CloudManifest.Image] = []
    var bytes = 0
    var attachments: [CloudAttachment] = []
    let originals: CloudJob.Original =
      filesStay ? .onDisk : draft.topic?.folder.isEmpty == false ? .keep : .nowhere
    var pendingVideos: [Int] = []
    let changedLayers = try changedVideoLayers(draft, root: root, count: base?.count ?? 0)
    let textDeadline = DispatchTime.now() + ImageText.saveWait
    for (index, filename) in draft.images.enumerated() {
      guard URL(fileURLWithPath: filename).lastPathComponent == filename, !filename.contains("/") else {
        throw CloudFailure.invalid
      }
      let data: Data
      if let base, index < base.count {
        // Original screenshots are sent byte-identical to the server, without re-encoding. The poster of a video whose
        // annotations changed is redrawn in the draft; the one of the session stays.
        let file =
          changedLayers.contains(index)
          ? draft.imageOrigins[filename].map { URL(fileURLWithPath: $0) } ?? root.appendingPathComponent(filename)
          : root.appendingPathComponent(filename)
        var raw = try boundedData(file, max: 52_428_800)
        // A taken-over local copy may have an original; the server bytes come from converting it.
        // Sessions uploaded before DPI was kept have bytes without pHYs on the server.
        if sessionFingerprint(raw) != base[index],
          let normalized = [true, false].lazy.compactMap({
            try? cloudImage(file, density: $0)
          }).first(where: { sessionFingerprint($0) == base[index] })
        {
          raw = normalized
        }
        data = raw
        guard sessionFingerprint(data) == base[index] else {
          throw CloudFailure(
            L("cloud.onlyAddNewScreenshots"))
        }
      } else {
        data = try cloudImage(root.appendingPathComponent(filename))
      }
      bytes += data.count
      guard bytes <= 100_000_000 else {
        throw CloudFailure(L("cloud.uploads.sessionExceeds100Mb"))
      }
      try data.write(to: staging.appendingPathComponent("\(index + 1).png"), options: .atomic)
      images.append(.init(index: index + 1, bytes: data.count, sha256: sessionFingerprint(data)))
      // Original screenshots already have attachments on the server; new ones get them per the folder policy.
      // Context captured without the target folder's custom redaction is not sent (not even HAR), only the Mac part of a recording.
      let sides = contextSidecars(root.appendingPathComponent(filename))
      if withContext, index >= (base?.count ?? 0) {
        let covered = policy.map { contextRedactionCovers(sides[0], policy: $0) } ?? true
        let video = fm.fileExists(atPath: videoSidecars(root.appendingPathComponent(filename))[0].path)
        for (kind, source) in zip(["context", "har"], sides)
        where fm.fileExists(atPath: source.path) && (covered || (video && kind == "context")) {
          let staged = staging.appendingPathComponent("\(index + 1)." + (kind == "har" ? "har" : "context.json"))
          // An attachment over the cloud limit is skipped; the screenshot is saved without it.
          guard var raw = try? boundedData(source, max: CloudAttachment.limit) else { continue }
          if kind == "context", let policy {
            // `data` is this image re-encoded with the same pixels; the text is looked up by the bytes of the draft.
            let image = root.appendingPathComponent(filename)
            guard
              let context = try draftContext(
                raw, image: image, policy: policy, covered: covered,
                text: { video, _ in
                  video ? nil : ImageText.shared.text(of: try Data(contentsOf: image), by: textDeadline)
                })
            else { continue }
            raw = context
          }
          try raw.write(to: staged, options: .atomic)
          // A crop from the editor shifts the capture like the local export, otherwise the map would not fit after download.
          if kind == "context" {
            adjustContextCapture(staged, annotations: annotationSidecar(root.appendingPathComponent(filename)))
          }
          // Context captured for another folder is trimmed by the target cloud folder's policy.
          if let policy, !restrictContextFile(staged, har: kind == "har", policy: policy) {
            try? fm.removeItem(at: staged)
            continue
          }
          guard let side = try? boundedData(staged, max: CloudAttachment.limit) else {
            try? fm.removeItem(at: staged)
            continue
          }
          attachments.append(
            CloudAttachment(index: index + 1, kind: kind, bytes: side.count, sha256: sessionFingerprint(side)))
        }
      }
      // Video of a new item: MP4 and key frames with times; independent of the browser context policy.
      let poster = root.appendingPathComponent(filename)
      let video = videoSidecars(poster)
      guard index >= (base?.count ?? 0), fm.fileExists(atPath: video[0].path) else { continue }
      // An unreadable video is not dropped silently: saving fails and the draft stays.
      guard let info = readVideoInfo(video[1]), (try? boundedData(video[0], max: .max)) != nil else {
        throw CloudFailure(LF("cloud.uploads.videoItemNotPrepared", index + 1))
      }
      // An old web does not take it: without a directory on this Mac saving fails and the draft stays.
      // Before the first /me of this run its limits are not known: those of an old web.
      if originals == .nowhere, case let web = webVideo ?? .old, !web.chunked,
        videoRefusal(poster, info, burn: false, web: web, index: index + 1) != nil
      {
        throw CloudFailure(LF("cloud.uploads.videoTooLarge", index + 1))
      }
      let elements = outgoingElements(poster, policy: policy)
      let layer = try VideoLayerFiles.read(poster: poster)?.outgoing(poster, policy: policy, track: elements != nil)
      try copyVideo(poster, elements: elements, layer: layer, to: jobVideo(staging, index + 1), upload: true)
      pendingVideos.append(index + 1)
    }
    if let folder = draft.topic?.cloudFolderID {
      // Personal or team folder of the active account; the server derives the session owner from folder_id.
      guard draft.topic?.cloudOrigin == c.endpoint,
        (folders ?? CloudFolders.shared.topics).contains(where: {
          $0.cloudFolderID == folder && $0.cloudOwnerID == draft.topic?.cloudOwnerID && $0.cloudOrigin == c.endpoint
        })
      else { throw CloudFailure.invalid }
    }
    // An addition carries the revision of the downloaded session so it does not overwrite edits from the web.
    var manifest = CloudManifest(
      title: heading, comment: draft.comment, configuration: config, template: template, captions: captions,
      images: images, folder_id: draft.topic?.cloudFolderID, base_images: base?.count,
      revision: base != nil && CloudManifest.validRevision(revision) ? revision : nil)
    // A new session goes straight to the chosen subfolder if the folder still has it.
    if base == nil, let key = draft.subfolder, let id = UUID(uuidString: key), let folder = draft.topic?.cloudFolderID,
      (folders ?? CloudFolders.shared.topics).first(where: {
        $0.cloudFolderID == folder && $0.cloudOwnerID == draft.topic?.cloudOwnerID
      })?.subfolders?.contains(where: { $0.id == id }) == true
    {
      manifest.subfolder_id = id
    }
    guard manifest.fitsRequest else {
      throw CloudFailure(L("cloud.sessionTextExceedsCloud"))
    }
    let job = CloudJob(
      schemaVersion: pendingVideos.isEmpty ? 1 : 2, endpoint: c.endpoint, ownerID: owner, sessionID: id,
      manifest: manifest,
      base: base != nil && original?.captions.count == base?.count ? original : nil,
      attachments: attachments.isEmpty ? nil : attachments, pendingVideos: pendingVideos.isEmpty ? nil : pendingVideos,
      originals: pendingVideos.isEmpty ? nil : originals, pageData: captionData.isEmpty ? nil : captionData)
    let final = queue.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    if fm.fileExists(atPath: final.path) {
      guard let existing = readJob(final), existing.ownerID == owner, existing.endpoint == c.endpoint,
        existing.manifest == manifest
      else {
        throw base == nil
          ? CloudFailure.invalid
          : CloudFailure(L("cloud.previousAdditionSessionWaiting"))
      }
      return id
    }
    try JSONEncoder().encode(job).write(to: staging.appendingPathComponent("job.json"), options: .atomic)
    let known = cloudRecord(id)
    if let base {
      try enqueueVideoLayers(changedLayers, of: draft, root: root, sessionID: id, base: base, title: heading)
    }
    try fm.moveItem(at: staging, to: final)
    // Deleting attachments only after the addition is queued successfully.
    if base != nil { try enqueueAttachmentRemoval(draft, sessionID: id, known: known, layers: changedLayers) }
    didChange?()
    return id
  }
  /// Error of one job: a permanent one is parked after retries, a transient one waits; true stops the whole queue.
  @MainActor func jobFailed(_ error: Error, key: String, directory: URL, job: CloudJob) throws -> Bool {
    let (stop, parkIt) = noteFailure(error, key: key)
    if stop { return true }
    let message =
      (error as? CloudFailure)?.message ?? L("cloud.transferFailedLocalQueue")
    if parkIt {
      parkJobOrHold(
        directory, job,
        reason: (error as? CloudFailure)?.status == 413
          ? LF("cloud.uploads.sessionNotUploaded", job.manifest.title, message)
          : LF("cloud.uploadingSessionFailedRepeatedly", job.manifest.title, message))
    } else {
      drainFailure = message
    }
    return false
  }
  /// Returns the wait for the AI title of a new session; the job leaves the queue right after the upload.
  @MainActor func upload(
    _ directory: URL, _ original: CloudJob, endpoint: CloudEndpoint, connection c: CloudConnection, owner: UUID
  ) async throws -> Task<Void, Never>? {
    var job = original
    let path = "/api/v1/uploads/" + job.sessionID.uuidString.lowercased()
    func send() async throws -> Data {
      try await CloudTransport.shared.request(
        endpoint, path, method: "PUT", token: c.token, body: JSONEncoder().encode(job.manifest))
    }
    let created: Data
    // The web takes only one manifest of a session: after the first one the captions stay as they were sent.
    if job.manifestDigest == nil, let pageData = job.pageData {
      let whole = job.manifest.captions
      let bare = whole.map { withoutPageData($0, pageData) }
      let allowed = cloudElementsAllowed(folder: job.manifest.folder_id, texts: true)
      if allowed, job.pageDataSent != true {
        job.pageDataSent = true
        try JSONEncoder().encode(job).write(to: directory.appendingPathComponent("job.json"), options: .atomic)
      }
      job.manifest.captions = allowed ? whole : bare
      do { created = try await send() } catch let failure as CloudFailure
        where failure.has(.jobConflict) && (allowed || job.pageDataSent == true)
      {
        // An earlier answer was lost and the policy changed since: the web has the other captions.
        job.manifest.captions = allowed ? bare : whole
        created = try await send()
      }
    } else {
      created = try await send()
    }
    var state = try APIEnvelope<UploadStatus>.decode(created)
    func validate(_ state: UploadStatus) throws {
      guard state.session_id == job.sessionID,
        state.manifest_digest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
        job.manifestDigest == nil || job.manifestDigest == state.manifest_digest,
        Set(state.confirmed_indices).count == state.confirmed_indices.count,
        state.confirmed_indices.allSatisfy({ $0 >= 1 && $0 <= job.manifest.images.count }),
        ["uploading", "committed"].contains(state.state)
      else { throw CloudFailure.invalid }
    }
    try validate(state)
    let committedBefore = state.state == "committed"
    if job.manifestDigest == nil {
      job.manifestDigest = state.manifest_digest
      try JSONEncoder().encode(job).write(to: directory.appendingPathComponent("job.json"), options: .atomic)
    }
    if state.state != "committed" {
      for image in job.manifest.images where !state.confirmed_indices.contains(image.index) {
        let file = directory.appendingPathComponent("\(image.index).png")
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard data.count == image.bytes, sessionFingerprint(data) == image.sha256 else { throw CloudFailure.invalid }
        _ = try await CloudTransport.shared.request(
          endpoint, path + "/images/\(image.index)", method: "PUT", token: c.token, file: file)
      }
      let committed = try await CloudTransport.shared.request(
        endpoint, path + "/commit", method: "POST", token: c.token)
      state = try APIEnvelope<UploadStatus>.decode(committed)
      try validate(state)
    }
    guard state.state == "committed", job.manifestDigest == state.manifest_digest,
      Set(state.confirmed_indices) == Set(job.manifest.images.map(\.index))
    else { throw CloudFailure.invalid }
    // An added session overwrites the receipt with a new digest; the session ID stays.
    let receipt = committedFile(job.sessionID, c)
    try fm.createDirectory(
      at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
    )
    // The folder is downloaded after saving, even if attachments fail later.
    if let folder = job.manifest.folder_id { uploadedFolders.insert(folder) } else { changedAll = true }
    try JSONEncoder().encode(
      CommittedUpload(
        owner: owner, origin: c.endpoint, id: job.sessionID, folder: job.manifest.folder_id,
        digest: state.manifest_digest)
    ).write(to: receipt, options: .atomic)
    // Attachments only after the commit and receipt; a temporary error leaves the job in the queue, a retry sends again, the server only confirms the same hash.
    let contexts =
      committedBefore ? try await sentContexts(job, endpoint: endpoint, token: c.token) : []
    let rejected = try await uploadAttachments(
      directory, job, endpoint: endpoint, token: c.token, sentContexts: contexts)
    // Only a job of an older app has a video among its attachments. A rejected one stays on this Mac next to its note;
    // without a place there the job holds the only copy and is parked.
    for (index, reason) in rejected.sorted(by: { $0.key < $1.key }) {
      guard try job.originals == .onDisk || (job.originals == .keep && keepRejected(index, of: job, in: directory))
      else {
        parkJobOrHold(directory, job, reason: reason, report: false)
        return nil
      }
      job.heldVideos = (job.heldVideos ?? []) + [index]
    }
    for index in rejected.keys.sorted() { onVideoStaysLocal(index, job.manifest.title, nil) }
    // New session without a title (AI folder): the AI title is awaited before download, alongside other jobs.
    if job.heldVideos != nil || fm.fileExists(atPath: jobVideo(directory, 1).deletingLastPathComponent().path) {
      try setVideosAside(directory, job)
      await announceVideos(endpoint: endpoint, token: c.token)
    } else {
      try fm.removeItem(at: directory)
    }
    guard job.manifest.base_images == nil, job.manifest.title.isEmpty else { return nil }
    let id = job.sessionID
    return Task { @MainActor in await self.requestAITitle(id, endpoint: endpoint, token: c.token) }
  }
  /// The original of a rejected video waits in the job for its folder; one that needed no cloud version is the attachment.
  private func keepRejected(_ index: Int, of job: CloudJob, in directory: URL) throws -> Bool {
    let poster = jobVideo(directory, index)
    return try fm.fileExists(atPath: videoSidecars(poster)[0].path)
      || exportVideo(index, of: job, in: directory, to: poster)
  }
  /// Items whose context the web took in an earlier attempt. A PUT replaces it, so after a switch changed in between another
  /// version of an accepted context would go out.
  @MainActor private func sentContexts(_ job: CloudJob, endpoint: CloudEndpoint, token: String) async throws -> Set<Int>
  {
    guard job.manifest.folder_id != nil, job.attachments?.contains(where: { $0.kind == "context" }) == true else {
      return []
    }
    do {
      let note = try APIEnvelope<RemoteNote>.decode(
        await CloudTransport.shared.request(
          endpoint, "/api/v1/sessions/" + job.sessionID.uuidString.lowercased(), token: token,
          limit: CloudTransport.jsonLimit))
      return Set(note.images.filter { $0.attachments?.contains { $0.kind == "context" } == true }.map(\.index))
    } catch let failure as CloudFailure where failure.isConfirmedNotFound { return [] }
  }
  /// Sends the job's attachments; returns the messages of rejected videos by item index. `position`: where the item is on
  /// the web now; `known`: what the web already has there.
  @MainActor func uploadAttachments(
    _ directory: URL, _ job: CloudJob, endpoint: CloudEndpoint, token: String, web: CloudVideoLimits = .old,
    position: Int? = nil, known: [RemoteNote.Image.Attachment] = [], sentContexts: Set<Int> = []
  ) async throws -> [Int: String] {
    var rejected: [Int: String] = [:]
    let attachments = job.attachments ?? []
    for listed in attachments {
      var item = listed
      var file = directory.appendingPathComponent(item.filename)
      // Of a page context trimmed again; the job keeps its own file.
      let copy = directory.appendingPathComponent(".sending-" + item.filename)
      defer { try? fm.removeItem(at: copy) }
      let covered =
        !item.isContext || cloudAttachmentAllowed(directory, index: item.index, folder: job.manifest.folder_id)
      let recording =
        ((job.pendingVideos ?? []) + (job.heldVideos ?? [])).contains(item.index)
        || attachments.contains { $0.index == item.index && $0.kind == "video" }
      // Like in `enqueue`: without the names to hide only the Mac part of a recording goes.
      guard CloudAttachment.validKind(item.kind), covered || (recording && item.kind == "context") else { continue }
      if ["elements", "annotations"].contains(item.kind),
        !pageDataAllowed(file, kind: item.kind, folder: job.manifest.folder_id)
      {
        // Only the video lane (`position`) can make the file again.
        if position != nil { throw PageDataTurnedOff() }
        continue
      }
      if known.contains(where: { $0.kind == item.kind && $0.sha256 == item.sha256 }) { continue }
      // The server does not accept frames of a rejected video (409); the job is parked right away.
      if item.kind.hasPrefix("frame-") || item.kind == "elements", rejected[item.index] != nil { continue }
      guard var data = try? Data(contentsOf: file, options: .mappedIfSafe), data.count == item.bytes,
        sessionFingerprint(data) == item.sha256
      else { continue }
      if item.isContext, let folder = job.manifest.folder_id {
        if item.kind == "context", sentContexts.contains(item.index) { continue }
        // A part may have been switched off after queueing. The queued file and its hash stay: what goes out is made
        // from them for each attempt, so a relaunch has nothing to repair.
        let policy = CloudContextPolicies.effective(folder)
        guard policy.enabled, let source = covered ? data : macOnlyContext(data),
          let allowed = item.kind == "har" ? source : outgoingContext(source, policy: policy, text: { $0 })
        else { continue }
        try allowed.write(to: copy)
        guard restrictContextFile(copy, har: item.kind == "har", policy: policy),
          let trimmed = try? Data(contentsOf: copy)
        else { continue }
        if trimmed != data {
          (data, file) = (trimmed, copy)
          item = CloudAttachment(
            index: item.index, kind: item.kind, bytes: data.count, sha256: sessionFingerprint(data))
        }
      }
      guard data.count <= CloudAttachment.sizeLimit(item.kind, web) else { continue }
      var headers = ["Content-Type": item.contentType, "x-bytes": String(item.bytes), "x-sha256": item.sha256]
      // Key frames and element positions belong to the active video; only frames have a time.
      if let video = item.video { headers["x-video-sha256"] = video }
      if let ms = item.timestampMs { headers["x-timestamp-ms"] = String(ms) }
      if item.kind == "video", let started = item.startedAtMs { headers["x-started-at-ms"] = String(started) }
      do {
        _ = try await CloudTransport.shared.request(
          endpoint,
          "/api/v1/sessions/\(job.sessionID.uuidString.lowercased())/attachments/\(position ?? item.index)/\(item.kind)",
          method: "PUT", token: token, file: file,
          headers: headers)
      } catch let failure as CloudFailure
        where web.chunked && attachments.contains(where: { $0.kind == "elements" })
        && (item.kind == "elements"
          ? OutboxPolicy.disposition(for: failure, operation: .elements) == .skip
          : item.kind == "annotations" && failure.status == 400 && hasBareKey(data))
      {
        throw PositionsRefused(kind: item.kind)
      } catch let failure as CloudFailure
        // In the video lane the item may have moved meanwhile: it is looked up again. Element positions are skipped on
        // a 404 anyway: a web before ADR 0007 answers so for the kind, the next attempt sends them if they are missing.
        where !(position != nil && item.kind != "elements" && failure.isConfirmedNotFound)
        && OutboxPolicy.disposition(
          for: failure,
          operation: item.kind == "elements"
            ? .elements : ["overlay", "annotations"].contains(item.kind) ? .layer : .attachment) == .skip
      {
        // Element positions are optional to the video: a server before ADR 0007 rejects the kind, 409 job_conflict means
        // the item no longer has this video. Dropped without a message or retry.
        if item.kind == "elements" { continue }
        // A rejected attachment does not block the session; the screenshots are already in the cloud, the user gets a message.
        lastError =
          item.isContext
          ? LF("cloud.uploads.contextScreenshotNotUploaded", item.index, failure.message)
          : LF("cloud.uploads.videoItemNotUploaded", item.index, failure.message)
        if item.kind == "video" { rejected[item.index] = lastError }
      }
    }
    return rejected
  }
  /// The server tries the AI title right away; after 15 s or on error the default title stays and the worker supplies it later.
  @MainActor private func requestAITitle(_ id: UUID, endpoint: CloudEndpoint, token: String) async {
    let path = "/api/v1/sessions/" + id.uuidString.lowercased() + "/ai-title"
    let call = Task { try? await CloudTransport.shared.request(endpoint, path, method: "POST", token: token) }
    let limit = Task {
      try? await Task.sleep(nanoseconds: Self.aiTitleWait)
      call.cancel()
    }
    _ = await call.value
    limit.cancel()
  }
  /// Parks the job; if the move fails, the job stays in the queue with a back-off (the pass goes on with others)
  /// and the message does not claim it is parked. report: the park message goes to lastError. true = parked.
  @discardableResult func parkJobOrHold(_ directory: URL, _ job: CloudJob, reason: String, report: Bool = true)
    -> Bool
  {
    do {
      try park(directory, job, reason: reason)
      if report { lastError = reason }
      return true
    } catch {
      holdUnparked(error, key: "job:" + directory.lastPathComponent)
      lastError = Self.unparkedReason(job.manifest.title, error)
      return false
    }
  }
  func park(_ directory: URL, _ job: CloudJob, reason: String) throws {
    let target = try parkedLocation(job.sessionID.uuidString.lowercased())
    try fm.moveItem(at: directory, to: target)
    writeParkedReason(reason, to: target)
    clearFailure("job:" + directory.lastPathComponent)
    // Refusals of its videos end with it; Try Again brings it back under the same name.
    refusedVideos = refusedVideos.filter { !$0.key.hasPrefix("video:\(directory.lastPathComponent):") }
    didChange?()
  }
  @MainActor func rebase(_ directory: URL, _ job: CloudJob, endpoint: CloudEndpoint, token: String) async throws {
    guard let oldBase = job.manifest.base_images else { throw CloudFailure.invalid }
    let path = "/api/v1/sessions/" + job.sessionID.uuidString.lowercased()
    let remote = try APIEnvelope<RemoteSession>.decode(
      await CloudTransport.shared.request(endpoint, path, token: token, limit: CloudTransport.jsonLimit))
    guard remote.id == job.sessionID, remote.captions.count == remote.images.count,
      (1...30).contains(remote.images.count), remote.images.count >= oldBase,
      remote.images.enumerated().allSatisfy({
        $0.element.index == $0.offset + 1 && $0.element.path == path + "/images/\($0.offset+1)"
      })
    else { throw CloudFailure.invalid }
    let added = Array(job.manifest.images[oldBase...])
    let addedCaptions = Array(job.manifest.captions[oldBase...])
    guard remote.images.count + added.count <= 30 else {
      throw CloudFailure(L("cloud.uploads.sessionExceedCloudLimit"))
    }
    // Texts: the base is the downloaded version, theirs are the server's, ours from the job; the same field changed by both is a conflict.
    let theirs = CloudEdit.Fields(title: remote.title, comment: remote.comment, captions: remote.captions)
    let ours = CloudEdit.Fields(
      title: job.manifest.title, comment: job.manifest.comment, captions: Array(job.manifest.captions[..<oldBase]))
    let merged: CloudEdit.Fields
    if let base = job.base {
      guard let value = Self.merge(ours, base: base, remote: theirs) else {
        let reason = LF(
          "cloud.uploads.sessionChangedElsewhereSame",
          job.manifest.title)
        parkJobOrHold(directory, job, reason: reason)
        return
      }
      merged = value
    } else {
      // Older job without a base: captions of the original screenshots stay from this Mac.
      merged = CloudEdit.Fields(
        title: ours.title, comment: ours.comment,
        captions: remote.captions.indices.map { $0 < oldBase ? ours.captions[$0] : remote.captions[$0] })
    }
    let staging = queue.appendingPathComponent(".rebase-" + job.sessionID.uuidString.lowercased(), isDirectory: true)
    try? fm.removeItem(at: staging)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: staging) }
    var images: [CloudManifest.Image] = []
    for image in remote.images {
      let data = try await CloudTransport.shared.request(
        endpoint, image.path, token: token, limit: CloudTransport.imageLimit)
      guard connection?.token == token, data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
        throw CloudFailure.invalid
      }
      try data.write(to: staging.appendingPathComponent("\(image.index).png"), options: .atomic)
      images.append(.init(index: image.index, bytes: data.count, sha256: sessionFingerprint(data)))
    }
    var attachments: [CloudAttachment] = []
    var pendingVideos: [Int] = []
    var heldVideos: [Int] = []
    for image in added {
      let index = images.count + 1
      try fm.copyItem(
        at: directory.appendingPathComponent("\(image.index).png"), to: staging.appendingPathComponent("\(index).png"))
      images.append(.init(index: index, bytes: image.bytes, sha256: image.sha256))
      // Attachments go with the new screenshot index.
      for item in (job.sent ?? []) + (job.attachments ?? []) where item.index == image.index {
        let moved = CloudAttachment(
          index: index, kind: item.kind, bytes: item.bytes, sha256: item.sha256, timestampMs: item.timestampMs,
          video: item.video, durationMs: item.durationMs, width: item.width, height: item.height,
          startedAtMs: item.startedAtMs)
        try fm.copyItem(
          at: directory.appendingPathComponent(item.filename), to: staging.appendingPathComponent(moved.filename))
        attachments.append(moved)
      }
      if job.pendingVideos?.contains(image.index) == true { pendingVideos.append(index) }
      if job.heldVideos?.contains(image.index) == true { heldVideos.append(index) }
      let local = jobVideo(directory, image.index)
      if fm.fileExists(atPath: videoSidecars(local)[0].path) {
        try copyVideo(
          local, elements: try? Data(contentsOf: videoElementsSidecar(local)), to: jobVideo(staging, index),
          upload: true)
      }
    }
    let revision = remote.revision.map(\.value).flatMap { CloudManifest.validRevision($0) ? $0 : nil }
    let manifest = CloudManifest(
      title: merged.title, comment: merged.comment, configuration: job.manifest.configuration,
      template: job.manifest.template, captions: merged.captions + addedCaptions, images: images,
      folder_id: job.manifest.folder_id, base_images: remote.images.count, revision: revision)
    guard manifest.valid else { throw CloudFailure(L("cloud.uploads.sessionExceedCloudLimit")) }
    guard manifest.fitsRequest else {
      throw CloudFailure(L("cloud.sessionTextExceedsCloud"))
    }
    try JSONEncoder().encode(
      CloudJob(
        schemaVersion: job.schemaVersion, endpoint: job.endpoint, ownerID: job.ownerID, sessionID: job.sessionID,
        manifest: manifest,
        base: theirs, attachments: attachments.isEmpty ? nil : attachments,
        pendingVideos: pendingVideos.isEmpty ? nil : pendingVideos, originals: job.originals,
        heldVideos: heldVideos.isEmpty ? nil : heldVideos, pageData: job.pageData)
    ).write(to: staging.appendingPathComponent("job.json"), options: .atomic)
    _ = try fm.replaceItemAt(directory, withItemAt: staging)
  }
}
