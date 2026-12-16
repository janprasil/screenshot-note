import AppKit
import CryptoKit

struct PreviousSessionTarget: Codable, Equatable {
  var path: String
  var start: Int
  var length: Int
  var original: String
  var fingerprint: String
  var imported: [String: String] = [:]
  // ID relace z indexu nebo ze starého komentáře.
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
  // Štítky z řádku {tags}; bez řádku prázdné.
  var tags: [String] = []
  // Umístění v podsložce „Složka › Podsložka“; v kořeni nil.
  var place: String? = nil
  // Název je hodnota z indexu (u cloudu surový text ze serveru), ne text rozparsovaný z Markdownu; neunescapuje se.
  var titleFromIndex = false
  // Text a popisky jsou hodnoty z indexu (blok sedí na otisk záznamu); neunescapují se.
  var textFromIndex = false
  var display: String {
    [
      title, place, localizedImageCount(images.count), URL(fileURLWithPath: target.path).lastPathComponent,
      LF("Část %ld", section),
    ].compactMap { $0 }.joined(separator: " · ")
  }
}
/// Název, text, obrázky, popisky obrázků a štítky přečtené z bloku.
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
// Soubory ze složek čteme jen do pevného limitu, obří soubor se přeskočí.
// Markdown relace: až 30 popisků po 1 MB, poznámka, šablona a značky.
let markdownReadLimit = 67_108_864
func boundedData(_ url: URL, max: Int) throws -> Data {
  let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
  guard values.isRegularFile == true, let size = values.fileSize, size <= max else {
    throw CloudFailure(L("Soubor je příliš velký nebo není běžný soubor."))
  }
  return try Data(contentsOf: url, options: .mappedIfSafe)
}
func sessionFingerprint(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
func previousSessions(in folder: URL, template fallback: String? = nil) throws -> [PreviousSession] {
  guard fm.fileExists(atPath: folder.path) else { return [] }
  let files = try fm.contentsOfDirectory(
    at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
    options: [.skipsHiddenFiles]
  ).filter { $0.pathExtension.lowercased() == "md" }
  var result: [PreviousSession] = []
  let heading = try NSRegularExpression(pattern: "(?m)^# ([^\\n]+)\\n\\n## Screenshot\\n\\n")
  let metadataPattern = try NSRegularExpression(pattern: "<!-- screenshot-note:v1 ([A-Za-z0-9+/=]+) -->\\n?")
  let assets = folder.appendingPathComponent("assets")
  func available(_ images: [String]) -> Bool {
    !images.isEmpty
      && images.allSatisfy { safeAssetName($0) && fm.fileExists(atPath: assets.appendingPathComponent($0).path) }
  }
  for file in files {
    guard let data = try? boundedData(file, max: markdownReadLimit), let text = String(data: data, encoding: .utf8)
    else { continue }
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
    // Starší soubory se značkami zůstávají čitelné.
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
    // Bez komentáře: nejdřív index, pak xattr.
    let records = SessionIndex.shared.records(file: file).filter { $0.trashed != true && !known.contains($0.id) }.sorted
    { $0.start < $1.start }
    for record in records {
      guard var (range, values) = locateSession(record, in: ns, avoid: recognized), available(values.2) else {
        continue
      }
      // Název bloku odpovídá názvu ze serveru (přesná shoda vrací hodnoty záznamu, jinak starší i nový tvar Markdownu):
      // vezme se název ze záznamu, takže posunutý nebo místně upravený blok nezmění zpětná lomítka v názvu.
      // Přesná shoda s otiskem vrací uložené (surové) hodnoty záznamu.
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
  }
  return result.sorted {
    if $0.modified != $1.modified { return $0.modified > $1.modified }
    return $0.target.start > $1.target.start
  }
}
// Čte oba formáty: Obsidian ![[assets/x]] i standardní ![alt](<assets/x>) nebo ![alt](assets/x).
// Video [![Video m:ss](<assets/x.png>)](<assets/x.mp4>) je jeden odkaz s názvem posteru (skupina 5).
private let linkExpression = try! NSRegularExpression(
  pattern:
    "!\\[\\[assets/([^]\\n]+)\\]\\]|!\\[[^\\]\\n]*\\]\\(<assets/([^>\\n]+)>\\)|!\\[[^\\]\\n]*\\]\\(assets/([^)\\s]+)\\)|\\[!\\[(Video \\d+:\\d{2})\\]\\(<assets/([^>\\n]+)>\\)\\]\\(<assets/[^>\\n]+\\.mp4>\\)"
)
func imageLinks(_ text: String) -> [NSTextCheckingResult] {
  linkExpression.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
}
/// Název obrázku z nalezeného odkazu bez ohledu na formát.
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
/// Standardní Markdown odkaz; úhlové závorky kvůli mezerám v názvu.
func imageMarkdown(_ name: String, _ number: Int) -> String { "![Screenshot \(number)](<assets/\(name)>)" }
/// Video: poster odkazuje na MP4 se stejným základem názvu.
func videoMarkdown(_ name: String, durationMs: Int) -> String {
  "[![Video \(videoDuration(durationMs))](<assets/\(name)>)](<assets/\((name as NSString).deletingPathExtension).mp4>)"
}
func screenshotsMarkdown(_ names: [String], _ captions: [String]) -> String {
  zip(names, captions).enumerated().map {
    imageMarkdown($0.element.0, $0.offset + 1) + ($0.element.1.isEmpty ? "" : "\n\n" + $0.element.1)
  }.joined(separator: "\n\n")
}
/// Přepíše všechny odkazy na obrázky do standardního formátu (s volitelným přejmenováním).
func rewriteImageLinks(_ text: String, order: [String], rename: [String: String] = [:]) -> String {
  let ns = text as NSString
  var output = text
  for match in imageLinks(text).reversed() {
    let name = linkName(match, in: ns)
    let number = (order.firstIndex(of: name) ?? 0) + 1
    // Video zůstane videem; délka se přenese z popisku odkazu.
    let target = rename[name] ?? name
    let replacement =
      match.range(at: 4).location != NSNotFound
      ? "[![\(ns.substring(with:match.range(at:4)))](<assets/\(target)>)](<assets/\((target as NSString).deletingPathExtension).mp4>)"
      : imageMarkdown(target, number)
    output = (output as NSString).replacingCharacters(in: match.range, with: replacement)
  }
  return output
}
/// Název, komentář, obrázky a popisky z bloku podle šablony.
/// comments: vykreslené komentáře obrázků cloudové relace (z popisků se vynechají).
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
/// Úseky společného souboru mezi oddělovači.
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
/// Hledá blok podle šablony; začátek i konec zkouší na hranicích řádků kolem kotvy.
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
      // Prázdný popis na konci souboru zkrátí prázdné řádky šablony; doplní se jen pro porovnání.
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
/// Najde blok záznamu: přesně, posunutý podle nadpisu, nebo podle nadpisu a odkazů na obrázky.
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
// Cloudový společný soubor ukládá obrázky do assets/<uuid relace>/N.png.
func safeAssetName(_ name: String) -> Bool {
  !name.contains("\\") && !name.isEmpty && name != "." && name != ".."
    && (!name.contains("/")
      || name.range(
        of: "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9]{1,2}\\.png$",
        options: .regularExpression) != nil)
}
/// Uložené relace složky včetně stažených cloudových podsložek.
func previousSessions(for topic: Topic) throws -> [PreviousSession] {
  guard topic.savesLocally else { return [] }
  let template = topic.markdownTemplate ?? defaultMarkdownTemplate
  if topic.cloudFolderID == nil {
    migrateLegacyMarkers(in: topic.destination)
    migrateImageLinks(in: topic.destination)
  }
  var result = try previousSessions(in: topic.destination, template: template)
  // Relace v podsložkách (cloud podle mapování, místní složka do hloubky 2).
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
    // Podsložky už jsou načtené výše; starší adresáře relací ne.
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
          "Původní poznámka se mezitím změnila. Otevři výběr relací a vyber relaci znovu, aby se její nové změny nepřepsaly."
        )
      ])
  }
  return string
}

/// Read edited user content using the literals surrounding the template's placeholders.
// {context} bere jen řádky souhrnu kontextu, aby nespolkl obrázky ani text vedle sebe.
private let contextSummaryLine = "- Screenshot [0-9]+: [^\\n]*\\]\\(<assets/[^>\\n]+\\.context\\.json>\\)"
private let contextSummaryPattern = "((?:" + contextSummaryLine + "(?:\\n" + contextSummaryLine + ")*)?)"
/// tags: uložené štítky relace; rozhodnou, když text sedí na šablonu s řádkem štítků i bez něj.
/// Chybějící řádek štítků znamená žádné štítky a klíč {tags} pak ve výsledku není.
func extractTemplateValues(_ template: String, from body: String, tags hint: [String]? = nil) -> [String: String]? {
  let template = effectiveSessionTemplate(template)
  guard template.contains("{tags}") else { return extractCommentValues(template, from: body) }
  let with = extractCommentValues(template, from: body)
  let without = extractCommentValues(templateWithoutTags(template), from: body)
  guard let with, let without else { return with ?? without }
  // Obě čtení sedí: nejdřív rozhodnou obrázky, pak řádek s vlastním textem („Tags: “) a jednořádkový název.
  let pictured = [with, without].map { !imageLinks($0["{screenshots}"] ?? "").isEmpty }
  if pictured[0] != pictured[1] { return pictured[0] ? with : without }
  let anchored = template.components(separatedBy: "\n").contains {
    $0.contains("{tags}")
      && !$0.replacingOccurrences(of: "{tags}", with: "").trimmingCharacters(in: .whitespaces).isEmpty
  }
  if anchored || without["{title}"]?.contains("\n") == true { return with }
  // Samostatný řádek {tags}: platné popisky jsou štítky, jen u relace uloženě bez štítků zůstávají textem.
  let labels = parseTagsValue(with["{tags}"] ?? "")
  if let hint, Set(labels) == Set(hint) { return with }
  return hint?.isEmpty != true && !labels.isEmpty && labels.allSatisfy { validTagLabel($0) != nil } ? with : without
}
private func extractCommentValues(_ template: String, from body: String) -> [String: String]? {
  // Šablona s {comments} se zkusí i ve tvaru bez komentářů (oříznutý konec).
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
    // Cloudová relace: text rozparsovaný z Markdownu se vrátí z escapované podoby (název má tvar titleWithoutLinks).
    // Hodnoty z indexu jsou surové jako v API (server text neescapuje) a zůstávají beze změny.
    if !session.titleFromIndex { draft.title = unescapeTitle(session.title) }
    if !session.textFromIndex {
      draft.comment = unescapeServerMarkdown(session.comment)
      draft.imageNotes = notes.mapValues(unescapeServerMarkdown)
    }
    // Čekající úprava textu se zobrazí místo stažené verze, aby se druhou úpravou neztratila.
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

/// Stav rozpracované relace navázané na uloženou: platná (případně s novou cestou), nebo zaniklá.
enum DraftTarget {
  case current(Draft)
  case stale(String)
}
/// Ověří cíl rozpracované relace přes index; po migraci cestu opraví, smazanou relaci nikdy znovu neotevře.
func resolveDraftTarget(_ draft: Draft, folders: CloudFolders = .shared) -> DraftTarget {
  // Relace z dočasné složky nemá místní soubor; o jejím stavu rozhodne server při uložení (revize, otisky snímků).
  if draft.remote != nil { return .current(draft) }
  guard let previous = draft.previous, let topic = draft.topic else { return .current(draft) }
  let trimmed = draft.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  let title = trimmed.isEmpty ? DefaultTitle.resolve(draft.topic) : trimmed
  var current = topic
  if let folder = topic.cloudFolderID {
    // Cloudová relace musí v indexu existovat, nebýt v koši ani smazaná z disku.
    guard
      let live = folders.topics.first(where: { $0.cloudFolderID == folder && $0.cloudOwnerID == topic.cloudOwnerID })
        ?? folders.allTopics.first(where: { $0.cloudFolderID == folder }), !live.folder.isEmpty,
      let base = try? Topics.checkedDestination(live.folder)
    else { return .stale(title) }
    current = live
    if let session = previous.session {
      guard let id = UUID(uuidString: session), let record = SessionIndex.shared.cloud(id, base: base),
        record.trashed != true, record.askDelete != true, record.missingSince == nil, record.held != true,
        fm.fileExists(atPath: record.file)
      else { return .stale(title) }
    }
  }
  if fm.fileExists(atPath: previous.path), (try? checkedPreviousFile(previous)) != nil { return .current(draft) }
  // Soubor se přesunul nebo změnil (migrace): relace se najde znovu podle ID.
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
  // Původ snímků ze starého assets/ ukáže na přesunuté soubory.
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
/// Rozpracovaná relace ve skryté týmové složce (ztráta přístupu) přejde do výchozí složky s upozorněním.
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
      "Složka %@ už není dostupná. Rozpracovaná relace se uloží do výchozí složky %@.", topic.displayName,
      next.topic!.displayName))
  return next
}
/// Volba u zaniklé relace: uložit jako novou (bez vazby), nebo zahodit rozpracované změny.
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
/// Jednorázově přepíše odkazy ![[assets/…]] na standardní Markdown v souborech aplikace, které nikdo neupravil.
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
      // Jen soubor, jehož všechny bloky přesně odpovídají indexu; upravený zůstává beze změny.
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
