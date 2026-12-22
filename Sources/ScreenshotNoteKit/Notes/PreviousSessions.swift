import AppKit
import CryptoKit

struct PreviousSessionTarget: Codable, Equatable {
  var path: String
  var start: Int
  var length: Int
  var original: String
  var fingerprint: String
  var imported: [String: String] = [:]
  // Session ID from the index or from an old marker comment.
  var session: String? = nil
  var id: String { path + "#" + String(start) }
  var cacheKey: String { id + "@" + fingerprint }
}
struct PreviousSession {
  var target: PreviousSessionTarget
  var title: String
  var comment: String
  var images: [String]
  var modified: Date
  var section: Int
  var imageNotes: [String: String] = [:]
  // Tags from the {tags} line; empty without the line.
  var tags: [String] = []
  // Location in a subfolder "Folder › Subfolder"; nil in the root.
  var place: String? = nil
  // The title is the index value (for the cloud, raw text from the server), not text parsed from Markdown; it is not unescaped.
  var titleFromIndex = false
  // Text and captions are index values (the block matches the record fingerprint); they are not unescaped.
  var textFromIndex = false
  var display: String {
    [
      title, place, LF("common.screenshots", images.count), URL(fileURLWithPath: target.path).lastPathComponent,
      LF("common.section", section),
    ].compactMap { $0 }.joined(separator: " · ")
  }
}
/// Title, text, images, image captions and tags read from the block.
typealias ParsedSessionValues = (String, String, [String], [String: String], [String])
struct SessionMetadata: Codable {
  var title: String
  var comment: String
  var images: [String]
  var imageNotes: [String: String]
  var bodyLength: Int
  var bodyHash: String
  var sessionID: String
  var template: String
}
// Files from folders are read only up to a fixed limit; a huge file is skipped.
// Session Markdown: up to 30 captions of 1 MB each, the note, the template and markers.
let markdownReadLimit = 67_108_864
func boundedData(_ url: URL, max: Int) throws -> Data {
  let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
  guard values.isRegularFile == true, let size = values.fileSize, size <= max else {
    throw CloudFailure(L("notes.previous.fileTooLargeOrNotRegular"))
  }
  return try Data(contentsOf: url, options: .mappedIfSafe)
}
func sessionFingerprint(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
/// Part of a file that looks like a note but was not read as one (or a file that cannot be read).
struct UnreadPart {
  let file: URL
  /// First heading of the part; nil for a whole file.
  var heading: String? = nil
  var session: String? = nil
  let reason: TransferProblem.Reason
}
/// Cloud version the app wrote next to an edited file; it is not a note of its own.
func isCloudCopy(_ file: URL) -> Bool {
  guard file.deletingPathExtension().lastPathComponent.hasSuffix("_cloud"), let hash = fileHash(file) else {
    return false
  }
  let index = SessionIndex.shared
  return index.generated(file) == hash || index.all.contains { $0.cloudCopy == hash }
}
// Images named by the app: "2026-01-02 Title-1.png", "2026-01-02 Title-1 2.png" and older "<uuid>.png", "<uuid>/1.png".
private let appImageName =
  "^([0-9]{4}-[0-9]{2}-[0-9]{2} .*-[0-9]+( [0-9]+)?|[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}(/[0-9]{1,2})?)\\.png$"
/// Traces of notes outside the recognized blocks. The user's own text and images do not count: only a link in the form
/// or with a name the app writes, or the heading or an image of a session the index expects in the file.
/// `all` are the recognized sessions of the whole directory; the user may link their screenshots from own text.
private func unreadParts(_ file: URL, _ ns: NSString, among all: [PreviousSession], template: String?) -> [UnreadPart] {
  let recognized = all.filter { $0.target.path == file.path }
  let tagged = sessionTagIDs(file)
  let ranges = recognized.map { NSRange(location: $0.target.start, length: $0.target.length) }
  let linked = Set(all.flatMap(\.images))
  let segments = sessionSegments(ns)
  /// The text between recognized notes reads as a whole note, so it is a copy and not own text with a link.
  func isNote(_ location: Int) -> Bool {
    guard let whole = segments.first(where: { NSLocationInRange(location, $0) }) else { return false }
    let start = ranges.map(NSMaxRange).filter { $0 <= location }.reduce(whole.location, max)
    let end = ranges.map(\.location).filter { $0 > location }.reduce(NSMaxRange(whole), min)
    let segment = NSRange(location: start, length: end - start)
    return [template, defaultMarkdownTemplate].compactMap { $0 }.contains {
      fuzzyBlock($0, ns, segment: segment, anchor: nil) != nil
    }
  }
  let known = Set(recognized.compactMap { $0.target.session?.lowercased() })
  let expected = SessionIndex.shared.records(file: file).filter {
    $0.trashed != true && !known.contains($0.id.lowercased())
  }
  let assets = file.deletingLastPathComponent().appendingPathComponent("assets")
  func outside(_ location: Int) -> Bool { !ranges.contains { NSLocationInRange(location, $0) } }
  var traces: [(location: Int, session: String?, missing: Bool)] = []
  for match in imageLinks(ns as String) where outside(match.range.location) {
    let name = linkName(match, in: ns)
    guard !linked.contains(name) || isNote(match.range.location) else { continue }
    let record = expected.first { $0.images.contains(name) }
    let label = ns.substring(with: match.range)
    guard
      record != nil || match.range(at: 4).location != NSNotFound
        || label.range(of: "^!\\[Screenshot [0-9]+\\]\\(<assets/", options: .regularExpression) != nil
        || name.range(of: appImageName, options: .regularExpression) != nil
    else { continue }
    traces.append(
      (match.range.location, record?.id, !fm.fileExists(atPath: assets.appendingPathComponent(name).path)))
  }
  for record in expected where !record.heading.isEmpty && !traces.contains(where: { $0.session == record.id }) {
    var position = 0
    while position < ns.length {
      let found = ns.range(of: record.heading, range: NSRange(location: position, length: ns.length - position))
      guard found.location != NSNotFound else { break }
      position = NSMaxRange(found)
      let line = ns.lineRange(for: found)
      guard outside(found.location),
        ns.substring(with: line).trimmingCharacters(in: .newlines) == record.heading
      else { continue }
      traces.append((found.location, record.id, false))
      break
    }
  }
  // One report per section; a missing screenshot explains the section best.
  var result: [UnreadPart] = []
  for segment in traces.isEmpty ? [] : segments {
    let own = traces.filter { $0.location >= segment.location && $0.location <= NSMaxRange(segment) }
    guard let first = own.map(\.location).min() else { continue }
    let line = ns.lineRange(for: NSRange(location: first, length: 0))
    let before = NSRange(location: segment.location, length: NSMaxRange(line) - segment.location)
    let heading = ns.substring(with: before).components(separatedBy: "\n").last(where: {
      $0.hasPrefix("# ") && $0 != "# Screenshots" && $0 != "# Description"
    })
    result.append(
      UnreadPart(
        file: file, heading: heading.map { String($0.dropFirst(2)) },
        session: own.compactMap(\.session).first
          ?? (tagged.count == 1 && !known.contains(tagged[0].lowercased()) ? tagged[0] : nil),
        reason: own.contains(where: \.missing) ? .missingImage : .unrecognized))
  }
  return result
}
/// `unread` receives what looks like a note but is not in the result.
func previousSessions(in folder: URL, template fallback: String? = nil, unread: ((UnreadPart) -> Void)? = nil) throws
  -> [PreviousSession]
{
  guard fm.fileExists(atPath: folder.path) else { return [] }
  let files = try fm.contentsOfDirectory(
    at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
    options: [.skipsHiddenFiles]
  ).filter { $0.pathExtension.lowercased() == "md" }
  var result: [PreviousSession] = []
  // Files to check for unread parts once all sessions of the directory are known.
  var texts: [(URL, NSString)] = []
  let heading = try NSRegularExpression(pattern: "(?m)^# ([^\\n]+)\\n\\n## Screenshot\\n\\n")
  let metadataPattern = try NSRegularExpression(pattern: "<!-- screenshot-note:v1 ([A-Za-z0-9+/=]+) -->\\n?")
  let assets = folder.appendingPathComponent("assets")
  func available(_ images: [String]) -> Bool {
    !images.isEmpty
      && images.allSatisfy { safeAssetName($0) && fm.fileExists(atPath: assets.appendingPathComponent($0).path) }
  }
  for file in files {
    guard let data = try? boundedData(file, max: markdownReadLimit), let text = String(data: data, encoding: .utf8)
    else {
      // A directory or a symlink named .md is not a note.
      if let unread, (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile != false {
        unread(UnreadPart(file: file, reason: .unreadable))
      }
      continue
    }
    let ns = text as NSString
    let fingerprint = sessionFingerprint(data)
    var recognized: [NSRange] = []
    var known = Set<String>()
    let date =
      (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    func add(
      _ range: NSRange, _ id: String?, _ values: ParsedSessionValues, titleFromIndex: Bool = false,
      textFromIndex: Bool = false
    ) {
      recognized.append(range)
      if let id { known.insert(id) }
      result.append(
        PreviousSession(
          target: PreviousSessionTarget(
            path: file.path, start: range.location, length: range.length, original: ns.substring(with: range),
            fingerprint: fingerprint, session: id), title: values.0, comment: values.1, images: values.2,
          modified: date, section: recognized.count, imageNotes: values.3, tags: values.4,
          titleFromIndex: titleFromIndex, textFromIndex: textFromIndex))
    }
    // Older files with markers stay readable.
    for match in text.contains("<!-- screenshot-note:v1 ")
      ? metadataPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) : []
    {
      guard let encoded = Data(base64Encoded: ns.substring(with: match.range(at: 1))),
        let metadata = try? JSONDecoder().decode(SessionMetadata.self, from: encoded), metadata.bodyLength >= 0
      else { continue }
      let prefix = "<!-- screenshot-note:begin " + metadata.sessionID + " -->\n"
      let prefixRange = ns.range(
        of: prefix, options: .backwards, range: NSRange(location: 0, length: match.range.location))
      guard prefixRange.location != NSNotFound else { continue }
      let range = NSRange(location: prefixRange.location, length: NSMaxRange(match.range) - prefixRange.location)
      let body = ns.substring(
        with: NSRange(location: NSMaxRange(prefixRange), length: match.range.location - NSMaxRange(prefixRange)))
      var values: ParsedSessionValues = (metadata.title, metadata.comment, metadata.images, metadata.imageNotes, [])
      if sessionFingerprint(Data(body.utf8)) != metadata.bodyHash {
        guard let parsed = parsedSession(metadata.template, body) else { continue }
        values = parsed
      }
      guard available(values.2) else { continue }
      add(range, metadata.sessionID, values)
    }
    // Without a marker comment: index first, then xattr.
    let records = SessionIndex.shared.records(file: file).filter { $0.trashed != true && !known.contains($0.id) }.sorted
    { $0.start < $1.start }
    for record in records {
      guard var (range, values) = locateSession(record, in: ns, avoid: recognized), available(values.2) else {
        continue
      }
      // The block title matches the title from the server (an exact match returns the record values, otherwise both the older and new Markdown form):
      // the title is taken from the record, so a moved or locally edited block does not change the backslashes in the title.
      // An exact fingerprint match returns the record's stored (raw) values.
      let exact =
        range.length == record.length && sessionFingerprint(Data(ns.substring(with: range).utf8)) == record.hash
      let fromServer =
        exact
        || record.isCloud
          && [record.title, titleWithoutLinks(record.title), serverTitle(record.title)].contains(values.0)
      if fromServer { values.0 = record.title }
      add(range, record.id, values, titleFromIndex: fromServer, textFromIndex: exact)
    }
    let tagged = sessionTagIDs(file).filter { !known.contains($0) }
    if records.isEmpty, !tagged.isEmpty {
      let templates = [fallback, defaultMarkdownTemplate].compactMap { $0 }
      let segments = sessionSegments(ns)
      if tagged.count == 1, recognized.isEmpty {
        for template in templates {
          if let (range, values) = fuzzyBlock(
            template, ns, segment: NSRange(location: 0, length: ns.length), anchor: nil), available(values.2)
          {
            add(range, tagged[0], values)
            break
          }
        }
      } else if tagged.count == segments.count {
        for (id, segment) in zip(tagged, segments)
        where !recognized.contains(where: { NSIntersectionRange($0, segment).length > 0 }) {
          for template in templates {
            if let (range, values) = fuzzyBlock(template, ns, segment: segment, anchor: nil), available(values.2) {
              add(range, id, values)
              break
            }
          }
        }
      }
    }
    let matches = heading.matches(in: text, range: NSRange(location: 0, length: ns.length))
    for (i, match) in matches.enumerated() {
      if recognized.contains(where: { NSLocationInRange(match.range.location, $0) }) { continue }
      let next = i + 1 < matches.count ? matches[i + 1].range.location : ns.length
      let end = min(
        next, recognized.filter { $0.location > match.range.location }.map { $0.location }.min() ?? ns.length)
      var block = ns.substring(with: NSRange(location: match.range.location, length: end - match.range.location))
      if block.hasSuffix("\n\n---\n\n") { block.removeLast("\n\n---\n\n".count) }
      guard let split = block.range(of: "\n\n## (?:Komentář|Comment)\n\n", options: .regularExpression) else {
        continue
      }
      let screenshots = String(block[..<split.lowerBound])
      let screenshotNS = screenshots as NSString
      let imageNames = imageLinks(screenshots).map { linkName($0, in: screenshotNS) }
      guard !imageNames.isEmpty,
        imageNames.allSatisfy({
          !$0.contains("/") && !$0.contains("\\") && fm.fileExists(atPath: assets.appendingPathComponent($0).path)
        })
      else { continue }
      var comment = String(block[split.upperBound...])
      if comment.hasSuffix("\n") { comment.removeLast() }
      let title = ns.substring(with: match.range(at: 1))
      result.append(
        PreviousSession(
          target: PreviousSessionTarget(
            path: file.path, start: match.range.location, length: (block as NSString).length, original: block,
            fingerprint: fingerprint), title: title, comment: comment, images: imageNames, modified: date,
          section: i + 1))
    }
    if unread != nil, !isCloudCopy(file) { texts.append((file, ns)) }
  }
  if let unread {
    for (file, ns) in texts { unreadParts(file, ns, among: result, template: fallback).forEach(unread) }
  }
  return result.sorted {
    if $0.modified != $1.modified { return $0.modified > $1.modified }
    return $0.target.start > $1.target.start
  }
}
// Reads both formats: Obsidian ![[assets/x]] and standard ![alt](<assets/x>) or ![alt](assets/x).
// Video [![Video m:ss](<assets/x.png>)](<assets/x.mp4>) is one link with the poster name (group 5).
private let linkExpression = try! NSRegularExpression(
  pattern:
    "!\\[\\[assets/([^]\\n]+)\\]\\]|!\\[[^\\]\\n]*\\]\\(<assets/([^>\\n]+)>\\)|!\\[[^\\]\\n]*\\]\\(assets/([^)\\s]+)\\)|\\[!\\[(Video \\d+:\\d{2})\\]\\(<assets/([^>\\n]+)>\\)\\]\\(<assets/[^>\\n]+\\.mp4>\\)"
)
/// Links in the callout below an image: context, HAR and annotations of a video.
private let sidecarLinkExpression = try! NSRegularExpression(
  pattern: "\\]\\(<assets/([^>\\n]+)\\.(?:context\\.json|har|video-annotations\\.json)>\\)")
func imageLinks(_ text: String) -> [NSTextCheckingResult] {
  linkExpression.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
}
/// Image name from a found link, whatever the format.
func linkName(_ match: NSTextCheckingResult, in ns: NSString) -> String {
  for i in [1, 2, 3, 5] where match.range(at: i).location != NSNotFound {
    return ns.substring(with: match.range(at: i))
  }
  return ""
}
func imageLinkNames(_ text: String) -> [String] {
  let ns = text as NSString
  return imageLinks(text).map { linkName($0, in: ns) }
}
func imageLinkRanges(_ name: String, in ns: NSString) -> [NSRange] {
  imageLinks(ns as String).filter { linkName($0, in: ns) == name }.map(\.range)
}
func containsImageLink(_ text: String, _ name: String) -> Bool { imageLinkNames(text).contains(name) }
/// Standard Markdown link; angle brackets because of spaces in the name.
func imageMarkdown(_ name: String, _ number: Int) -> String { "![Screenshot \(number)](<assets/\(name)>)" }
/// Video: the poster links to the MP4 with the same base name.
func videoMarkdown(_ name: String, durationMs: Int) -> String {
  "[![Video \(videoDuration(durationMs))](<assets/\(name)>)](<assets/\((name as NSString).deletingPathExtension).mp4>)"
}
func screenshotsMarkdown(_ names: [String], _ captions: [String]) -> String {
  zip(names, captions).enumerated().map {
    imageMarkdown($0.element.0, $0.offset + 1) + ($0.element.1.isEmpty ? "" : "\n\n" + $0.element.1)
  }.joined(separator: "\n\n")
}
/// Rewrites all image links to the standard format (with optional renaming).
func rewriteImageLinks(_ text: String, order: [String], rename: [String: String] = [:]) -> String {
  let ns = text as NSString
  var output = text
  for match in imageLinks(text).reversed() {
    let name = linkName(match, in: ns)
    let number = (order.firstIndex(of: name) ?? 0) + 1
    // A video stays a video; the duration is carried over from the link's label.
    let target = rename[name] ?? name
    let replacement =
      match.range(at: 4).location != NSNotFound
      ? "[![\(ns.substring(with:match.range(at:4)))](<assets/\(target)>)](<assets/\((target as NSString).deletingPathExtension).mp4>)"
      : imageMarkdown(target, number)
    output = (output as NSString).replacingCharacters(in: match.range, with: replacement)
  }
  if rename.isEmpty { return output }
  // Files next to a renamed image have its name too.
  let names = Dictionary(
    rename.map { (($0.key as NSString).deletingPathExtension, ($0.value as NSString).deletingPathExtension) },
    uniquingKeysWith: { a, _ in a })
  let source = output as NSString
  for match in sidecarLinkExpression.matches(in: output, range: NSRange(location: 0, length: source.length)).reversed()
  {
    guard let name = names[source.substring(with: match.range(at: 1))] else { continue }
    output = (output as NSString).replacingCharacters(in: match.range(at: 1), with: name)
  }
  return output
}
/// Title, comment, images and captions from the block by the template.
/// comments: rendered image comments of a cloud session (left out of the captions).
func parsedSession(
  _ template: String, _ body: String, imageTemplate: String? = nil, comments: [String: String]? = nil,
  tags: [String]? = nil
) -> ParsedSessionValues? {
  guard let values = extractTemplateValues(template, from: body, tags: tags),
    let screenshotText = values["{screenshots}"]
  else { return nil }
  let source = screenshotText as NSString
  let matches = imageLinks(screenshotText)
  var images: [String] = []
  var notes: [String: String] = [:]
  for (i, match) in matches.enumerated() {
    let name = linkName(match, in: source)
    images.append(name)
    let end = i + 1 < matches.count ? matches[i + 1].range.location : source.length
    let start = i > 0 ? NSMaxRange(matches[i - 1].range) : 0
    notes[name] = imageCaption(
      source.substring(with: NSRange(location: NSMaxRange(match.range), length: end - NSMaxRange(match.range))),
      before: source.substring(with: NSRange(location: start, length: match.range.location - start)),
      template: imageTemplate, next: i + 1 < matches.count ? i + 2 : nil, comments: comments?[name],
      previous: i > 0 ? comments?[images[i - 1]] : nil,
      following: i + 1 < matches.count ? comments?[linkName(matches[i + 1], in: source)] : nil, first: i == 0)
  }
  return (values["{title}"] ?? "", values["{text}"] ?? "", images, notes, parseTagsValue(values["{tags}"] ?? ""))
}
private let separator = "\n\n---\n\n"
/// Sections of the combined file between separators.
func sessionSegments(_ ns: NSString) -> [NSRange] {
  var result: [NSRange] = []
  var start = 0
  while true {
    let found = ns.range(of: separator, range: NSRange(location: start, length: ns.length - start))
    if found.location == NSNotFound {
      result.append(NSRange(location: start, length: ns.length - start))
      return result
    }
    result.append(NSRange(location: start, length: found.location - start))
    start = NSMaxRange(found)
  }
}
/// Finds a block by the template; tries the start and end on line boundaries around the anchor.
func fuzzyBlock(
  _ template: String, _ ns: NSString, segment: NSRange, anchor: Int?, footer: String = "", imageTemplate: String? = nil,
  comments: [String: String]? = nil, tags: [String]? = nil
) -> (NSRange, ParsedSessionValues)? {
  var starts: [Int] = []
  if let anchor {
    var position = anchor
    while starts.count < 40 {
      let line = ns.range(
        of: "\n", options: .backwards, range: NSRange(location: segment.location, length: position - segment.location))
      if line.location == NSNotFound {
        starts.append(segment.location)
        break
      }
      starts.append(NSMaxRange(line))
      position = line.location
    }
  } else {
    var position = segment.location
    starts = [position]
    while starts.count < 40 {
      let line = ns.range(of: "\n", range: NSRange(location: position, length: NSMaxRange(segment) - position))
      guard line.location != NSNotFound, NSMaxRange(line) < NSMaxRange(segment) else { break }
      position = NSMaxRange(line)
      starts.append(position)
    }
  }
  var ends: [Int] = [NSMaxRange(segment)]
  var position = NSMaxRange(segment)
  if !footer.isEmpty, ns.substring(with: segment).hasSuffix(footer) {
    ends.insert(NSMaxRange(segment) - (footer as NSString).length, at: 0)
  }
  while ends.count < 40, position > segment.location {
    let line = ns.range(
      of: "\n", options: .backwards,
      range: NSRange(location: segment.location, length: position - 1 - segment.location + 1))
    guard line.location != NSNotFound, line.location > (anchor ?? segment.location) else { break }
    position = line.location
    if !ends.contains(position + 1) { ends.append(position + 1) }
  }
  for start in starts {
    for end in ends where end > start {
      let range = NSRange(location: start, length: end - start)
      let text = ns.substring(with: range)
      // An empty description at the end of the file shortens the template's empty lines; they are added only for the comparison.
      for pad in end == NSMaxRange(segment) ? ["", "\n", "\n\n", "\n\n\n"] : [""] {
        if let values = parsedSession(
          template, text + pad, imageTemplate: imageTemplate, comments: comments, tags: tags)
        {
          return (range, values)
        }
      }
    }
  }
  return nil
}
/// Finds the record's block: exactly, moved by its heading, or by its heading and image links.
func locateSession(_ record: SessionRecord, in ns: NSString, avoid: [NSRange]) -> (NSRange, ParsedSessionValues)? {
  let stored: ParsedSessionValues = (record.title, record.comment, record.images, record.notes, record.tags ?? [])
  func free(_ range: NSRange) -> Bool {
    !avoid.contains {
      NSIntersectionRange($0, range).length > 0 || ($0.length == 0 && NSLocationInRange($0.location, range))
    }
  }
  func exact(_ start: Int) -> NSRange? {
    let range = NSRange(location: start, length: record.length)
    guard start >= 0, NSMaxRange(range) <= ns.length, free(range),
      sessionFingerprint(Data(ns.substring(with: range).utf8)) == record.hash
    else { return nil }
    return range
  }
  if let range = exact(record.start) { return (range, stored) }
  var anchors: [Int] = []
  if !record.heading.isEmpty {
    var position = 0
    while position < ns.length {
      let found = ns.range(of: record.heading, range: NSRange(location: position, length: ns.length - position))
      guard found.location != NSNotFound else { break }
      if found.location == 0 || ns.character(at: found.location - 1) == 10 {
        if let range = exact(found.location) { return (range, stored) }
        anchors.append(found.location)
      }
      position = found.location + 1
    }
  }
  if !record.combined {
    let whole = NSRange(location: 0, length: ns.length)
    guard free(whole) else { return nil }
    return fuzzyBlock(
      record.template, ns, segment: whole, anchor: nil, footer: record.footer, imageTemplate: record.imageTemplate,
      comments: record.imageComments, tags: record.tags ?? [])
  }
  for image in record.images {
    anchors += imageLinkRanges(image, in: ns).map(\.location)
  }
  let segments = sessionSegments(ns)
  for anchor in anchors {
    guard let segment = segments.first(where: { NSLocationInRange(anchor, $0) }),
      let found = fuzzyBlock(
        record.template, ns, segment: segment, anchor: anchor, footer: record.footer,
        imageTemplate: record.imageTemplate, comments: record.imageComments, tags: record.tags ?? []), free(found.0),
      found.1.2.contains(where: { record.images.contains($0) })
    else { continue }
    return found
  }
  return nil
}
// A cloud combined file stores images in assets/<session uuid>/N.png.
func safeAssetName(_ name: String) -> Bool {
  !name.contains("\\") && !name.isEmpty && name != "." && name != ".."
    && (!name.contains("/")
      || name.range(
        of: "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9]{1,2}\\.png$",
        options: .regularExpression) != nil)
}
/// Saved sessions of the folder, including downloaded cloud subfolders.
func previousSessions(for topic: Topic) throws -> [PreviousSession] {
  guard topic.savesLocally else { return [] }
  let template = topic.markdownTemplate ?? defaultMarkdownTemplate
  if topic.cloudFolderID == nil {
    migrateLegacyMarkers(in: topic.destination)
    migrateImageLinks(in: topic.destination)
  }
  var result = try previousSessions(in: topic.destination, template: template)
  // Sessions in subfolders (cloud by mapping, local folder up to depth 2).
  let nested: [(URL, String)] =
    topic.cloudFolderID != nil
    ? orderedSubfolders(topic.subfolders ?? []).compactMap { item in
      CloudFolders.shared.subfolderDirectory(topic, item.0.id).map {
        ($0, subfolderPath(item.0.id.uuidString.lowercased(), in: topic) ?? item.0.name)
      }
    }
    : localSubfolders(topic.destination).map {
      (
        topic.destination.appendingPathComponent($0.key, isDirectory: true),
        $0.key.replacingOccurrences(of: "/", with: " › ")
      )
    }
  for (directory, path) in nested {
    result += ((try? previousSessions(in: directory, template: template)) ?? []).map {
      var session = $0
      session.place = topic.displayName + " › " + path
      return session
    }
  }
  if !nested.isEmpty {
    result.sort {
      if $0.modified != $1.modified { return $0.modified > $1.modified }
      return $0.target.start > $1.target.start
    }
  }
  if topic.cloudFolderID != nil || topic.formerCloudFolderID != nil {
    let known = Set(SessionIndex.shared.all.filter { $0.trashed != true }.map { SessionIndex.key($0.directory) })
    // Subfolders are already loaded above; older session directories are not.
    let subfolders = Set(nested.map { SessionIndex.key($0.0) })
    let children =
      ((try? fm.contentsOfDirectory(
        at: topic.destination, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? [])
      .filter { !subfolders.contains(SessionIndex.key($0)) }
    for child in children
    where child.lastPathComponent.range(
      of: "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(-[0-9a-f]{12})?$", options: .regularExpression)
      != nil || known.contains(SessionIndex.key(child)) || readSessionTag(child) != nil
    {
      result += (try? previousSessions(in: child, template: template)) ?? []
    }
    result.sort {
      if $0.modified != $1.modified { return $0.modified > $1.modified }
      return $0.target.start > $1.target.start
    }
  }
  return result
}
/// Deletes a saved session of a local folder (a cloud session goes through the web Trash instead).
/// A whole file goes to the Trash; a block of a combined file is cut out with its separator. The session's images
/// and their sidecars go to the Trash too. A file changed since the window opened is refused.
func deleteLocalSession(
  _ target: PreviousSessionTarget, recycle: (URL) throws -> Void = { try fm.trashItem(at: $0, resultingItemURL: nil) }
) throws {
  let original = try checkedPreviousFile(target) as NSString
  let markdown = URL(fileURLWithPath: target.path)
  let index = SessionIndex.shared
  let records = index.records(file: markdown)
  let record =
    records.first { $0.id.lowercased() == target.session?.lowercased() } ?? records.first { $0.start == target.start }
  if target.start == 0 && target.length == original.length {
    try recycle(markdown)
    if let record { index.remove(record) }
  } else {
    // finish() joins sessions of a combined file with this separator.
    let separator = "\n\n---\n\n"
    let width = (separator as NSString).length
    var range = NSRange(location: target.start, length: target.length)
    if range.location >= width,
      original.substring(with: NSRange(location: range.location - width, length: width)) == separator
    {
      range = NSRange(location: range.location - width, length: range.length + width)
    } else if NSMaxRange(range) + width <= original.length,
      original.substring(with: NSRange(location: NSMaxRange(range), length: width)) == separator
    {
      range.length += width
    }
    try Data(original.replacingCharacters(in: range, with: "").utf8).write(to: markdown, options: .atomic)
    index.batch {
      if let record { index.remove(record) }
      index.shift(file: markdown, after: range.location, by: -range.length)
    }
    tagCombinedFile(markdown)
  }
  let assets = markdown.deletingLastPathComponent().appendingPathComponent("assets")
  for name in Set(target.imported.values) where !name.contains("/") {
    let files = [assets.appendingPathComponent(name)] + assetContextFiles(assets, name) + assetVideoFiles(assets, name)
    for file in files where fm.fileExists(atPath: file.path) { try recycle(file) }
  }
}
func checkedPreviousFile(_ target: PreviousSessionTarget) throws -> String {
  let data = try boundedData(URL(fileURLWithPath: target.path), max: markdownReadLimit)
  guard sessionFingerprint(data) == target.fingerprint, let string = String(data: data, encoding: .utf8),
    target.start >= 0, target.length >= 0, target.start + target.length <= (string as NSString).length,
    (string as NSString).substring(with: NSRange(location: target.start, length: target.length)) == target.original
  else {
    throw NSError(
      domain: "ScreenshotNote", code: 4,
      userInfo: [
        NSLocalizedDescriptionKey: L(
          "notes.previous.originalNoteChangedOpen"
        )
      ])
  }
  return string
}

// {context} takes only the context summary lines, so it does not swallow images or text next to them.
private let contextSummaryLine = "- Screenshot [0-9]+: [^\\n]*\\]\\(<assets/[^>\\n]+\\.context\\.json>\\)"
private let contextSummaryPattern = "((?:" + contextSummaryLine + "(?:\\n" + contextSummaryLine + ")*)?)"
/// Read edited user content using the literals surrounding the template's placeholders.
/// tags: the session's saved tags; they decide when the text matches the template both with and without the tag line.
/// A missing tag line means no tags, and the {tags} key is then not in the result.
func extractTemplateValues(_ template: String, from body: String, tags hint: [String]? = nil) -> [String: String]? {
  let template = effectiveSessionTemplate(template)
  guard template.contains("{tags}") else { return extractCommentValues(template, from: body) }
  let with = extractCommentValues(template, from: body)
  let without = extractCommentValues(templateWithoutTags(template), from: body)
  guard let with, let without else { return with ?? without }
  // Both readings match: first the images decide, then the line with its own text ("Tags: ") and a one-line title.
  let pictured = [with, without].map { !imageLinks($0["{screenshots}"] ?? "").isEmpty }
  if pictured[0] != pictured[1] { return pictured[0] ? with : without }
  let anchored = template.components(separatedBy: "\n").contains {
    $0.contains("{tags}")
      && !$0.replacingOccurrences(of: "{tags}", with: "").trimmingCharacters(in: .whitespaces).isEmpty
  }
  if anchored || without["{title}"]?.contains("\n") == true { return with }
  // A standalone {tags} line: valid labels are tags; they stay text only for a session saved without tags.
  let labels = parseTagsValue(with["{tags}"] ?? "")
  if let hint, Set(labels) == Set(hint) { return with }
  return hint?.isEmpty != true && !labels.isEmpty && labels.allSatisfy { validTagLabel($0) != nil } ? with : without
}
private func extractCommentValues(_ template: String, from body: String) -> [String: String]? {
  // A template with {comments} is also tried in the form without comments (trimmed end).
  if template.contains("{comments}") {
    if let values = extractTemplateValues(
      template.replacingOccurrences(of: "{comments}", with: "\u{0}"), from: body, comments: true)
    {
      return values
    }
    var bare = template.replacingOccurrences(of: "{comments}", with: "")
    while let last = bare.last, last.isWhitespace { bare.removeLast() }
    return extractCommentValues(bare + "\n", from: body)
  }
  return extractTemplateValues(template, from: body, comments: false)
}
private func extractTemplateValues(_ template: String, from body: String, comments: Bool) -> [String: String]? {
  let template = template.replacingOccurrences(of: "\u{0}", with: "{comments}")
  let expression = try! NSRegularExpression(
    pattern: "\\{(?:title|screenshots|text|comments|author|context|issues|tags)\\}")
  let source = template as NSString
  let matches = expression.matches(in: template, range: NSRange(location: 0, length: source.length))
  var pattern = "\\A"
  var offset = 0
  var keys: [String] = []
  for match in matches {
    let key = source.substring(with: match.range)
    pattern +=
      NSRegularExpression.escapedPattern(
        for: source.substring(with: NSRange(location: offset, length: match.range.location - offset)))
      + (key == "{context}" ? contextSummaryPattern : key == "{tags}" ? "([^\\n]*)" : "(.*?)")
    keys.append(source.substring(with: match.range))
    offset = NSMaxRange(match.range)
  }
  pattern += NSRegularExpression.escapedPattern(for: source.substring(from: offset))
  if !template.hasSuffix("\n") { pattern += "\\n" }
  pattern += "\\z"
  guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
    let match = regex.firstMatch(in: body, range: NSRange(location: 0, length: (body as NSString).length))
  else { return nil }
  var values: [String: String] = [:]
  let ns = body as NSString
  for (i, key) in keys.enumerated() {
    let value = ns.substring(with: match.range(at: i + 1))
    if let existing = values[key], existing != value { return nil }
    values[key] = value
  }
  return values
}

/// Open an exported session without taking a new screenshot or touching its original assets.
func workingDraft(
  from session: PreviousSession, topic: Topic, root: URL,
  queuedEdit: (UUID) -> CloudLibrary.CloudEdit.Fields? = { CloudLibrary.shared.queuedEdit($0) }
) throws -> Draft {
  _ = try checkedPreviousFile(session.target)
  let assets = URL(fileURLWithPath: session.target.path).deletingLastPathComponent().appendingPathComponent("assets")
  var target = session.target
  target.imported = [:]
  var images: [String] = []
  var notes: [String: String] = [:]
  var contexts: [String: String] = [:]
  var origins: [String: String] = [:]
  do {
    for image in session.images {
      let name = UUID().uuidString + ".png"
      let destination = root.appendingPathComponent(name)
      try fm.copyItem(at: assets.appendingPathComponent(image), to: destination)
      images.append(name)
      try copyAnnotationSidecar(from: assets.appendingPathComponent(image), to: destination)
      target.imported[name] = image
      origins[name] = assets.appendingPathComponent(image).path
      notes[name] = session.imageNotes[image]
      if try importAssetContext(assets: assets, image: image, to: destination) {
        contexts[name] = name + ".context.json"
      }
      try importAssetVideo(assets: assets, image: image, to: destination)
    }
  } catch {
    for name in images { removeAnnotatedImage(root.appendingPathComponent(name)) }
    throw error
  }
  var draft = Draft(
    images: images, comment: session.comment, title: session.title, topic: topic, previous: target, imageNotes: notes)
  if !contexts.isEmpty { draft.contexts = contexts }
  draft.origins = origins
  if !session.tags.isEmpty { draft.tags = session.tags }
  if topic.cloudFolderID != nil {
    // Cloud session: text parsed from Markdown is unescaped (the title has the titleWithoutLinks form).
    // Index values are raw as in the API (the server does not escape text) and stay unchanged.
    if !session.titleFromIndex { draft.title = unescapeTitle(session.title) }
    if !session.textFromIndex {
      draft.comment = unescapeServerMarkdown(session.comment)
      draft.imageNotes = notes.mapValues(unescapeServerMarkdown)
    }
    // A pending text edit is shown instead of the downloaded version, so a second edit does not lose it.
    if let id = target.session.flatMap(UUID.init(uuidString:)), let queued = queuedEdit(id),
      queued.captions.count == images.count
    {
      draft.title = queued.title
      draft.comment = queued.comment
      draft.cloudBase = queued
      for (name, caption) in zip(images, queued.captions) { draft.imageNotes?[name] = caption.isEmpty ? nil : caption }
    }
  }
  return draft
}

/// State of an unfinished session tied to a saved one: valid (possibly with a new path), or gone.
enum DraftTarget {
  case current(Draft)
  case stale(String)
}
/// Checks the unfinished session's target through the index; fixes the path after a migration and never reopens a deleted session.
func resolveDraftTarget(_ draft: Draft, folders: CloudFolders = .shared) -> DraftTarget {
  // A session from a temporary folder has no local file; the server decides its state on save (revision, screenshot fingerprints).
  if draft.remote != nil { return .current(draft) }
  guard let previous = draft.previous, let topic = draft.topic else { return .current(draft) }
  let trimmed = draft.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  let title = trimmed.isEmpty ? DefaultTitle.resolve(draft.topic) : trimmed
  var current = topic
  if let folder = topic.cloudFolderID {
    // A cloud session must exist in the index and be neither in the trash nor deleted from disk.
    guard
      let live = folders.topics.first(where: { $0.cloudFolderID == folder && $0.cloudOwnerID == topic.cloudOwnerID })
        ?? folders.allTopics.first(where: { $0.cloudFolderID == folder }), !live.folder.isEmpty,
      let base = try? Topics.checkedDestination(live.folder)
    else { return .stale(title) }
    current = live
    // A session kept after a retention deletion has no cloud record; it is a local session now.
    if let session = previous.session, !SessionIndex.shared.isRetained(session) {
      guard let id = UUID(uuidString: session), let record = SessionIndex.shared.cloud(id, base: base),
        record.trashed != true, record.askDelete != true, record.missingSince == nil, record.held != true,
        fm.fileExists(atPath: record.file)
      else { return .stale(title) }
    }
  }
  if fm.fileExists(atPath: previous.path), (try? checkedPreviousFile(previous)) != nil { return .current(draft) }
  // The file moved or changed (migration): the session is found again by ID.
  guard let session = previous.session,
    let found = (try? previousSessions(for: current))?.first(where: {
      $0.target.session?.lowercased() == session.lowercased()
    })
  else { return .stale(title) }
  let old = imageLinkNames(previous.original)
  var mapping: [String: String] = [:]
  for (name, next) in zip(old, found.images) { mapping[name] = next }
  var target = found.target
  target.imported = previous.imported.mapValues { mapping[$0] ?? $0 }
  var next = draft
  next.previous = target
  next.topic = current
  // Screenshot origins from the old assets/ point to the moved files.
  let oldAssets = URL(fileURLWithPath: previous.path).deletingLastPathComponent().appendingPathComponent("assets")
    .standardizedFileURL.path
  let newAssets = URL(fileURLWithPath: found.target.path).deletingLastPathComponent().appendingPathComponent("assets")
  next.origins = draft.origins?.mapValues { path in
    let url = URL(fileURLWithPath: path)
    guard url.deletingLastPathComponent().standardizedFileURL.path == oldAssets else { return path }
    return newAssets.appendingPathComponent(mapping[url.lastPathComponent] ?? url.lastPathComponent).path
  }
  return .current(next)
}
/// An unfinished session in a hidden team folder (lost access) moves to the default folder with a notice.
func fallbackFromHiddenFolder(
  _ draft: Draft, folders: CloudFolders = .shared, defaultTopic: @autoclosure () -> Topic = Topics.defaultTopic
) -> Draft? {
  guard let topic = draft.topic, topic.cloudFolderID != nil, folders.isUnavailable(topic) else { return nil }
  var next = draft
  next.topic = defaultTopic()
  next.previous = nil
  next.remote = nil
  folders.notify(
    LF(
      "notes.previous.folderNoLongerAvailable", topic.displayName,
      next.topic!.displayName))
  return next
}
/// Choice for a session that is gone: save as new (without the link), or discard the unfinished changes.
func applyStaleChoice(_ draft: Draft, keep: Bool, root: URL) throws -> Draft {
  if keep {
    var next = draft
    next.previous = nil
    next.remote = nil
    try stage(next, root: root)
    return next
  }
  clearDraft(draft, root: root)
  return Draft(images: [], comment: "", topic: draft.topic.flatMap { $0.cloudFolderID == nil ? $0 : nil })
}
/// One-time rewrite of ![[assets/…]] links to standard Markdown in the app's files that nobody edited.
func migrateImageLinks(in folder: URL) {
  let index = SessionIndex.shared
  let files =
    ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
    .filter { $0.pathExtension.lowercased() == "md" }
  index.batch {
    for file in files {
      guard let data = try? boundedData(file, max: markdownReadLimit), let text = String(data: data, encoding: .utf8),
        text.contains("![[assets/")
      else { continue }
      let ns = text as NSString
      let records = index.records(file: file).filter { $0.trashed != true }.sorted { $0.start < $1.start }
      // Only a file whose blocks all match the index exactly; an edited one stays unchanged.
      guard !records.isEmpty,
        records.allSatisfy({
          ($0.combined || ($0.start == 0 && $0.length == ns.length)) && $0.start >= 0
            && $0.start + $0.length <= ns.length
            && sessionFingerprint(Data(ns.substring(with: NSRange(location: $0.start, length: $0.length)).utf8))
              == $0.hash
        })
      else { continue }
      var output = ""
      var cursor = 0
      var placed: [(SessionRecord, Int, String)] = []
      for record in records where record.start >= cursor {
        output += ns.substring(with: NSRange(location: cursor, length: record.start - cursor))
        let block = rewriteImageLinks(
          ns.substring(with: NSRange(location: record.start, length: record.length)), order: record.images)
        placed.append((record, (output as NSString).length, block))
        output += block
        cursor = record.start + record.length
      }
      output += ns.substring(from: cursor)
      guard output != text,
        bestEffort("image link migration write", { try Data(output.utf8).write(to: file, options: .atomic) })
      else { continue }
      let old = sessionFingerprint(data)
      let new = sessionFingerprint(Data(output.utf8))
      if index.generated(file) == old { index.setGenerated(file, new) }
      for (record, start, block) in placed {
        var next = record
        next.start = start
        next.length = (block as NSString).length
        next.hash = sessionFingerprint(Data(block.utf8))
        next.heading = firstLine(block)
        if next.files[file.lastPathComponent] != nil { next.files[file.lastPathComponent] = new }
        index.put(next)
      }
      if placed.count == 1 && !placed[0].0.combined {
        writeSessionTag(file, placed[0].0.id)
      } else {
        tagCombinedFile(file)
      }
    }
  }
}
