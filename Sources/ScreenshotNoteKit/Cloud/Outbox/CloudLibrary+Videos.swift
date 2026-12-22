import Foundation

// Videos leave after their session, one by one in the background (ADR 0009, sent in `CloudLibrary+VideoSending.swift`).
// The original stays in the job until the download of its session places it next to the image.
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

/// What the folder policies can leave of page data in the files of a video, as `pageData` and `names`.
let pageDataVersions = [(true, true), (true, false), (false, false)]
/// Element positions and the annotation layer of a job's video by a folder policy, written next to `target`.
func writeOutgoingSides(_ poster: URL, pageData: Bool, names: Bool, to target: URL) throws {
  try fm.createDirectory(
    at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  let elements = outgoingElements(poster, pageData: pageData, names: names)
  if let elements,
    !fm.createFile(
      atPath: videoElementsSidecar(target).path, contents: elements, attributes: [.posixPermissions: 0o600])
  {
    throw CocoaError(.fileWriteUnknown)
  }
  try VideoLayerFiles.read(poster: poster)?.outgoing(
    poster, pageData: pageData, names: names, track: elements != nil
  ).write(to: videoLayer(target))
}

extension CloudLibrary {
  /// Copies the original with key frames, the outgoing element positions, the clicks and the annotation layer (nil = as it is next
  /// to `poster`); on APFS a clone without extra space. `upload`: also what only the upload needs, the cloud version and
  /// the look of the annotations.
  func copyVideo(
    _ poster: URL, elements: Data?, layer: VideoLayerFiles? = nil, to target: URL, upload: Bool = false
  ) throws {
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
    if fm.fileExists(atPath: from[5].path) { try fm.copyItem(at: from[5], to: to[5]) }
    if upload {
      for (source, copy) in [
        (videoCloudVersion(poster).deletingLastPathComponent(), videoCloudVersion(target).deletingLastPathComponent()),
        (annotationSidecar(poster), annotationSidecar(target)),
      ] where fm.fileExists(atPath: source.path) {
        if fm.fileExists(atPath: copy.path) { try fm.removeItem(at: copy) }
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
      // Its frames without the MP4: a video already sent whose original is missing.
      return job.pendingVideos?.contains(index) != true && job.heldVideos?.contains(index) != true
        && !fm.fileExists(atPath: videoSidecars(original)[1].path)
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
  var videosDirectory: URL { queue.appendingPathComponent(".videos", isDirectory: true) }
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
  /// as a marker (`heldVideos`): a web with the new limits gets it later (`releaseHeldVideos`).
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
}
