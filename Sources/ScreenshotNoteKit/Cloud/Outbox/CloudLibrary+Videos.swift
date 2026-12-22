import Foundation

// Until the upload in parts (ADR 0009) the web takes one PUT: H.264 up to 1920 px, 60.5 s and 16 MiB. The cloud version
// goes when it fits; the original stays in the job until the download of its session places it next to the image.
extension CloudJob {
  /// Where the originals of this job are.
  enum Original: String, Codable {
    /// Only in `local/` of the job, until `CloudFolders.placeOriginals`.
    case keep
    /// In the session's folder next to the image; found through the session index by the image's sha256.
    case onDisk
    /// Only in `local/` of the job: the folder has no directory on this Mac.
    case nowhere
  }
  var holdsOriginals: Bool { originals == .keep || originals == .nowhere }
}

/// Poster path (without a file) of a video's local files in a job.
func jobVideo(_ directory: URL, _ index: Int) -> URL { directory.appendingPathComponent("local/\(index).png") }

extension CloudLibrary {
  /// Puts the video, key frames and element positions of one item into the job. `poster` is the item with local files,
  /// `cloud` says that `mp4` is its cloud version.
  func videoAttachments(
    _ mp4: Data, cloud: Bool, poster: URL, info: VideoInfo, elements: Data?, index: Int, in job: URL
  )
    throws -> [CloudAttachment]
  {
    let size =
      cloud ? recordingSize(width: Double(info.width), height: Double(info.height)) : (info.width, info.height)
    let hash = sessionFingerprint(mp4)
    let video = CloudAttachment(
      index: index, kind: "video", bytes: mp4.count, sha256: hash, durationMs: info.durationMs, width: size.0,
      height: size.1, startedAtMs: info.startedAtMs)
    try mp4.write(to: job.appendingPathComponent(video.filename), options: .atomic)
    var result = [video]
    // Bound to this video: the server refuses key frames and elements (409) once the item has another one.
    func add(_ kind: String, _ data: Data, ms: Int? = nil) throws {
      let item = CloudAttachment(
        index: index, kind: kind, bytes: data.count, sha256: sessionFingerprint(data), timestampMs: ms, video: hash)
      try data.write(to: job.appendingPathComponent(item.filename), options: .atomic)
      result.append(item)
    }
    for (offset, frame) in info.frames.prefix(CloudAttachment.videoFrames).enumerated() {
      guard
        let png = try? boundedData(
          videoSidecars(poster)[1].appendingPathComponent(frame.file), max: CloudAttachment.frameLimit)
      else { continue }
      try add("frame-\(offset + 1)", png, ms: frame.ms)
    }
    // Element positions over the limit are skipped; the video goes without them.
    if let elements, let side = cloudElements(elements, from: (info.width, info.height), to: size) {
      try add("elements", side)
    }
    return result
  }
  /// REMOVE WITH THE UPLOAD OF THE LAYER (ADR 0009, Mac PR c), together with its two uses and the `layer` of
  /// `encodeCloudVideo`: the current web knows only burned annotations, so a clean video would lose them there. An
  /// annotated video is sent as a cloud version computed in the background with the layer drawn in.
  func layerToBurn(_ poster: URL) throws -> VideoLayer? { try VideoLayer(poster: poster) }

  /// Copies the original with key frames, the outgoing element positions and the annotation layer (nil = as it is next
  /// to `poster`); on APFS a clone without extra space.
  func copyVideo(_ poster: URL, elements: Data?, layer: VideoLayerFiles? = nil, to target: URL) throws {
    let from = videoSidecars(poster)
    let to = videoSidecars(target)
    try fm.createDirectory(
      at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    for file in to where fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
    try copyVideoFrames(from[1], to: to[1])
    if let elements,
      !fm.createFile(atPath: to[2].path, contents: elements, attributes: [.posixPermissions: 0o600])
    {
      throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: to[2].path])
    }
    if let layer {
      try layer.write(to: videoLayer(target))
    } else {
      for (source, copy) in zip(videoLayer(poster).all, videoLayer(target).all) where fm.fileExists(atPath: source.path)
      {
        try fm.copyItem(at: source, to: copy)
      }
    }
    // The MP4 last: an unfinished copy is not taken for a video.
    try fm.copyItem(at: from[0], to: to[0])
  }
  /// Puts the video of an item next to `poster`: the original, otherwise the version for the cloud from the attachments.
  /// False = a file the job should have is missing; an item without a video is complete.
  func exportVideo(_ index: Int, of job: CloudJob, in directory: URL, to poster: URL) throws -> Bool {
    let original = jobVideo(directory, index)
    if fm.fileExists(atPath: videoSidecars(original)[0].path) {
      try copyVideo(original, elements: try? Data(contentsOf: videoElementsSidecar(original)), to: poster)
      return true
    }
    let items = ((job.sent ?? []) + (job.attachments ?? [])).filter { $0.index == index }
    func file(_ item: CloudAttachment) -> URL { directory.appendingPathComponent(item.filename) }
    guard let video = items.first(where: { $0.kind == "video" }) else {
      return job.pendingVideos?.contains(index) != true && job.heldVideos?.contains(index) != true
    }
    guard let duration = video.durationMs, let width = video.width, let height = video.height,
      fm.fileExists(atPath: file(video).path)
    else { return false }
    let sides = videoSidecars(poster)
    // Left by an interrupted attempt.
    for side in sides where fm.fileExists(atPath: side.path) { try fm.removeItem(at: side) }
    try fm.createDirectory(at: sides[1], withIntermediateDirectories: true)
    var complete = true
    var frames: [VideoInfo.Frame] = []
    for item in items where item.kind.hasPrefix("frame-") || item.kind == "elements" {
      guard fm.fileExists(atPath: file(item).path) else {
        complete = false
        continue
      }
      if let ms = item.timestampMs {
        let name = String(item.kind.dropFirst(6)) + ".png"
        try fm.copyItem(at: file(item), to: sides[1].appendingPathComponent(name))
        frames.append(.init(file: name, ms: ms))
      } else if item.kind == "elements" {
        try fm.copyItem(at: file(item), to: sides[2])
      }
    }
    try JSONEncoder().encode(
      VideoInfo(
        durationMs: duration, width: width, height: height, frames: frames.sorted { $0.ms < $1.ms },
        startedAtMs: video.startedAtMs)
    ).write(to: sides[1].appendingPathComponent("video.json"))
    try fm.copyItem(at: file(video), to: sides[0])
    return complete
  }

  // Sessions already in the cloud whose video still has something to do here; outside the queue, so that they block
  // neither edits nor additions.
  private var videosDirectory: URL { queue.appendingPathComponent(".videos", isDirectory: true) }
  func videoEntries() -> [URL] {
    ((try? fm.contentsOfDirectory(at: videosDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))
      ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
  }
  func videoJobs() -> [(URL, CloudJob)] {
    videoEntries().compactMap { url in readJob(url, strict: false).map { (url, $0) } }
  }
  /// After the commit and the other attachments; the images of a session never change, so indexes stay valid.
  func setVideosAside(_ directory: URL, _ job: CloudJob) throws {
    var rest = job
    rest.sent = (job.sent ?? []) + (job.attachments ?? [])
    rest.attachments = nil
    try JSONEncoder().encode(rest).write(to: directory.appendingPathComponent("job.json"), options: .atomic)
    try fm.createDirectory(
      at: videosDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let target = videosDirectory.appendingPathComponent(
      uniqueName(directory.lastPathComponent) {
        fm.fileExists(atPath: self.videosDirectory.appendingPathComponent($0).path)
      })
    try fm.moveItem(at: directory, to: target)
    try settle(target)
  }
  /// Changes a job as it is on disk now: placing originals and sending run side by side.
  func updateVideoJob(_ directory: URL, _ change: (inout CloudJob) -> Void) throws {
    guard var job = readJob(directory, strict: false) else { throw CocoaError(.fileReadCorruptFile) }
    change(&job)
    try JSONEncoder().encode(job).write(to: directory.appendingPathComponent("job.json"), options: .atomic)
  }
  /// Ends a job with nothing left to send or place. When the web did not take a video, `job.json` without its files stays
  /// as a marker (`heldVideos`): the upload that comes with the web's new limits starts from it.
  func settle(_ directory: URL) throws {
    guard let job = readJob(directory, strict: false), job.originals != .keep, job.pendingVideos?.isEmpty != false
    else { return }
    guard job.heldVideos?.isEmpty == false else { return try fm.removeItem(at: directory) }
    if job.sent != nil || job.attachments != nil {
      try updateVideoJob(directory) {
        $0.sent = nil
        $0.attachments = nil
      }
    }
    for name in try fm.contentsOfDirectory(atPath: directory.path) where name != "job.json" {
      try fm.removeItem(at: directory.appendingPathComponent(name))
    }
  }
  /// After a full pass over the folders, for jobs that waited since before it. An original it did not place (session in
  /// the trash or elsewhere, folder disconnected, another file in its place) goes to Parked; a marker leaves with its
  /// session, but not before the session arrived (an unfinished folder move). `waits`: the folder could not be read this
  /// time.
  func sweepVideoJobs(_ directories: [URL], waits: (UUID?) -> Bool, known: (UUID) -> Bool) {
    for directory in directories {
      // A crash after placing the originals left their copies here.
      bestEffort("video job cleanup") { try settle(directory) }
      guard let job = readJob(directory, strict: false), belongs(job.endpoint, job.ownerID),
        !waits(job.manifest.folder_id)
      else { continue }
      if job.originals == .keep {
        parkJobOrHold(directory, job, reason: LF("cloud.library.originalNotPlaced", job.manifest.title))
      } else if known(job.sessionID) {
        if job.indexed != true {
          bestEffort("video marker update") { try updateVideoJob(directory) { $0.indexed = true } }
        }
      } else if job.indexed == true, job.pendingVideos?.isEmpty != false {
        bestEffort("video marker removal") { try fm.removeItem(at: directory) }
      }
    }
  }

  private func videoKey(_ directory: URL, _ index: Int) -> String { "video:\(directory.lastPathComponent):\(index)" }
  /// Computes and sends missing cloud versions one by one; started after a queue pass and by the periodic refresh.
  @MainActor func sendPendingVideos() {
    guard videoTask == nil, !needsRepair, videoJobs().contains(where: { sendable($0.0, $0.1) }) else { return }
    videoTask = Task { @MainActor in
      for (directory, job) in videoJobs() where sendable(directory, job) {
        do { try await sendVideos(directory, job) } catch {
          // Only the job's own files: a job that cannot be parked or written stays and is tried again.
          lastError = Self.unparkedReason(job.manifest.title, error)
        }
        didChange?()
      }
      videoTask = nil
    }
  }
  private func sendable(_ directory: URL, _ job: CloudJob) -> Bool {
    belongs(job.endpoint, job.ownerID)
      && (job.pendingVideos ?? []).contains { !deferred(videoKey(directory, $0)) }
  }
  /// Each video on its own: a bad one waits for its back-off or is given up and the others go on.
  @MainActor private func sendVideos(_ directory: URL, _ job: CloudJob) async throws {
    if stopped(job.manifest.folder_id, job.sessionID) {
      if job.holdsOriginals { return try park(directory, job, reason: Self.stoppedFailure.message) }
      try updateVideoJob(directory) {
        $0.heldVideos = ($0.heldVideos ?? []) + ($0.pendingVideos ?? [])
        $0.pendingVideos = nil
      }
      return try settle(directory)
    }
    var refusal: String?
    for index in job.pendingVideos ?? [] where !deferred(videoKey(directory, index)) {
      let key = videoKey(directory, index)
      var reason: String?
      do {
        guard belongs(job.endpoint, job.ownerID) else { return }
        reason = try await sendVideo(index, directory)
      } catch {
        // Placed in the folder or saved from Parked meanwhile.
        guard fm.fileExists(atPath: directory.path) else { return }
        let message = LF(
          "cloud.uploads.videoItemNotUploaded", index, (error as? CloudFailure)?.message ?? error.localizedDescription)
        let (stop, park) = noteFailure(error, key: key)
        if stop { holdUnparked(error, key: key) }
        lastError = message
        // An encoder or file error does not go away like a network one: three attempts.
        let ours = !(error is CloudFailure || error is URLError)
        guard park || (ours && failureCount(key: key) >= 3) else { continue }
        reason = message
      }
      clearFailure(key)
      guard fm.fileExists(atPath: directory.path) else { return }
      if let reason {
        lastError = reason
        refusal = reason
        // Stays pending in Parked, so that Try Again does not finish the job with the only copy.
        if job.originals == .nowhere { continue }
        onVideoStaysLocal(index, job.manifest.title)
      }
      try updateVideoJob(directory) {
        $0.pendingVideos?.removeAll { $0 == index }
        $0.sent = ($0.sent ?? []) + ($0.attachments ?? []).filter { $0.index == index }
        $0.attachments?.removeAll { $0.index == index }
        if reason != nil { $0.heldVideos = ($0.heldVideos ?? []) + [index] }
      }
    }
    if let refusal, let left = readJob(directory, strict: false), left.originals == .nowhere {
      return try park(directory, left, reason: refusal)
    }
    try settle(directory)
  }
  /// Encodes (once) and sends one video with its key frames; returns why the web does not take it.
  @MainActor private func sendVideo(_ index: Int, _ directory: URL) async throws -> String? {
    guard var job = readJob(directory, strict: false) else { throw CocoaError(.fileReadCorruptFile) }
    if job.attachments?.contains(where: { $0.index == index && $0.kind == "video" }) != true {
      let poster = jobVideo(directory, index)
      let source = videoSidecars(poster)[0]
      let output = queue.appendingPathComponent(".encoding.mp4")
      let paused = encodingPaused
      let layer = try layerToBurn(poster)
      defer { try? fm.removeItem(at: output) }
      try await Task.detached(priority: .background) {
        try await encodeCloudVideo(source, layer: layer, to: output, paused: paused)
      }.value
      guard let info = readVideoInfo(videoSidecars(poster)[1]) else { throw CocoaError(.fileReadCorruptFile) }
      guard let mp4 = try? boundedData(output, max: CloudAttachment.videoLimit) else {
        return LF("cloud.uploads.videoTooLarge", index)
      }
      let made = try videoAttachments(
        mp4, cloud: true, poster: poster, info: info, elements: try? Data(contentsOf: videoElementsSidecar(poster)),
        index: index, in: directory)
      try updateVideoJob(directory) { $0.attachments = ($0.attachments ?? []).filter { $0.index != index } + made }
      job.attachments = made
    }
    // The account may have changed while encoding; the result waits in the job.
    guard belongs(job.endpoint, job.ownerID), let c = connection, let endpoint = CloudEndpoint(c.endpoint) else {
      throw URLError(.notConnectedToInternet)
    }
    job.attachments = job.attachments?.filter { $0.index == index }
    return try await uploadAttachments(directory, job, endpoint: endpoint, token: c.token)[index]
  }
}
