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
    note = Self.normalizedAttachments(note, path: path)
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
  static func normalizedAttachments(_ source: RemoteNote, path: String) -> RemoteNote {
    var note = source
    note.images = note.images.map { image in
      var copy = image
      let valid = (image.attachments ?? []).filter {
        CloudAttachment.validKind($0.kind)
          && (1...CloudAttachment(index: 1, kind: $0.kind, bytes: 0, sha256: "").sizeLimit).contains($0.bytes)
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
  /// Downloads context attachments and checks size and hash; the result is screenshot index → kind → data.
  @MainActor func contextAttachments(_ note: RemoteNote, topic: Topic, endpoint: CloudEndpoint, token: String)
    async throws -> [Int: [String: Data]]
  {
    var result: [Int: [String: Data]] = [:]
    for image in note.images {
      for item in image.attachments ?? [] {
        guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
        // A missing or damaged attachment does not block downloading the session; a temporary error retries it later.
        let data: Data
        do {
          data = try await request(
            endpoint, item.path, token, CloudAttachment(index: 1, kind: item.kind, bytes: 0, sha256: "").sizeLimit + 1)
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
  private func keptVideos(_ id: UUID) -> URL {
    keptVideosDirectory(besides: file).appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
  }
  /// Originals recorded on this Mac wait for the session's images; the session is then rendered again.
  func hasKeptVideos(_ id: UUID) -> Bool {
    !unplacedVideos.contains(id) && fm.fileExists(atPath: keptVideos(id).path)
  }
  /// Places kept originals (ADR 0009) next to their images, over an earlier download of the cloud version too, and takes
  /// them out of `files`: sync then never overwrites or deletes them. A video that exists only on this Mac is added to
  /// `contexts` for rendering. Images are matched by index and hash, after a change of order by hash.
  func placeKeptVideos(
    _ id: UUID, shas: [String], names: [String], assets: URL, files: inout [String: String],
    contexts: inout [Int: [String: Data]]
  ) throws {
    let folder = keptVideos(id)
    var kept = Set(
      ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".png.mp4") }.map {
        String($0.dropLast(4))
      })
    for (position, (name, sha)) in zip(names, shas).enumerated() {
      let targets = assetVideoFiles(assets, name)
      let keys = targets.map { "assets/" + $0.lastPathComponent }
      if let poster = kept.contains("\(position + 1)-\(sha).png")
        ? "\(position + 1)-\(sha).png" : kept.sorted().first(where: { $0.hasSuffix("-\(sha).png") })
      {
        kept.remove(poster)
        let sources = videoSidecars(folder.appendingPathComponent(poster))
        // A file sync did not write stays (a moved local folder still has its original).
        if fm.fileExists(atPath: targets[0].path), files[keys[0]] == nil || files[keys[0]] != fileHash(targets[0]) {
          for source in sources where fm.fileExists(atPath: source.path) { try fm.removeItem(at: source) }
        } else {
          // The MP4 last: after an interruption the next pass places it again.
          for (source, target, key) in zip(zip(sources, targets), keys).map({ ($0.0, $0.1, $1) }).reversed()
          where fm.fileExists(atPath: source.path) {
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.moveItem(at: source, to: target)
            files[key] = nil
          }
        }
      }
      let side = contexts[position + 1] ?? [:]
      if side["video"] == nil, side["video.keep"] == nil, files[keys[0]] == nil,
        fm.fileExists(atPath: targets[0].path), let info = readVideoInfo(targets[1])
      {
        contexts[position + 1, default: [:]]["video.keep"] = Data()
        contexts[position + 1]?["video.json"] = try JSONEncoder().encode(info)
      }
    }
    if !kept.isEmpty { unplacedVideos.insert(id) } else { try? fm.removeItem(at: folder) }
  }
  /// Writes attachments next to the images in assets/ (`<name>.context.json`, `<name>.har`, `<name>.elements.json`)
  /// and returns their hashes for the session index.
  func writeContextAttachments(
    _ contexts: [Int: [String: Data]], names: [String], assets: URL, prefix: String = "assets/",
    previous: [String: String] = [:]
  ) throws -> [String: String] {
    var files: [String: String] = [:]
    for (position, name) in names.enumerated() {
      for (kind, target) in zip(
        ["context", "har", "elements"],
        assetContextFiles(assets, name) + [assetElementsFile(assets, name)])
      {
        let key = prefix + target.lastPathComponent
        let current = fileHash(target)
        // Like the MP4: a locally changed or foreign attachment (another hash than at the last download) is neither overwritten nor deleted.
        let edited = fm.fileExists(atPath: target.path) && (previous[key] == nil || current != previous[key])
        if let data = contexts[position + 1]?[kind] {
          if current == sessionFingerprint(data) {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
          } else if edited {
            if let hash = previous[key] { files[key] = hash }
            continue
          } else {
            try replaceFile(target, with: data, in: assets)
          }
          files[key] = sessionFingerprint(data)
          // Delete only an unchanged attachment downloaded earlier from the cloud; a local file stays.
        } else if previous[key] != nil, fm.fileExists(atPath: target.path), !edited {
          try fm.removeItem(at: target)
        }
      }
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
        if fileHash(video[0]) != sessionFingerprint(mp4) { try replaceFile(video[0], with: mp4, in: assets) }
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
