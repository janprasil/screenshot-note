import Foundation

// Changed annotations of a video that is already in the cloud (ADR 0009, contract 7): only the layer, the key frames and
// the caption go there again, the video does not.
extension CloudLibrary {
  /// Positions among the first `count` images whose video annotations changed. An old web has them burned into the
  /// video, so there a change is refused and the draft stays. Rings never go there; their switch alone is left out.
  func changedVideoLayers(_ draft: Draft, root: URL, count: Int) throws -> [Int] {
    let images = draft.images.prefix(count)
    guard webVideo?.chunked == false else {
      return images.indices.filter { videoLayerChanged(draft, images[$0], root: root) }
    }
    for image in images where try hasNewVideoAnnotations(draft, image, root: root) {
      throw CloudFailure(L("cloud.onlyAddNewScreenshots"))
    }
    return []
  }
  /// The job has a copy of the video too: the web may still need all of it (its video is waiting, or has older annotations
  /// burned in). It replaces what waits for the same item.
  func enqueueVideoLayers(
    _ positions: [Int], of draft: Draft, root: URL, sessionID: UUID, base shas: [String], title: String
  ) throws {
    guard !positions.isEmpty else { return }
    guard let c = connection, let owner = c.ownerID else { throw CloudFailure.invalid }
    let staging = queue.appendingPathComponent(".layers-" + sessionID.uuidString.lowercased(), isDirectory: true)
    if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
    try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: staging) }
    let older = videoJobs().filter {
      $0.1.sessionID == sessionID && $0.1.originals == .onDisk && belongs($0.1.endpoint, $0.1.ownerID)
    }
    /// Index of the same image in an older job.
    func index(_ job: CloudJob, _ position: Int) -> Int? {
      job.manifest.images.first {
        $0.sha256 == shas[position]
          && ((job.pendingVideos ?? []) + (job.heldVideos ?? [])).contains($0.index)
      }?.index
    }
    let policy = draft.topic?.effectiveContextPolicy
    var edits: [Int: Bool] = [:]
    for position in positions {
      let poster = root.appendingPathComponent(draft.images[position])
      let target = jobVideo(staging, position + 1)
      let elements = outgoingElements(poster, policy: policy)
      let layer = try VideoLayerFiles.read(poster: poster)?.outgoing(poster, policy: policy, track: elements != nil)
      try copyVideo(poster, elements: elements, layer: layer ?? VideoLayerFiles(), to: target, upload: true)
      let origin = URL(fileURLWithPath: draft.imageOrigins[draft.images[position]]!)
      edits[position + 1] = hasDrawnAnnotations(
        assetVideoLayer(origin.deletingLastPathComponent(), origin.lastPathComponent))
      for (directory, job) in older {
        guard let waiting = index(job, position) else { continue }
        if let edit = job.layerEdits?[waiting] { edits[position + 1] = edit }
        let made = videoCloudVersion(jobVideo(directory, waiting))
        if fm.fileExists(atPath: made.path), !fm.fileExists(atPath: videoCloudVersion(target).path) {
          try fm.createDirectory(
            at: videoCloudVersion(target).deletingLastPathComponent(), withIntermediateDirectories: true)
          try fm.copyItem(at: made, to: videoCloudVersion(target))
        }
      }
    }
    // Only the identity of the images counts; their texts go with the edit of the session.
    let job = CloudJob(
      schemaVersion: 2, endpoint: c.endpoint, ownerID: owner, sessionID: sessionID,
      manifest: CloudManifest(
        title: title, comment: "", configuration: "", template: "", captions: shas.map { _ in "" },
        images: shas.enumerated().map { .init(index: $0.offset + 1, bytes: 1, sha256: $0.element) },
        folder_id: draft.topic?.cloudFolderID), pendingVideos: positions.map { $0 + 1 }, originals: .onDisk,
      layerEdits: edits, indexed: true)
    guard job.manifest.valid else { throw CloudFailure.invalid }
    try JSONEncoder().encode(job).write(to: staging.appendingPathComponent("job.json"), options: .atomic)
    try fm.createDirectory(
      at: videosDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try fm.moveItem(at: staging, to: videosDirectory.appendingPathComponent(UUID().uuidString.lowercased()))
    for (directory, job) in older {
      let replaced = positions.compactMap { index(job, $0) }
      guard !replaced.isEmpty else { continue }
      try updateVideoJob(directory) {
        $0.pendingVideos?.removeAll(where: replaced.contains)
        $0.heldVideos?.removeAll(where: replaced.contains)
      }
      try settle(directory)
    }
    try saveVideoLayers(positions, of: draft, root: root, sessionID: sessionID)
    didChange?()
  }
}

/// Puts changed annotations next to the images of a downloaded cloud session. They leave its record: the next download
/// then neither overwrites them with what the web still has nor takes the session for edited.
func saveVideoLayers(_ positions: [Int], of draft: Draft, root: URL, sessionID: UUID) throws {
  let policy = draft.topic?.effectiveContextPolicy
  var names: [String] = []
  for position in positions {
    let poster = root.appendingPathComponent(draft.images[position])
    guard let origin = draft.imageOrigins[draft.images[position]].map({ URL(fileURLWithPath: $0) }) else { continue }
    let targets = assetVideoFiles(origin.deletingLastPathComponent(), origin.lastPathComponent)
    let elements = outgoingElements(poster, policy: policy)
    let layer = try VideoLayerFiles.read(poster: poster)?.outgoing(poster, policy: policy, track: elements != nil)
    let frames = targets[1].deletingLastPathComponent().appendingPathComponent(
      ".\(UUID().uuidString).frames", isDirectory: true)
    do {
      try copyVideoFrames(videoSidecars(poster)[1], to: frames)
      if fm.fileExists(atPath: targets[1].path) { try fm.removeItem(at: targets[1]) }
      try fm.moveItem(at: frames, to: targets[1])
    } catch {
      try? fm.removeItem(at: frames)
      throw error
    }
    // Removed with the page context.
    if draft.removedContexts?.contains(origin.lastPathComponent) == true, fm.fileExists(atPath: targets[2].path) {
      try fm.removeItem(at: targets[2])
    }
    // A downloaded video whose rings were switched off has its clicks only here.
    try copyVideoClicks(
      videoClicksFile(poster), to: assetClicksFile(origin.deletingLastPathComponent(), origin.lastPathComponent))
    // The layer last: until it is there the draft still counts as changed.
    try (layer ?? VideoLayerFiles()).write(
      to: assetVideoLayer(origin.deletingLastPathComponent(), origin.lastPathComponent))
    names += targets[2...].map { "assets/" + $0.lastPathComponent }
  }
  for var record in SessionIndex.shared.all where record.isCloud && record.id == sessionID.uuidString.lowercased() {
    for name in names { record.files[name] = nil }
    SessionIndex.shared.put(record)
  }
}
