import Foundation

// Videos of sessions already in the cloud (ADR 0009, contract 1, 2 and 7). A web that publishes `data.video` takes them in
// parts with the annotation layer; an older one a single PUT up to 60.5 s and 16 MiB with the annotations burned in.
extension CloudLibrary {
  /// The cloud version with the annotations drawn in, only for an old web.
  private func burnedVersion(_ poster: URL) -> URL {
    videoCloudVersion(poster).deletingLastPathComponent().appendingPathComponent("burned.mp4")
  }
  /// What goes to the web as it is: the cloud version, or an original the web takes. nil = it has to be computed first.
  private func readyVideo(_ poster: URL, burn: Bool, web: CloudVideoLimits) -> URL? {
    let made = burn ? burnedVersion(poster) : videoCloudVersion(poster)
    if fm.fileExists(atPath: made.path) { return made }
    let original = videoSidecars(poster)[0]
    if burn || needsCloudVersion(original) || (web.chunked && fileBytes(original) > web.maxBytes) { return nil }
    return original
  }
  private func fileBytes(_ url: URL) -> Int { (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
  /// Why the web's limits rule the video out; nil also when only its cloud version will tell.
  func videoRefusal(_ poster: URL, _ info: VideoInfo, burn: Bool, web: CloudVideoLimits, index: Int) -> String? {
    let ready = readyVideo(poster, burn: burn, web: web)
    let size = ready == videoSidecars(poster)[0] ? (info.width, info.height) : cloudSize(info)
    guard
      info.durationMs > web.maxDurationMs || max(size.0, size.1) > web.maxSide
        || ready.map(fileBytes) ?? 0 > web.maxBytes
    else { return nil }
    guard web.chunked else { return LF("cloud.uploads.videoTooLarge", index) }
    return LF(
      "cloud.uploads.videoOverLimits", index, videoDuration(web.maxDurationMs),
      ByteCountFormatter.string(fromByteCount: Int64(web.maxBytes), countStyle: .binary))
  }
  private func cloudSize(_ info: VideoInfo) -> (width: Int, height: Int) {
    recordingSize(width: Double(info.width), height: Double(info.height))
  }
  private func videoKey(_ directory: URL, _ index: Int) -> String { "video:\(directory.lastPathComponent):\(index)" }

  // MARK: Announcement

  /// Tells the web which videos will still come, so that it does not show their posters as screenshots.
  @MainActor func announceVideos(endpoint: CloudEndpoint, token: String) async {
    guard webVideo?.pending == true else { return }
    for (directory, job) in videoJobs()
    where belongs(job.endpoint, job.ownerID) && !stopped(job.manifest.folder_id, job.sessionID) {
      for index in job.pendingVideos ?? [] {
        let key = videoKey(directory, index)
        /// False = sent, refused or stopped while a request ran.
        func waits() -> Bool {
          refusedVideos[key] == nil && readJob(directory, strict: false)?.pendingVideos?.contains(index) == true
        }
        guard !announcedVideos.contains(key), waits(),
          await markVideo(index, job, "PUT", endpoint: endpoint, token: token)
        else { continue }
        // The DELETE of a video that ended meanwhile may have come before this mark.
        if waits() { announcedVideos.insert(key) } else { await withdrawVideo(index, directory, job) }
      }
    }
  }
  /// The video will not come. shortcut: a failed request is not repeated, the web drops the mark after 72 hours.
  @MainActor private func withdrawVideo(_ index: Int, _ directory: URL, _ job: CloudJob) async {
    announcedVideos.remove(videoKey(directory, index))
    guard webVideo?.pending == true, belongs(job.endpoint, job.ownerID), let c = connection,
      let endpoint = CloudEndpoint(c.endpoint)
    else { return }
    await markVideo(index, job, "DELETE", endpoint: endpoint, token: c.token)
  }
  /// The item is given by the hash of its image, its position may have changed. An error never holds up the video.
  @discardableResult @MainActor private func markVideo(
    _ index: Int, _ job: CloudJob, _ method: String, endpoint: CloudEndpoint, token: String
  ) async -> Bool {
    guard let sha = job.manifest.images.first(where: { $0.index == index })?.sha256 else { return false }
    let path = "/api/v1/sessions/\(job.sessionID.uuidString.lowercased())/pending-videos/\(sha)"
    do {
      _ = try await CloudTransport.shared.request(endpoint, path, method: method, token: token)
      return true
    } catch {
      stateLog.error("video mark failed: \(error.localizedDescription, privacy: .private)")
      return false
    }
  }

  // MARK: Two lanes

  /// Sends what is ready and has the rest computed; started after a queue pass and by the periodic refresh.
  @MainActor func sendPendingVideos() {
    guard videoTask == nil, !needsRepair,
      videoJobs().contains(where: { directory, job in
        belongs(job.endpoint, job.ownerID)
          && ((job.pendingVideos ?? []) + (job.heldVideos ?? [])).contains { !deferred(videoKey(directory, $0)) }
      })
    else { return }
    videoTask = Task { @MainActor in
      await sendReadyVideos()
      videoTask = nil
      didChange?()
    }
  }
  @MainActor private func sendReadyVideos() async {
    guard let c = connection, let owner = c.ownerID, let endpoint = CloudEndpoint(c.endpoint) else { return }
    if !webVideoIsFresh {
      do {
        let me = try APIEnvelope<CloudOwner>.decode(
          await CloudTransport.shared.request(endpoint, "/api/v1/me", token: c.token))
        guard me.id == owner, connection?.token == c.token else { return }
        readWeb(me)
      } catch {
        // Without the limits nothing is sent or given up; the next refresh asks again.
        if (error as? CloudFailure)?.status == 401 { markRevoked(token: c.token) }
        return
      }
    }
    for directory in videoEntries() {
      guard let job = readJob(directory, strict: false), belongs(job.endpoint, job.ownerID) else { continue }
      do {
        if stopped(job.manifest.folder_id, job.sessionID) {
          try stopVideos(directory, job)
          for index in job.pendingVideos ?? [] { await withdrawVideo(index, directory, job) }
        } else if webVideo?.chunked == true, job.heldVideos != nil {
          try releaseHeldVideos(directory, job)
          await dropGoneMarker(directory, endpoint: endpoint, token: c.token)
        }
      } catch { lastError = Self.unparkedReason(job.manifest.title, error) }
    }
    await announceVideos(endpoint: endpoint, token: c.token)
    encodePendingVideos()
    var tried = Set<String>()
    while let (directory, index) = nextVideo(ready: true, except: tried) {
      tried.insert(videoKey(directory, index))
      guard await attempt(index, directory, { try await self.sendVideo(index, directory) }) else { return }
      didChange?()
    }
    // A video whose changed annotations turned out to need the whole of it.
    encodePendingVideos()
  }
  @MainActor private func encodePendingVideos() {
    guard encodeTask == nil, nextVideo(ready: false, except: []) != nil else { return }
    encodeTask = Task { @MainActor in
      var tried = Set<String>()
      while let (directory, index) = nextVideo(ready: false, except: tried) {
        tried.insert(videoKey(directory, index))
        _ = await attempt(index, directory) {
          try await self.encodeVideo(index, directory)
          return .waits
        }
        sendPendingVideos()
        didChange?()
      }
      encodeTask = nil
      sendPendingVideos()
    }
  }
  @MainActor private func nextVideo(ready: Bool, except tried: Set<String>) -> (URL, Int)? {
    guard let web = webVideo else { return nil }
    for (directory, job) in videoJobs()
    where belongs(job.endpoint, job.ownerID) && !stopped(job.manifest.folder_id, job.sessionID) {
      for index in job.pendingVideos ?? [] {
        let key = videoKey(directory, index)
        if tried.contains(key) || refusedVideos[key] != nil || deferred(key) { continue }
        if isReady(index, directory, job, web) == ready { return (directory, index) }
      }
    }
    return nil
  }
  /// Also ready: a video over the limits or unreadable (to be refused), and one with changed annotations, which goes
  /// without its MP4.
  private func isReady(_ index: Int, _ directory: URL, _ job: CloudJob, _ web: CloudVideoLimits) -> Bool {
    let poster = jobVideo(directory, index)
    let burn = burnsLayer(poster, web)
    return readyVideo(poster, burn: burn, web: web) != nil || (web.chunked && job.layerEdits?[index] != nil)
      || readVideoInfo(videoSidecars(poster)[1]).map {
        videoRefusal(poster, $0, burn: burn, web: web, index: index) != nil
      } != false
  }
  private func burnsLayer(_ poster: URL, _ web: CloudVideoLimits) -> Bool {
    !web.chunked && hasDrawnAnnotations(videoLayer(poster))
  }

  // MARK: Results

  private enum Outcome {
    case sent
    /// The web does not take it; the reason for the user.
    /// `overLimits`: longer or larger than an old web takes; its own message says so.
    case refused(String, overLimits: Bool = false)
    /// The session or its item is not in the cloud any more.
    case gone(String)
    /// It goes on in the other lane.
    case waits
  }
  /// One step of one video. A bad one waits for its back-off or is given up and the others go on; false = offline or
  /// signed out, nothing else can be sent now.
  @MainActor private func attempt(_ index: Int, _ directory: URL, _ step: () async throws -> Outcome) async -> Bool {
    let key = videoKey(directory, index)
    do {
      let outcome: Outcome
      do { outcome = try await step() } catch {
        // Placed in the folder, saved from Parked or replaced by a newer edit meanwhile.
        guard fm.fileExists(atPath: directory.path) else { return true }
        let failure = error as? CloudFailure
        let message = LF("cloud.uploads.videoItemNotUploaded", index, failure?.message ?? error.localizedDescription)
        lastError = message
        if failure?.status == 401 {
          if let token = connection?.token { markRevoked(token: token) }
          return false
        }
        // Without a network it goes on as soon as the network is back.
        if error is URLError, Self.classify(error) == .stop { return false }
        if let failure, failure.isDeviceForbidden, let token = connection?.token { onDeviceForbidden?(token) }
        if let failure, failure.isQuota {
          if failureCount(key: key) == 0 { onQuotaFailure?(failure) }
          holdUnparked(failure.withMessage(failure.message, retryAfter: max(900, failure.retryAfter)), key: key)
          return true
        }
        // In the trash on the web: the video stays here, like one whose item is gone.
        let trashed = failure?.has(.sessionTrashed, .folderTrashed) == true
        let final =
          trashed || failure.map { [400, 403, 413, 415, 422].contains($0.status) && !$0.isDeviceForbidden } ?? false
        if !final { holdUnparked(error, key: key) }
        // An encoder or file error does not go away like a network one: three attempts.
        let ours = !(error is CloudFailure || error is URLError)
        guard final || (ours && failureCount(key: key) >= 3) else { return true }
        outcome = trashed ? .gone(message) : .refused(message)
      }
      let job = readJob(directory, strict: false)
      try finish(index, directory, outcome)
      switch outcome {
      case .refused, .gone: if let job { await withdrawVideo(index, directory, job) }
      case .sent, .waits: break
      }
    } catch {
      // Only the job's own files: a job that cannot be parked or written stays and is tried again.
      guard fm.fileExists(atPath: directory.path), let job = readJob(directory, strict: false) else { return true }
      holdUnparked(error, key: key)
      lastError = Self.unparkedReason(job.manifest.title, error)
    }
    return true
  }
  @MainActor private func finish(_ index: Int, _ directory: URL, _ outcome: Outcome) throws {
    let key = videoKey(directory, index)
    guard let job = readJob(directory, strict: false) else { return }
    var reason: String?
    var overLimits = false
    switch outcome {
    case .waits: return clearFailure(key)
    case .sent: break
    case .refused(let text, let over): (reason, overLimits) = (text, over)
    case .gone(let text): reason = job.originals == .nowhere ? text : nil
    }
    clearFailure(key)
    if let reason {
      // Stays pending in Parked, so that Try Again does not finish the job with the only copy.
      if job.originals == .nowhere {
        lastError = reason
        refusedVideos[key] = reason
        return try parkRefused(directory, job)
      }
      onVideoStaysLocal(index, job.manifest.title, overLimits && webVideo?.chunked != true ? nil : reason)
    }
    // An old web may take it later: `releaseHeldVideos`.
    let hold = reason != nil && webVideo?.chunked != true
    try updateVideoJob(directory) {
      $0.pendingVideos?.removeAll { $0 == index }
      $0.layerEdits?[index] = nil
      if hold { $0.heldVideos = ($0.heldVideos ?? []) + [index] }
    }
    // The cloud version has served; the original waits for its place.
    let versions = videoCloudVersion(jobVideo(directory, index)).deletingLastPathComponent()
    if !hold, fm.fileExists(atPath: versions.path) { try fm.removeItem(at: versions) }
    if job.originals == .nowhere, let left = readJob(directory, strict: false), left.pendingVideos?.isEmpty == false {
      return try parkRefused(directory, left)
    }
    try settle(directory)
  }
  /// The job goes to Parked once only its refused videos are left.
  private func parkRefused(_ directory: URL, _ job: CloudJob) throws {
    let keys = (job.pendingVideos ?? []).map { videoKey(directory, $0) }
    let reasons = keys.compactMap { refusedVideos[$0] }
    guard let reason = reasons.first, reasons.count == keys.count else { return }
    // Also when parking fails: the next pass refuses them again and tries once more.
    defer { for key in keys { refusedVideos[key] = nil } }
    try park(directory, job, reason: reason)
  }
  @MainActor private func stopVideos(_ directory: URL, _ job: CloudJob) throws {
    if job.holdsOriginals { return try park(directory, job, reason: Self.stoppedFailure.message) }
    guard let pending = job.pendingVideos, !pending.isEmpty else { return }
    try updateVideoJob(directory) {
      $0.heldVideos = ($0.heldVideos ?? []) + pending
      $0.pendingVideos = nil
    }
    try settle(directory)
  }
  /// The web publishes its limits: what an older one did not take is sent now. The marker has no files; the original with
  /// its layer is next to the image in the session's folder.
  @MainActor private func releaseHeldVideos(_ directory: URL, _ job: CloudJob) throws {
    var waiting: [Int] = []
    var found: [Int] = []
    for index in job.heldVideos ?? [] {
      let poster = jobVideo(directory, index)
      if fm.fileExists(atPath: videoSidecars(poster)[0].path) {
        found.append(index)
        continue
      }
      guard let image = job.manifest.images.first(where: { $0.index == index }) else { continue }
      switch savedVideo(job.sessionID, image.sha256) {
      case nil: waiting.append(index)
      // Deleted by the user, or the web already has a video there.
      case .gone: break
      case .files(let files):
        try fm.createDirectory(
          at: poster.deletingLastPathComponent(), withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        // The MP4 last: an unfinished copy is not taken for a video.
        for (source, copy) in zip(files, videoSidecars(poster)).reversed() {
          if fm.fileExists(atPath: copy.path) { try fm.removeItem(at: copy) }
          if fm.fileExists(atPath: source.path) { try fm.copyItem(at: source, to: copy) }
        }
        found.append(index)
      }
    }
    guard waiting != job.heldVideos else { return }
    try updateVideoJob(directory) {
      $0.heldVideos = waiting.isEmpty ? nil : waiting
      if !found.isEmpty { $0.pendingVideos = ($0.pendingVideos ?? []) + found }
    }
    try settle(directory)
  }

  /// The marker of a session that never arrived here, asked for with a growing back-off: deleted on the web, it goes.
  @MainActor private func dropGoneMarker(_ directory: URL, endpoint: CloudEndpoint, token: String) async {
    let key = videoKey(directory, 0)
    guard let job = readJob(directory, strict: false), job.heldVideos != nil, job.pendingVideos?.isEmpty != false,
      job.originals == .onDisk, !deferred(key)
    else { return }
    do {
      _ = try await CloudTransport.shared.request(
        endpoint, "/api/v1/sessions/" + job.sessionID.uuidString.lowercased(), token: token,
        limit: CloudTransport.jsonLimit)
      holdUnparked(URLError(.resourceUnavailable), key: key)
    } catch let failure as CloudFailure where failure.isConfirmedNotFound {
      clearFailure(key)
      bestEffort("video marker removal") { try fm.removeItem(at: directory) }
    } catch { holdUnparked(error, key: key) }
  }

  // MARK: Steps

  /// Computes the cloud version into the job; started over after a quit.
  @MainActor private func encodeVideo(_ index: Int, _ directory: URL) async throws {
    guard let web = webVideo else { return }
    let poster = jobVideo(directory, index)
    let burn = burnsLayer(poster, web)
    let source = videoSidecars(poster)[0]
    let output = queue.appendingPathComponent(".encoding.mp4")
    let pause = encodingPause
    var layer = burn ? try VideoLayer(poster: poster) : nil
    // Only annotations go into the video, never the rings.
    layer?.rings = nil
    defer { try? fm.removeItem(at: output) }
    try await Task.detached(priority: .background) {
      try await encodeCloudVideo(source, layer: layer, to: output, paused: { pause() != nil })
    }.value
    guard fm.fileExists(atPath: directory.path) else { return }
    let target = burn ? burnedVersion(poster) : videoCloudVersion(poster)
    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
    if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
    try fm.moveItem(at: output, to: target)
  }
  /// The item where it is now: deleting another image on the web moves the ones after it down.
  @MainActor private func locate(
    _ index: Int, _ job: CloudJob, endpoint: CloudEndpoint, token: String
  ) async throws -> RemoteNote.Image? {
    guard let sha = job.manifest.images.first(where: { $0.index == index })?.sha256 else { return nil }
    let path = "/api/v1/sessions/" + job.sessionID.uuidString.lowercased()
    let note: RemoteNote
    do {
      note = try APIEnvelope<RemoteNote>.decode(
        await CloudTransport.shared.request(endpoint, path, token: token, limit: CloudTransport.jsonLimit))
    } catch let failure as CloudFailure where failure.isConfirmedNotFound { return nil }
    for position in stride(from: min(index, note.images.count), to: 0, by: -1) {
      let image = note.images[position - 1]
      guard image.index == position, image.path == path + "/images/\(position)" else { throw CloudFailure.invalid }
      let data = try await CloudTransport.shared.request(
        endpoint, image.path, token: token, limit: CloudTransport.imageLimit)
      if sessionFingerprint(data) == sha { return image }
    }
    return nil
  }
  @MainActor private func sendVideo(_ index: Int, _ directory: URL) async throws -> Outcome {
    var second = false
    var turnedOff = 0
    while true {
      do { return try await sendVideoOnce(index, directory) } catch is PageDataTurnedOff where turnedOff < 3 {
        turnedOff += 1
      } catch let failure as CloudFailure
        where !second && (failure.isConfirmedNotFound || failure.has(.jobConflict))
      {
        // The upload expired, the item moved or its video changed: once more from its current state.
        second = true
      }
    }
  }
  @MainActor private func sendVideoOnce(_ index: Int, _ directory: URL) async throws -> Outcome {
    guard let job = readJob(directory, strict: false) else { throw CocoaError(.fileReadCorruptFile) }
    // The account may have changed meanwhile; the result waits in the job.
    guard belongs(job.endpoint, job.ownerID), let c = connection, let endpoint = CloudEndpoint(c.endpoint),
      let web = webVideo
    else { throw URLError(.notConnectedToInternet) }
    let poster = jobVideo(directory, index)
    guard let info = readVideoInfo(videoSidecars(poster)[1]) else { throw CocoaError(.fileReadCorruptFile) }
    let burn = burnsLayer(poster, web)
    let refusal = videoRefusal(poster, info, burn: burn, web: web, index: index)
    if job.layerEdits?[index] == nil, let refusal { return .refused(refusal, overLimits: true) }
    guard let item = try await locate(index, job, endpoint: endpoint, token: c.token) else {
      return .gone(
        LF("cloud.uploads.videoItemNotUploaded", index, CloudTransport.message(.notFound, status: 404)))
    }
    var known = item.attachments ?? []
    let path = "/api/v1/sessions/\(job.sessionID.uuidString.lowercased())/attachments/\(item.index)/"
    let staging = queue.appendingPathComponent(".sending", isDirectory: true)
    if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
    try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: staging) }

    if let edit = job.layerEdits?[index] {
      if web.chunked, let there = known.first(where: { $0.kind == "video" }), let media = there.media,
        let width = media.width, let height = media.height, let duration = media.duration_ms,
        // Annotations sent to an old web are burned into its video.
        !edit || known.contains(where: { $0.kind == "annotations" })
      {
        let video = SentVideo(sha256: there.sha256, width: width, height: height, durationMs: duration)
        try await sendSides(
          index, poster, info, video, job, item, endpoint: endpoint, token: c.token, web: web, edit: true, in: staging)
        return .sent
      }
      // The web needs the whole video. The layer it has is from before the edit (an unfinished upload) and goes first, while
      // the job is still an edit: a plain upload leaves it there, it could be another Mac's.
      if let there = known.first(where: { $0.kind == "video" }) {
        for kind in ["overlay", "elements", "annotations"] where known.contains(where: { $0.kind == kind }) {
          _ = try await CloudTransport.shared.request(
            endpoint, path + kind, method: "DELETE", token: c.token, headers: ["x-video-sha256": there.sha256])
          known.removeAll { $0.kind == kind }
        }
      }
      try updateVideoJob(directory) { $0.layerEdits?[index] = nil }
      if let refusal { return .refused(refusal, overLimits: true) }
    }
    guard let file = readyVideo(poster, burn: burn, web: web) else { return .waits }
    let (bytes, hash) = try await Task.detached { try fileDigest(file, max: web.maxBytes) }.value
    let size = file == videoSidecars(poster)[0] ? (info.width, info.height) : cloudSize(info)
    let video = SentVideo(sha256: hash, width: size.0, height: size.1, durationMs: info.durationMs)
    if known.first(where: { $0.kind == "video" })?.sha256 != hash {
      if web.chunked {
        try await VideoPartsUpload(
          endpoint: endpoint, token: c.token, path: path + "video/uploads", file: file, bytes: bytes, sha256: hash,
          startedAtMs: info.startedAtMs,
          progress: {
            guard self.belongs(job.endpoint, job.ownerID), fm.fileExists(atPath: directory.path) else {
              throw URLError(.notConnectedToInternet)
            }
            // A slow network must not wait longer after each interruption while the upload advances.
            self.clearFailure(self.videoKey(directory, index))
          }, wait: videoWait
        ).run()
      } else {
        let attachment = CloudAttachment(
          index: index, kind: "video", bytes: bytes, sha256: hash, durationMs: info.durationMs, width: size.0,
          height: size.1, startedAtMs: info.startedAtMs)
        try fm.copyItem(at: file, to: staging.appendingPathComponent(attachment.filename))
        if let reason = try await upload(
          [attachment], staging, job, item, endpoint: endpoint, token: c.token, web: web)
        {
          return .refused(reason)
        }
      }
      // A new video took the attachments of the previous one with it.
      known = known.filter { $0.kind == "context" || $0.kind == "har" }
    }
    var current = item
    current.attachments = known
    try await sendSides(
      index, poster, info, video, job, current, endpoint: endpoint, token: c.token, web: web, in: staging)
    return .sent
  }
  /// Sends what is bound to the video. An `edit` of the annotations also deletes what the web has besides; an upload only
  /// what this job must take back, the rest may come from another Mac. A web that refuses the element positions, or the
  /// annotations bound to them by the key alone, gets those annotations in the picture.
  @MainActor private func sendSides(
    _ index: Int, _ poster: URL, _ info: VideoInfo, _ video: SentVideo, _ job: CloudJob, _ item: RemoteNote.Image,
    endpoint: CloudEndpoint, token: String, web: CloudVideoLimits, edit: Bool = false, in staging: URL
  ) async throws {
    let layer = ["overlay", "elements", "annotations"]
    var item = item
    func known(_ kind: String) -> Bool { item.attachments?.contains { $0.kind == kind } == true }
    /// The positions on the web are an earlier version of this job's, sent under another folder policy.
    func ownElements() async -> Bool {
      guard let there = item.attachments?.first(where: { $0.kind == "elements" })?.sha256 else { return false }
      return await Task.detached {
        pageDataVersions.contains { pageData, names in
          outgoingElements(poster, pageData: pageData, names: names).flatMap {
            cloudElements($0, from: (info.width, info.height), to: (video.width, video.height), limits: web)
          }.map(sessionFingerprint) == there
        }
      }.value
    }
    // Bound to the video: an item that moved meanwhile answers with a conflict, or 404 past the end of the session,
    // and is looked up again. A missing attachment is not an error.
    func delete(_ kind: String) async throws {
      _ = try await CloudTransport.shared.request(
        endpoint, "/api/v1/sessions/\(job.sessionID.uuidString.lowercased())/attachments/\(item.index)/\(kind)",
        method: "DELETE", token: token, headers: ["x-video-sha256": video.sha256])
    }
    var sides = try await sideAttachments(index, poster, info, video, job, web: web, in: staging)
    do {
      _ = try await upload(sides, staging, job, item, endpoint: endpoint, token: token, web: web)
    } catch let refused as PositionsRefused {
      // Sent just now or before, but nothing is bound to them any more.
      var stale = refused.kind == "annotations" || (edit && known("elements"))
      if !stale { stale = await ownElements() }
      if stale { try await delete("elements") }
      sides = try await sideAttachments(index, poster, info, video, job, web: web, positions: false, in: staging)
      // The first try may have replaced the layer the web had, so all of it goes again; the key frames are there.
      item.attachments?.removeAll { layer.contains($0.kind) }
      _ = try await upload(
        sides.filter { !$0.kind.hasPrefix("frame-") }, staging, job, item, endpoint: endpoint, token: token, web: web)
    }
    // Annotations go last: without them a retry would take the video for one with annotations burned in.
    for kind in layer where known(kind) && !sides.contains(where: { $0.kind == kind }) {
      var stale = edit || (kind == "overlay" && sides.contains { $0.kind == "annotations" })
      if !stale, kind == "elements" { stale = await ownElements() }
      if stale { try await delete(kind) }
    }
  }
  /// Only what the web does not have yet; returns why it refused the video.
  @MainActor private func upload(
    _ attachments: [CloudAttachment], _ staging: URL, _ job: CloudJob, _ item: RemoteNote.Image,
    endpoint: CloudEndpoint, token: String, web: CloudVideoLimits
  ) async throws -> String? {
    var part = job
    part.attachments = attachments
    return try await uploadAttachments(
      staging, part, endpoint: endpoint, token: token, web: web, position: item.index, known: item.attachments ?? []
    ).values.first
  }

  // MARK: Bound to the video

  private struct SentVideo {
    var sha256: String
    var width: Int, height: Int, durationMs: Int
  }
  /// Key frames, element positions and for a new web the annotation layer, in pixels of the video on the web. Written into
  /// `staging`; computed again for each attempt, always the same. Without `positions` the annotations bound to them are a
  /// part of the picture.
  @MainActor private func sideAttachments(
    _ index: Int, _ poster: URL, _ info: VideoInfo, _ video: SentVideo, _ job: CloudJob, web: CloudVideoLimits,
    positions: Bool = true, in staging: URL
  ) async throws -> [CloudAttachment] {
    // By the current folder policy: the user may have turned page elements or their texts off meanwhile.
    let pageData = cloudElementsAllowed(folder: job.manifest.folder_id)
    let names = cloudElementsAllowed(folder: job.manifest.folder_id, texts: true)
    return try await Task.detached {
      var result: [CloudAttachment] = []
      func add(_ kind: String, _ data: Data, ms: Int? = nil) throws {
        let item = CloudAttachment(
          index: index, kind: kind, bytes: data.count, sha256: sessionFingerprint(data), timestampMs: ms,
          video: video.sha256)
        try data.write(to: staging.appendingPathComponent(item.filename), options: .atomic)
        result.append(item)
      }
      let count = web.chunked ? min(web.maxFrames, RecordingLimits.frames(durationMs: video.durationMs)) : web.maxFrames
      for (offset, frame) in info.frames.prefix(count).enumerated() {
        guard
          let png = try? boundedData(
            videoSidecars(poster)[1].appendingPathComponent(frame.file), max: CloudAttachment.frameLimit)
        else { continue }
        try add("frame-\(offset + 1)", png, ms: min(frame.ms, video.durationMs))
      }
      // Element positions over the limit are left out; the annotations bound to them are then a part of the picture.
      let elements = (positions ? outgoingElements(poster, pageData: pageData, names: names) : nil).flatMap {
        cloudElements($0, from: (info.width, info.height), to: (video.width, video.height), limits: web)
      }
      if let elements { try add("elements", elements) }
      guard web.chunked, let files = try VideoLayerFiles.read(poster: poster) else { return result }
      var layer = try files.outgoing(poster, pageData: pageData, names: names, track: elements != nil).scaled(
        to: (video.width, video.height), track: elements.flatMap { try? VideoElementSidecar(data: $0) })
      if !web.clicks { layer = layer.withoutClicks }
      if let overlay = layer.overlay { try add("overlay", overlay) }
      if let annotations = try layer.annotations?.data() { try add("annotations", annotations) }
      return result
    }.value
  }
}

/// Where the original of a session's image is on this Mac.
enum SavedVideo {
  /// In the order of `assetVideoFiles`.
  case files([URL])
  /// The session is here, its video from this Mac is not.
  case gone
}
extension CloudFolders {
  /// nil = the session is not downloaded yet.
  func savedVideo(_ id: UUID, image sha: String) -> SavedVideo? {
    guard
      let record = SessionIndex.shared.all.first(where: {
        $0.isCloud && $0.id == id.uuidString.lowercased() && $0.trashed != true
      }), let base = record.base, let position = record.shas?.firstIndex(of: sha),
      record.images.indices.contains(position)
    else { return nil }
    let files = assetVideoFiles(
      fileURL(record, "assets", base: URL(fileURLWithPath: base)), record.images[position])
    return fm.fileExists(atPath: files[0].path) && record.files["assets/" + files[0].lastPathComponent] == nil
      ? .files(files) : .gone
  }
}
