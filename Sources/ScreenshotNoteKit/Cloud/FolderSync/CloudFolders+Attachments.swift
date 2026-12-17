import Foundation
import CryptoKit

extension CloudFolders {
  /// Vykreslení je aktuální; relace bez štítků z verze 4 vypadá stejně a obrázky se znovu nestahují.
  static func renderCurrent(_ record: SessionRecord, _ note: RemoteNote, combined: Bool) -> Bool {
    // Issue s [ ] \ v názvu nebo štítku se vykreslí znovu (verze 6); bez nich zůstane starší vykreslení.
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
  /// Platné přílohy kontextu a videa; neznámé nebo nesedící záznamy se zahodí, prázdný seznam je nil.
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
  /// Stáhne přílohy kontextu a ověří velikost a hash; výsledek je index snímku → druh → data.
  @MainActor func contextAttachments(_ note: RemoteNote, topic: Topic, endpoint: CloudEndpoint, token: String)
    async throws -> [Int: [String: Data]]
  {
    var result: [Int: [String: Data]] = [:]
    for image in note.images {
      for item in image.attachments ?? [] {
        guard isCurrent(topic, token: token) else { throw CloudFailure.invalid }
        // Chybějící nebo poškozená příloha neblokuje stažení relace; dočasná chyba ho zopakuje později.
        let data: Data
        do {
          data = try await request(
            endpoint, item.path, token, CloudAttachment(index: 1, kind: item.kind, bytes: 0, sha256: "").sizeLimit + 1)
        }  // Přílohu bez náhrady přeskočí jen ověřená 404 z API; holá 404 je přechodná a stažení relace se zopakuje.
        catch let failure as CloudFailure where failure.isConfirmedNotFound { continue }
        guard data.count == item.bytes, sessionFingerprint(data) == item.sha256 else { continue }
        result[image.index, default: [:]][item.kind] = data
      }
      // Metadata videa jako video.json do složky snímků (časy z media).
      if result[image.index]?["video"] != nil,
        let json = remoteVideoInfo(image.attachments ?? [], downloaded: Set(result[image.index]?.keys.map { $0 } ?? []))
          .flatMap({ try? JSONEncoder().encode($0) })
      {
        result[image.index]?["video.json"] = json
      } else {
        result[image.index]?["video"] = nil
      }
      // Video na serveru je, jen se teď nestáhlo: místní kopie zůstane a Markdown na ni dál odkazuje.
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
  /// Zapíše přílohy vedle obrázků v assets/ (`<název>.context.json`, `<název>.har`) a vrátí jejich hashe pro index relace.
  func writeContextAttachments(
    _ contexts: [Int: [String: Data]], names: [String], assets: URL, prefix: String = "assets/",
    previous: [String: String] = [:]
  ) throws -> [String: String] {
    var files: [String: String] = [:]
    for (position, name) in names.enumerated() {
      for (kind, target) in zip(["context", "har"], assetContextFiles(assets, name)) {
        let key = prefix + target.lastPathComponent
        if let data = contexts[position + 1]?[kind] {
          if fileHash(target) != sessionFingerprint(data) {
            // Soubor vzniká rovnou jako 0600 a přejmenuje se na místo.
            let temporary = assets.appendingPathComponent(".\(UUID().uuidString).tmp")
            guard fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
              throw CloudFailure.invalid
            }
            guard rename(temporary.path, target.path) == 0 else {
              try? fm.removeItem(at: temporary)
              throw CloudFailure.invalid
            }
          } else {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
          }
          files[key] = sessionFingerprint(data)
          // Smazat jen přílohu staženou dřív z cloudu; místní soubor zůstává.
        } else if previous[key] != nil, fm.fileExists(atPath: target.path) {
          try fm.removeItem(at: target)
        }
      }
      // Video: `<název>.mp4` a `<název>.frames/` (N.png + video.json) vedle posteru.
      let video = assetVideoFiles(assets, name)
      let key = prefix + video[0].lastPathComponent
      // Místně změněné MP4 (jiný hash než při posledním stažení) se nepřepíše ani nesmaže.
      let edited = fm.fileExists(atPath: video[0].path) && fileHash(video[0]) != previous[key]
      // Cizí MP4 bez záznamu v indexu se nepřebírá (sync ho nikdy nepřepíše ani nesmaže).
      if edited {
        if let hash = previous[key] { files[key] = hash }
      } else if let mp4 = contexts[position + 1]?["video"], let json = contexts[position + 1]?["video.json"],
        let info = try? JSONDecoder().decode(VideoInfo.self, from: json)
      {
        if fileHash(video[0]) != sessionFingerprint(mp4) { try replaceFile(video[0], with: mp4, in: assets) }
        // Snímky se porovnají i obsahem; stejný čas a název neznamená stejný obrázek.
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
  /// Soubor vzniká rovnou jako 0600 a přejmenuje se na místo.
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
