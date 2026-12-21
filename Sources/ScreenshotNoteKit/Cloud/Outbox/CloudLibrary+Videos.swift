import Foundation

/// Originals waiting for their session's download, `<session>/<index>-<poster sha256>.png.mp4` with key frames and
/// element positions; next to the outbox and the folder catalog in Application Support.
func keptVideosDirectory(besides file: URL) -> URL {
  file.deletingLastPathComponent().appendingPathComponent("Kept Videos", isDirectory: true)
}

// Until the upload in parts (ADR 0009) the web takes one PUT: H.264 up to 1920 px, 60.5 s and 16 MiB. The cloud version
// goes when it fits; the original stays on this Mac and is placed next to the downloaded session.
extension CloudJob {
  /// Where the original of a video in this job is besides the job itself.
  enum Original: String, Codable {
    /// Moved into the session's folder after the upload (`keepVideos`).
    case keep
    /// The session comes from a local folder whose files stay.
    case onDisk
    /// The folder has no directory on this Mac.
    case nowhere
  }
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
  /// Copies the original with key frames and the outgoing element positions; on APFS a clone without extra space.
  func copyVideo(_ poster: URL, elements: Data?, to target: URL) throws {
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
    // The MP4 last: an unfinished copy is not taken for a video.
    try fm.copyItem(at: from[0], to: to[0])
  }
  /// After the commit: originals go aside for the download; the job keeps its copy as the source of the cloud version.
  func keepVideos(_ job: CloudJob, _ directory: URL) throws {
    let folder = keptVideosDirectory(besides: queue).appendingPathComponent(job.sessionID.uuidString.lowercased())
    for image in job.manifest.images {
      let source = jobVideo(directory, image.index)
      guard fm.fileExists(atPath: videoSidecars(source)[0].path) else { continue }
      try copyVideo(
        source, elements: try? Data(contentsOf: videoElementsSidecar(source)),
        to: folder.appendingPathComponent("\(image.index)-\(image.sha256).png"))
    }
  }

  // Sessions already in the cloud with a video whose cloud version is still computed; outside the queue, so that they
  // block neither edits nor additions.
  private var videosDirectory: URL { queue.appendingPathComponent(".videos", isDirectory: true) }
  func videoJobs() -> [(URL, CloudJob)] {
    ((try? fm.contentsOfDirectory(at: videosDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))
      ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url in
        readJob(url, strict: false).map { (url, $0) }
      }
  }
  /// After the commit and the other attachments; the images of a session never change, so indexes stay valid.
  func setVideosAside(_ directory: URL, _ job: CloudJob) throws {
    var rest = job
    rest.attachments = nil
    try JSONEncoder().encode(rest).write(to: directory.appendingPathComponent("job.json"), options: .atomic)
    try fm.createDirectory(
      at: videosDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let name = uniqueName(directory.lastPathComponent) {
      fm.fileExists(atPath: self.videosDirectory.appendingPathComponent($0).path)
    }
    try fm.moveItem(at: directory, to: videosDirectory.appendingPathComponent(name))
  }
  /// Computes and sends missing cloud versions one by one; started after a queue pass and by the periodic refresh.
  @MainActor func sendPendingVideos() {
    guard videoTask == nil, !needsRepair, videoJobs().contains(where: { sendable($0.0, $0.1) }) else { return }
    videoTask = Task { @MainActor in
      for (directory, job) in videoJobs() where sendable(directory, job) {
        do { try await sendVideos(directory, job) } catch {
          // Offline, the server or the encoder; the next refresh tries again.
          NSLog("Cloud video not sent: %@", error.localizedDescription)
        }
      }
      videoTask = nil
    }
  }
  private func sendable(_ directory: URL, _ job: CloudJob) -> Bool {
    connection?.endpoint == job.endpoint && connection?.ownerID == job.ownerID
      && encodingAttempts[directory.lastPathComponent, default: 0] < 3
  }
  @MainActor private func sendVideos(_ directory: URL, _ original: CloudJob) async throws {
    var job = original
    func save() throws {
      try JSONEncoder().encode(job).write(to: directory.appendingPathComponent("job.json"), options: .atomic)
    }
    guard !stopped(job.manifest.folder_id, job.sessionID) else {
      return try finishVideos(directory, job, reason: Self.stoppedFailure.message)
    }
    var reason: String?
    for index in job.pendingVideos ?? [] {
      let poster = jobVideo(directory, index)
      let source = videoSidecars(poster)[0]
      let output = queue.appendingPathComponent(".encoding.mp4")
      let paused = encodingPaused
      defer { try? fm.removeItem(at: output) }
      do {
        try await Task.detached(priority: .background) {
          try await encodeCloudVideo(source, to: output, paused: paused)
        }.value
      } catch {
        encodingAttempts[directory.lastPathComponent, default: 0] += 1
        throw error
      }
      let elements = try? Data(contentsOf: videoElementsSidecar(poster))
      if let mp4 = try? boundedData(output, max: CloudAttachment.videoLimit),
        let info = readVideoInfo(videoSidecars(poster)[1])
      {
        job.attachments =
          (job.attachments ?? [])
          + (try videoAttachments(
            mp4, cloud: true, poster: poster, info: info, elements: elements, index: index, in: directory))
      } else {
        reason = LF("cloud.uploads.videoTooLarge", index)
        // Stays pending in Parked, so that Try Again does not finish the job with the only copy.
        if job.originals == .nowhere { continue }
        onVideoStaysLocal(index, job.manifest.title)
      }
      job.pendingVideos?.removeAll { $0 == index }
      try save()
    }
    // The account may have changed while encoding.
    guard let c = connection, sendable(directory, job), let endpoint = CloudEndpoint(c.endpoint) else { return }
    let rejected = try await uploadAttachments(directory, job, endpoint: endpoint, token: c.token)
    if let rejected { lastError = rejected }
    try finishVideos(directory, job, reason: rejected ?? reason)
  }
  /// Without another copy of the original an unsent video goes to Parked (Save Locally).
  private func finishVideos(_ directory: URL, _ job: CloudJob, reason: String?) throws {
    if let reason, job.originals == .nowhere {
      try park(directory, job, reason: reason)
    } else {
      try fm.removeItem(at: directory)
    }
    didChange?()
  }
}
