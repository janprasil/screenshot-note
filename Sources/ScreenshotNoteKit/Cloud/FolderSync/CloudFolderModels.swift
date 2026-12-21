import AppKit
import CryptoKit

let defaultCombinedTemplate = "# {folderName}\n\n{folderDescription}\n\n{sessions}\n"

var defaultCombinedFile: String { AppLanguage.current == "cs" ? "Screenshoty.md" : "Screenshots.md" }

struct CloudFolderRecord: Codable {
  let id: UUID
  var name: String
  let owner: UUID
  let origin: String
  var folder: String = ""
  var migratedLocalIDs: [String]? = nil
  // Settings from the server; older files do not have them.
  var revision: String? = nil
  var description: String? = nil
  var combined: Bool? = nil
  var combinedFile: String? = nil
  var markdownTemplate: String? = nil
  var combinedTemplate: String? = nil
  var commentTemplate: String? = nil
  var imageTemplate: String? = nil
  // The server knows item templates; otherwise they are not sent.
  var itemTemplates: Bool? = nil
  // The folder disappeared from the web and waits for the user's decision.
  var remoteDeleted: Bool? = nil
  // Local Mac setting, not sent to the server.
  var confirmLocalDeletes: Bool? = nil
  // Folder name the app named the local directory after; nil = the user chose the directory. Mac only.
  var namedAfter: String? = nil
  // Signed-in user; owner is the library (user or team). Older records have account = owner.
  var accountID: UUID? = nil
  var ownerKind: String? = nil
  var ownerName: String? = nil
  var role: String? = nil
  // The team disappeared from /me: the folder is hidden, mapping and files stay.
  var unavailable: Bool? = nil
  // AI title suggestion for a session without a title; the setting is on the server, an older server does not send it.
  var aiTitle: Bool? = nil
  // Default session title from the server; nil = inherited from the account.
  var defaultTitle: String? = nil
  // Local Mac state: the folder directory vanished, or the user detached it on this Mac.
  var missingRoot: Bool? = nil
  var detached: Bool? = nil
  // Sync ended on this Mac; a local folder took over the local files.
  var stopped: Bool? = nil
  // Subfolder tree and its revision from the server; an older server does not send them.
  var subfolders: [CloudSubfolder]? = nil
  var subfoldersRevision: String? = nil
  var account: UUID { accountID ?? owner }
  var isTeam: Bool { owner != account || ownerKind == LibraryKind.team.rawValue }
  enum CodingKeys: String, CodingKey {
    case id, name, owner, origin, folder, migratedLocalIDs, revision, description, combined, combinedFile,
      markdownTemplate, combinedTemplate, commentTemplate, imageTemplate, itemTemplates, remoteDeleted,
      confirmLocalDeletes, ownerKind, ownerName, role, unavailable, aiTitle, defaultTitle, missingRoot, detached,
      stopped, subfolders, subfoldersRevision
    case accountID = "account"
  }
  var topic: Topic {
    var value = Topic(
      id: "cloud:" + origin + ":" + owner.uuidString + ":" + id.uuidString, name: name, detail: description ?? "",
      folder: folder, combined: combined ?? false,
      combinedFile: combinedFile.flatMap { $0.isEmpty ? nil : $0 } ?? defaultCombinedFile,
      markdownTemplate: markdownTemplate, cloudFolderID: id, cloudOwnerID: owner, cloudOrigin: origin,
      combinedTemplate: combinedTemplate)
    value.confirmLocalDeletes = confirmLocalDeletes
    value.commentTemplate = commentTemplate
    value.imageTemplate = imageTemplate
    value.aiTitle = aiTitle
    value.defaultTitle = defaultTitle
    value.subfolders = subfolders
    if isTeam {
      value.cloudTeam = true
      value.cloudOwnerName = ownerName
      value.cloudRole = role
    }
    return value
  }
}

/// Session author; `id` is null for a deleted user.
struct CloudAuthor: Codable, Equatable {
  let id: UUID?
  let name: String?
}

struct RemoteNote: Codable, Equatable {
  let id: UUID
  let title: String
  let comment: String
  let template: String
  let captions: [String]
  struct Image: Codable, Equatable {
    let index: Int
    let path: String
    /// Browser context attachments; an empty list is nil so the fingerprint of sessions without context does not change.
    /// media: video {duration_ms,width,height}, frame {timestamp_ms}; context has none.
    struct Attachment: Codable, Equatable {
      struct Media: Codable, Equatable {
        var duration_ms: Int? = nil
        var width: Int? = nil
        var height: Int? = nil
        var timestamp_ms: Int? = nil
        var started_at_ms: Int64? = nil
      }
      let kind: String
      let bytes: Int
      let sha256: String
      let path: String
      var media: Media? = nil
    }
    var attachments: [Attachment]? = nil
  }
  var images: [Image]
  // Comments from the detail; an empty list is nil so the fingerprint of older sessions does not change.
  // image_index: image comment (1-based), nil = whole session; an older server does not send the field.
  struct Comment: Codable, Equatable {
    let author_name: String?
    let body: String
    let created_at: String?
    var image_index: Int? = nil
  }
  var comments: [Comment]? = nil
  // An older server does not send the author; nil does not change the session fingerprint.
  var author: CloudAuthor? = nil
  /// Issue link for {issues}; the server computes the label.
  struct Issue: Codable, Equatable {
    let url: String
    let label: String
    let title: String?
  }
  // Item templates from the folder (nil = built-in) and links; an older server does not send them.
  var comment_template: String? = nil
  var image_template: String? = nil
  var issues: [Issue]? = nil
  /// Tag from the session detail; only the label is kept, color and icon do not belong in .md and do not change the fingerprint.
  struct Tag: Codable, Equatable {
    let label: String
    init(label: String) { self.label = label }
    enum CodingKeys: String, CodingKey { case label }
  }
  // An empty list is nil so the fingerprint of sessions without tags does not change.
  var tags: [Tag]? = nil
  /// Valid tags from the server in order for {tags}.
  /// A waiting change from the queue is added so the .md shows merged tags.
  var markdownTags: [String] {
    let server = (tags ?? []).map(\.label).compactMap(validTagLabel)
    // Invalid labels from the server are skipped; waiting local ones stay until the server responds.
    return sortedTags(pendingTagChanges(id).reduce(server) { $1.applied(to: $0) })
  }
}

/// Waiting tag change of a session; replaceable in tests.
nonisolated(unsafe) var pendingTagChanges: (UUID) -> [CloudLibrary.TagChange] = { CloudLibrary.shared.queuedTags($0) }

/// Revision as a string, even when the server sends it as a number.
struct FlexibleString: Decodable {
  let value: String
  init(_ value: String) { self.value = value }
  init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if let text = try? c.decode(String.self) { value = text } else { value = String(try c.decode(Int64.self)) }
  }
}

/// Markdown of a cloud session without hidden markers; images by the given names in assets/.
/// Rendering is the same as the web export (lib/markdown.ts), plus browser context.
/// assets: with it, a video not downloaded now (video.keep) is rendered only when a local MP4 exists.
func cloudSessionBody(
  _ note: RemoteNote, images names: [String], contexts: [Int: [String: Data]] = [:], assets: URL? = nil,
  language: String = AppLanguage.current, timeZone: TimeZone = .current, fallbackTitle: String? = nil
) -> String {
  let comments = (note.comments ?? []).map {
    RemoteNote.Comment(
      author_name: $0.author_name, body: escapeServerMarkdown($0.body), created_at: $0.created_at,
      image_index: $0.image_index)
  }
  func list(_ items: [RemoteNote.Comment]) -> String {
    renderCommentList(items, template: note.comment_template, language: language, timeZone: timeZone)
  }
  // Downloaded context gets the same callout with links to assets/ as the local export.
  var items: [(number: Int, summary: ContextSummary, base: String, har: Bool)] = []
  let blocks = zip(names, note.captions.map { escapeServerMarkdown(stripAreas($0)) }).enumerated().map {
    (offset, pair) -> ImageBlock in
    var block = ImageBlock(
      name: pair.0, caption: pair.1, comments: list(comments.filter { $0.image_index == offset + 1 }))
    // Video with downloaded metadata (video.json from contextAttachments or from disk).
    let kept =
      contexts[offset + 1]?["video.keep"] != nil
      && assets.map { fm.fileExists(atPath: assetVideoFiles($0, pair.0)[0].path) } == true
    if contexts[offset + 1]?["video"] != nil || kept, let json = contexts[offset + 1]?["video.json"],
      let info = try? JSONDecoder().decode(VideoInfo.self, from: json)
    {
      block.videoMs = info.durationMs
    }
    let base = (pair.0 as NSString).deletingPathExtension
    let side = contexts[offset + 1]
    let har = side?["har"] != nil
    let summary = side?["context"].flatMap { ContextSummary($0) }
    // Annotations from the web are written after the Markdown; those of a recording from this Mac are already there.
    block.context =
      imageCallout(
        summary, base: base, har: har,
        annotations: block.videoMs != nil
          && (side?["annotations"] != nil || assets.map { hasVideoAnnotations($0, pair.0) } == true)) ?? block.context
    if let summary { items.append((offset + 1, summary, base, har)) }
    return block
  }
  // An image comment outside the image range (older data) stays with the session.
  let sessionComments = list(comments.filter { ($0.image_index ?? 0) < 1 || ($0.image_index ?? 0) > names.count })
  return renderSessionTemplate(
    note.template,
    title: titleWithoutLinks(
      note.title.isEmpty ? (fallbackTitle ?? DefaultTitle.global ?? builtInSessionTitle) : note.title),
    screenshots: renderImageBlocks(blocks, template: note.image_template), text: escapeServerMarkdown(note.comment),
    comments: sessionComments, author: titleWithoutLinks(note.author?.name ?? ""),
    context: sessionContextMarkdown(items), issues: renderIssueList(note.issues ?? []), tags: note.markdownTags)
}

/// Context saved in assets/ by screenshot number (for the combined file, which is assembled from disk).
func diskContexts(_ names: [String], assets: URL) -> [Int: [String: Data]] {
  var result: [Int: [String: Data]] = [:]
  for (offset, name) in names.enumerated() {
    let files = assetContextFiles(assets, name)
    let video = assetVideoFiles(assets, name)
    // Video only as a marker with metadata; the MP4 is not read into memory.
    if fm.fileExists(atPath: video[0].path), let info = readVideoInfo(video[1]),
      let json = try? JSONEncoder().encode(info)
    {
      result[offset + 1, default: [:]]["video"] = Data()
      result[offset + 1, default: [:]]["video.json"] = json
    }
    guard let context = try? boundedData(files[0], max: maxContextBytes) else { continue }
    result[offset + 1, default: [:]].merge(
      ["context": context].merging((try? boundedData(files[1], max: maxContextBytes)).map { ["har": $0] } ?? [:]) {
        a, _ in a
      }
    ) { a, _ in a }
  }
  return result
}
/// Body and metadata of an old downloaded file with markers.
func legacyCloudBody(_ text: String) -> (String, SessionMetadata)? {
  let expression = try! NSRegularExpression(
    pattern: "\\A<!-- screenshot-note:begin [^ \\n]+ -->\\n([\\s\\S]*)<!-- screenshot-note:v1 ([A-Za-z0-9+/=]+) -->\\n?"
  )
  let ns = text as NSString
  guard let match = expression.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
    let encoded = Data(base64Encoded: ns.substring(with: match.range(at: 2))),
    let metadata = try? JSONDecoder().decode(SessionMetadata.self, from: encoded)
  else { return nil }
  return (ns.substring(with: match.range(at: 1)), metadata)
}

/// Cloud session ID from the start of a saved block.
func cloudSessionID(_ original: String) -> UUID? {
  let prefix = "<!-- screenshot-note:begin "
  guard original.hasPrefix(prefix) else { return nil }
  return UUID(uuidString: String(original.dropFirst(prefix.count).prefix(36)))
}

/// Writes a generated copy (_cloud, _template); a hand-edited file is not overwritten and the copy gets the next free name.
@discardableResult func writeGeneratedCopy(_ data: Data, to url: URL) throws -> URL {
  let index = SessionIndex.shared
  let hash = sessionFingerprint(data)
  let parent = url.deletingLastPathComponent()
  let ext = url.pathExtension
  let stem = uniqueName(url.deletingPathExtension().lastPathComponent) { candidate in
    let file = parent.appendingPathComponent(candidate + "." + ext)
    guard let current = fileHash(file) else { return false }
    return current != hash && current != index.generated(file)
  }
  let target = parent.appendingPathComponent(stem + "." + ext)
  if fileHash(target) != hash { try data.write(to: target, options: .atomic) }
  index.setGenerated(target, hash)
  return target
}

func validCombinedFile(_ name: String) -> Bool {
  !name.isEmpty && URL(fileURLWithPath: name).lastPathComponent == name && !name.hasPrefix(".")
    && name.lowercased().hasSuffix(".md") && !name.contains("\0") && name.utf8.count <= 200
}

func renderCombinedTemplate(_ template: String, folderName: String, folderDescription: String, sessions: String)
  -> String
{
  let values = ["{folderName}": folderName, "{folderDescription}": folderDescription, "{sessions}": sessions]
  let output = fillPlaceholders(template, values)
  return output.hasSuffix("\n") ? output : output + "\n"
}

extension JSONEncoder {
  static var sorted: JSONEncoder {
    let value = JSONEncoder()
    value.outputFormatting = .sortedKeys
    return value
  }
}

extension Notification.Name {
  static let cloudFoldersChanged = Notification.Name("ScreenshotNoteCloudFoldersChanged")
  static let cloudConnectionActivated = Notification.Name("ScreenshotNoteCloudConnectionActivated")
}
