import Foundation
import CryptoKit

extension CloudFolders {
  /// The rendering is current; a session without tags from version 4 looks the same and images are not downloaded again.
  static func renderCurrent(_ record: SessionRecord, _ note: RemoteNote, combined: Bool) -> Bool {
    // An issue with [ ] \ in the title or label is rendered again (version 6); without them the older rendering stays.
    let plainIssues =
      combined || (note.issues ?? []).allSatisfy { issueLabelSameAsV5($0.label) && titleSameAsV5($0.title ?? "") }
    guard plainIssues else { return record.render == cloudRenderVersion }
    return renderUpToDate(record.render, title: record.title, combined: combined)
      || (record.render == 4 && note.tags == nil && (combined || titleSameAsV5(record.title)))
  }
  func fetchNote(_ id: UUID, endpoint: CloudEndpoint, token: String) async throws -> (
    RemoteNote, RemoteNoteStamp?, String
  ) {
    let path = "/api/v1/sessions/" + id.uuidString.lowercased()
    let data = try await request(endpoint, path, token, CloudTransport.jsonLimit)
    var note = try APIEnvelope<RemoteNote>.decode(data)
    if note.comments?.isEmpty == true { note.comments = nil }
    if note.issues?.isEmpty == true { note.issues = nil }
    if note.tags?.isEmpty == true { note.tags = nil }
    note = Self.normalizedAttachments(note, path: path, web: downloadLimits)
    let stamp = try? APIEnvelope<RemoteNoteStamp>.decode(data)
    guard note.id == id, (1...30).contains(note.images.count), note.captions.count == note.images.count,
      note.images.enumerated().allSatisfy({
        $0.element.index == $0.offset + 1 && $0.element.path == path + "/images/\($0.offset+1)"
      })
    else { throw CloudFailure.invalid }
    return (
      note, stamp, SHA256.hash(data: try JSONEncoder.sorted.encode(note)).map { String(format: "%02x", $0) }.joined()
    )
  }
  func isCurrent(_ topic: Topic, token: String) -> Bool {
    currentConnection()?.token == token && account?.0 == currentConnection()?.ownerID && account?.1 == topic.cloudOrigin
      && records.contains(where: {
        matches($0, topic) && $0.folder == topic.folder && $0.unavailable != true && $0.remoteDeleted != true
      })
  }
  /// Valid context and video attachments; unknown or mismatched entries are dropped, an empty list is nil.
  static func normalizedAttachments(_ source: RemoteNote, path: String, web: CloudVideoLimits = .standard) -> RemoteNote
  {
    var note = source
    note.images = note.images.map { image in
      var copy = image
      let valid = (image.attachments ?? []).filter {
        CloudAttachment.validKind($0.kind)
          && (1...CloudAttachment.sizeLimit($0.kind, web)).contains($0.bytes)
          && $0.sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
          && $0.path == path + "/attachments/\(image.index)/\($0.kind)"
      }
      copy.attachments =
        valid.isEmpty
        ? nil
        : Array(Dictionary(valid.map { ($0.kind, $0) }, uniquingKeysWith: { a, _ in a }).values).sorted {
          $0.kind < $1.kind
        }
      return copy
    }
    return note
  }
  /// What the web may have: its published limits, but never less than step 1 of ADR 0009, also before they are read.
  var downloadLimits: CloudVideoLimits {
    var limits = CloudVideoLimits.standard
    if let web = outbox?.webVideo {
      limits.maxBytes = max(limits.maxBytes, web.maxBytes)
      limits.elementsMaxBytes = max(limits.elementsMaxBytes, web.elementsMaxBytes)
    }
    return limits
  }
  /// Downloads context attachments and checks size and hash; the result is screenshot index → kind → data.
  /// `record`, `shas`: what is on disk and the images now; a video whose original lies here is not downloaded.
  @MainActor func contextAttachments(
    _ note: RemoteNote, topic: Topic, endpoint: CloudEndpoint, token: String, record: SessionRecord? = nil,
    base: URL? = nil, shas: [String] = []
  ) async throws -> [Int: [String: Data]] {
    var result: [Int: [String: Data]] = [:]
    for image in note.images {
      let original =
        record.flatMap { localOriginal($0, base: base, shas: shas, position: image.index - 1) } == true
        || waitingOriginal(note.id, sha: shas.indices.contains(image.index - 1) ? shas[image.index - 1] : nil)
      for item in image.attachments ?? [] where !original || item.kind == "context" || item.kind == "har" {
        guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
        // A missing or damaged attachment does not block downloading the session; a temporary error retries it later.
        let data: Data
        do {
          data = try await request(
            endpoint, item.path, token, CloudAttachment.sizeLimit(item.kind, downloadLimits) + 1)
        }  // Only a verified API 404 skips the attachment; a bare 404 is transient, the session download retries.
        catch let failure as CloudFailure where failure.isConfirmedNotFound { continue }
        guard data.count == item.bytes, sessionFingerprint(data) == item.sha256 else { continue }
        result[image.index, default: [:]][item.kind] = data
      }
      // Video metadata as video.json in the frames folder (times from media).
      if result[image.index]?["video"] != nil,
        let json = remoteVideoInfo(image.attachments ?? [], downloaded: Set(result[image.index]?.keys.map { $0 } ?? []))
          .flatMap({ try? JSONEncoder().encode($0) })
      {
        result[image.index]?["video.json"] = json
      } else {
        result[image.index]?["video"] = nil
      }
      // The video is on the server but was not downloaded now: the local copy stays and the Markdown keeps linking to it.
      if result[image.index]?["video"] == nil, (image.attachments ?? []).contains(where: { $0.kind == "video" }) {
        result[image.index, default: [:]]["video.keep"] = Data()
        if let json = remoteVideoInfo(image.attachments ?? [], downloaded: []).flatMap({ try? JSONEncoder().encode($0) }
        ) {
          result[image.index]?["video.json"] = json
        }
      }
    }
    return result
  }
  /// Copies originals waiting in the outbox (ADR 0009) next to the images of a downloaded session, over an earlier
  /// download of the cloud version too, and takes them out of its record: sync then never overwrites or deletes them.
  /// Images are matched by index and hash, after a change of order by hash. The job keeps an original until it lies in
  /// the folder. True = the session has to be rendered again.
  @MainActor func placeOriginals(_ id: UUID, base: URL) async throws -> Bool {
    var changed = false
    for (directory, job) in outbox?.videoJobs() ?? [] where job.sessionID == id && job.originals == .keep {
      guard let found = SessionIndex.shared.cloud(id, base: base), found.trashed != true, let shas = found.shas else {
        break
      }
      let assets = fileURL(found, "assets", base: base)
      // An unreadable job throws: it must not look like one without originals.
      let waiting = try fm.contentsOfDirectory(atPath: jobVideo(directory, 1).deletingLastPathComponent().path)
      var missing = 0
      for image in job.manifest.images where waiting.contains("\(image.index).png.mp4") {
        guard
          let position = shas.indices.contains(image.index - 1) && shas[image.index - 1] == image.sha256
            ? image.index - 1 : shas.firstIndex(of: image.sha256), found.images.indices.contains(position)
        else {
          missing += 1
          continue
        }
        let name = found.images[position]
        let targets = assetVideoFiles(assets, name)
        let keys = targets.map { "assets/" + $0.lastPathComponent }
        // Element positions and the layer by the current folder policy, like the upload.
        let poster = jobVideo(directory, image.index)
        let outgoing = directory.appendingPathComponent("placing/\(image.index).png")
        defer { try? fm.removeItem(at: outgoing.deletingLastPathComponent()) }
        let pageData = cloudElementsAllowed(folder: job.manifest.folder_id)
        let names = cloudElementsAllowed(folder: job.manifest.folder_id, texts: true)
        try await Task.detached {
          try writeOutgoingSides(poster, pageData: pageData, names: names, to: outgoing)
        }.value
        guard
          try await placeOriginal(
            poster,
            videoSidecars(poster).prefix(2) + videoSidecars(outgoing)[2..<5] + [videoClicksFile(poster)], at: targets,
            downloaded: found.files[keys[0]],
            staging: assets.appendingPathComponent(".\(directory.lastPathComponent)-\(image.index)", isDirectory: true))
        else {
          missing += 1
          continue
        }
        // Read again: the copy may have taken minutes.
        guard var record = SessionIndex.shared.cloud(id, base: base) else {
          missing += 1
          break
        }
        for key in keys { record.files[key] = nil }
        record.render = nil
        SessionIndex.shared.put(record)
        changed = true
      }
      if missing == 0 {
        try outbox?.updateVideoJob(directory) {
          $0.originals = .onDisk
          $0.indexed = true
        }
        try outbox?.settle(directory)
      }
    }
    return changed
  }
  /// `downloaded`: hash of the MP4 sync wrote there. False = another file has the name; it stays.
  /// `staging` is named after the job, so what a crash left there is ours.
  @MainActor private func placeOriginal(
    _ poster: URL, _ sources: [URL], at targets: [URL], downloaded: String?, staging: URL
  ) async throws -> Bool {
    if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
    // On another volume the copy of a long recording takes minutes.
    let same = await Task.detached { fm.contentsEqual(atPath: sources[0].path, andPath: targets[0].path) }.value
    if same {
      // Its annotation layer may be missing there. Positions and a layer placed under another folder policy are
      // replaced by the current ones; other files stay.
      defer { try? fm.removeItem(at: staging) }
      return try await Task.detached {
        var changed: [(source: URL, target: URL)] = []
        var versions: [[URL]] = []
        for n in 2..<5 where !fm.contentsEqual(atPath: sources[n].path, andPath: targets[n].path) {
          let isLayer = n > 2
          let expected = fm.fileExists(atPath: sources[n].path)
          guard fm.fileExists(atPath: targets[n].path) else {
            if isLayer, expected { changed.append((sources[n], targets[n])) }
            continue
          }
          if versions.isEmpty {
            versions = try pageDataVersions.enumerated().map { index, version in
              let copy = staging.appendingPathComponent("\(index)/1.png")
              try writeOutgoingSides(poster, pageData: version.0, names: version.1, to: copy)
              return videoSidecars(copy)
            }
          }
          if versions.contains(where: { fm.contentsEqual(atPath: $0[n].path, andPath: targets[n].path) }) {
            changed.append((sources[n], targets[n]))
          } else if isLayer, expected {
            return false
          }
        }
        for (source, target) in changed {
          guard fm.fileExists(atPath: source.path) else {
            try fm.removeItem(at: target)
            continue
          }
          // Swapped in one step: an interruption leaves the old file, which the next pass replaces.
          let copy = staging.appendingPathComponent(target.lastPathComponent)
          try fm.createDirectory(at: staging, withIntermediateDirectories: true)
          try fm.copyItem(at: source, to: copy)
          if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: copy)
          } else {
            try fm.moveItem(at: copy, to: target)
          }
        }
        // The clicks stay on this Mac whatever the folder policy; a file already there stays.
        if fm.fileExists(atPath: sources[5].path), !fm.fileExists(atPath: targets[5].path) {
          try fm.copyItem(at: sources[5], to: targets[5])
        }
        return true
      }.value
    }
    func free() -> Bool {
      !fm.fileExists(atPath: targets[0].path) || (downloaded != nil && fileHash(targets[0]) == downloaded)
    }
    guard free() else { return false }
    defer { try? fm.removeItem(at: staging) }
    try await Task.detached {
      try fm.createDirectory(at: staging, withIntermediateDirectories: true)
      for (source, target) in zip(sources, targets) where fm.fileExists(atPath: source.path) {
        let copy = staging.appendingPathComponent(target.lastPathComponent)
        // Without the cloud version, which stays in the outbox.
        if source == sources[1] { try copyVideoFrames(source, to: copy) } else { try fm.copyItem(at: source, to: copy) }
      }
    }.value
    guard free() else { return false }
    // The MP4 last: after an interruption the next pass places it again.
    for target in targets.reversed() {
      let copy = staging.appendingPathComponent(target.lastPathComponent)
      guard fm.fileExists(atPath: copy.path) else { continue }
      if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
      try fm.moveItem(at: copy, to: target)
    }
    return true
  }
  /// The original recording lies next to the same image as on the web; the web's version of it and everything bound to
  /// it (key frames, positions, layer in its pixels) would only be downloaded and dropped.
  func localOriginal(_ record: SessionRecord, base: URL?, shas: [String], position: Int) -> Bool {
    guard let base, record.shas == shas, record.images.indices.contains(position) else { return false }
    let assets = fileURL(record, "assets", base: base)
    let video = assetVideoFiles(assets, record.images[position])[0]
    return record.files["assets/" + video.lastPathComponent] == nil && fm.fileExists(atPath: video.path)
      && fileHash(assets.appendingPathComponent(record.images[position])) == shas[position]
  }
  /// The original of an image is in the outbox, on its way next to the image (`placeOriginals`).
  func waitingOriginal(_ id: UUID, sha: String?) -> Bool {
    (outbox?.videoJobs() ?? []).contains { directory, job in
      job.sessionID == id && job.originals == .keep
        && job.manifest.images.contains {
          $0.sha256 == sha && fm.fileExists(atPath: videoSidecars(jobVideo(directory, $0.index))[0].path)
        }
    }
  }
  /// A video the web does not have is rendered like a downloaded one while it lies next to its image.
  func addLocalVideos(_ record: SessionRecord, base: URL, to contexts: inout [Int: [String: Data]]) {
    let assets = fileURL(record, "assets", base: base)
    for (position, name) in record.images.enumerated()
    where contexts[position + 1]?["video"] == nil && contexts[position + 1]?["video.keep"] == nil {
      let files = assetVideoFiles(assets, name)
      guard record.files["assets/" + files[0].lastPathComponent] == nil, fm.fileExists(atPath: files[0].path),
        let info = readVideoInfo(files[1]), let json = try? JSONEncoder().encode(info)
      else { continue }
      contexts[position + 1, default: [:]]["video.keep"] = Data()
      contexts[position + 1]?["video.json"] = json
    }
  }
  /// Writes attachments next to the images in assets/ (`<name>.context.json`, `<name>.har`, `<name>.elements.json` and
  /// the annotation layer) and returns their hashes for the session index.
  func writeContextAttachments(
    _ contexts: [Int: [String: Data]], names: [String], assets: URL, prefix: String = "assets/",
    previous: [String: String] = [:]
  ) throws -> [String: String] {
    var files: [String: String] = [:]
    for (position, name) in names.enumerated() {
      // Video: `<name>.mp4` and `<name>.frames/` (N.png + video.json) next to the poster.
      let video = assetVideoFiles(assets, name)
      let key = prefix + video[0].lastPathComponent
      // A locally changed MP4 (another hash than at the last download) is neither overwritten nor deleted.
      // A file too large to hash (`fileHash` nil) without a record is foreign too.
      let edited =
        fm.fileExists(atPath: video[0].path) && (previous[key] == nil || fileHash(video[0]) != previous[key])
      // A foreign MP4 without an index record is not taken over (sync never overwrites or deletes it).
      if edited {
        if let hash = previous[key] { files[key] = hash }
      } else if let mp4 = contexts[position + 1]?["video"], let json = contexts[position + 1]?["video.json"],
        let info = try? JSONDecoder().decode(VideoInfo.self, from: json)
      {
        if fileHash(video[0]) != sessionFingerprint(mp4) {
          // A layer or clicks left by a deleted original do not belong to the video from the web.
          for file in assetVideoLayer(assets, name).all + [assetClicksFile(assets, name)]
          where fm.fileExists(atPath: file.path) && previous[prefix + file.lastPathComponent] == nil {
            try recycle(file)
          }
          try replaceFile(video[0], with: mp4, in: assets)
        }
        // Frames are compared by content too; the same time and name do not mean the same image.
        let current = info.frames.allSatisfy { frame in
          (try? Data(contentsOf: video[1].appendingPathComponent(frame.file)))
            == contexts[position + 1]?["frame-" + frame.file.replacingOccurrences(of: ".png", with: "")]
        }
        if (try? Data(contentsOf: video[1].appendingPathComponent("video.json"))) != json || !current {
          let staging = assets.appendingPathComponent(".\(UUID().uuidString).frames", isDirectory: true)
          try fm.createDirectory(
            at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
          do {
            for frame in info.frames {
              guard let data = contexts[position + 1]?["frame-" + frame.file.replacingOccurrences(of: ".png", with: "")]
              else { continue }
              guard
                fm.createFile(
                  atPath: staging.appendingPathComponent(frame.file).path, contents: data,
                  attributes: [.posixPermissions: 0o600])
              else { throw CloudFailure.invalid }
            }
            guard
              fm.createFile(
                atPath: staging.appendingPathComponent("video.json").path, contents: json,
                attributes: [.posixPermissions: 0o600])
            else { throw CloudFailure.invalid }
            try? fm.removeItem(at: video[1])
            try fm.moveItem(at: staging, to: video[1])
          } catch {
            try? fm.removeItem(at: staging)
            throw error
          }
        }
        files[key] = sessionFingerprint(mp4)
      } else if let hash = previous[key] {
        if contexts[position + 1]?["video.keep"] != nil {
          if fm.fileExists(atPath: video[0].path) { files[key] = hash }
        } else {
          for url in video { try? fm.removeItem(at: url) }
        }
      }
      for (kind, target) in zip(
        ["context", "har", "elements", "overlay", "annotations"], assetContextFiles(assets, name) + video[2...])
      {
        let key = prefix + target.lastPathComponent
        // Positions and annotations from the web are in pixels of its version of the video; a local original has its own.
        if edited, video[2...].contains(target) {
          if let hash = previous[key], fm.fileExists(atPath: target.path) { files[key] = hash }
          continue
        }
        let current = fileHash(target)
        // Like the MP4: a locally changed or foreign attachment (another hash than at the last download) is neither overwritten nor deleted.
        let changed = fm.fileExists(atPath: target.path) && (previous[key] == nil || current != previous[key])
        if let data = contexts[position + 1]?[kind] {
          if current == sessionFingerprint(data) {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
          } else if changed {
            if let hash = previous[key] { files[key] = hash }
            continue
          } else {
            try replaceFile(target, with: data, in: assets)
          }
          files[key] = sessionFingerprint(data)
          // Delete only an unchanged attachment downloaded earlier from the cloud; a local file stays.
        } else if previous[key] != nil, fm.fileExists(atPath: target.path), !changed {
          try fm.removeItem(at: target)
        }
      }
    }
    return files
  }
  /// The file is created as 0600 right away and renamed into place.
  private func replaceFile(_ target: URL, with data: Data, in assets: URL) throws {
    let temporary = assets.appendingPathComponent(".\(UUID().uuidString).tmp")
    guard fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
      throw CloudFailure.invalid
    }
    guard rename(temporary.path, target.path) == 0 else {
      try? fm.removeItem(at: temporary)
      throw CloudFailure.invalid
    }
  }
  @MainActor func images(_ note: RemoteNote, topic: Topic, endpoint: CloudEndpoint, token: String) async throws
    -> [Data]
  {
    var total = 0
    var result: [Data] = []
    for image in note.images {
      guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
      let data = try await request(endpoint, image.path, token, CloudTransport.imageLimit)
      total += data.count
      guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
      guard total <= 100_000_000, data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
        throw CloudFailure.invalid
      }
      result.append(data)
    }
    return result
  }
}
