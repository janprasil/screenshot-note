import Foundation

// Comment and image templates; the web has the same rules (lib/item-templates.ts), the output must match byte for byte.
let defaultCommentTemplate = "{text}\n\n`{name}` - `{date}`"
let defaultImageTemplate = "{image}\n\n{description}\n\n{context}\n\n{comments}"
let commentPlaceholders = ["date", "name", "text"]
let imagePlaceholders = ["image", "description", "comments", "number", "context", "elements"]
let itemTemplateMaxLength = 5000
/// Render version of cloud sessions; raising it re-renders them once (4: video, 5: tags, 6: title escaping, selectively only).
let cloudRenderVersion = 6
/// In version 6 the title renders the same as in version 5 (nothing from `\ [ ]` to escape).
func titleSameAsV5(_ text: String) -> Bool { titleWithoutLinks(text) == serverTitle(text) }
/// Issue label: version 5 already escaped `[ ]`.
func issueLabelSameAsV5(_ label: String) -> Bool {
  titleWithoutLinks(label)
    == serverTitle(label).replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
}
/// Version 6 escapes `\ [ ]` in titles (titleWithoutLinks); an older render whose title is not affected is still current.
/// combined: the combined file stays at version 5 (also 4 without tags), so a new render without a change on the server does not create
/// a _cloud.md copy next to a file edited by hand elsewhere; the escaping applies with the next change of the session.
func renderUpToDate(_ render: Int?, title: String, combined: Bool) -> Bool {
  render == cloudRenderVersion || (render == 5 && (combined || titleSameAsV5(title)))
}

private let monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
/// {date}: cs `22. 11. 2026 14:05`, jinak `Nov 22, 2026, 14:05`.
func formatTemplateDate(_ date: Date, language: String = AppLanguage.current, timeZone: TimeZone = .current) -> String {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = timeZone
  let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
  let time = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
  return language == "cs"
    ? "\(c.day ?? 0). \(c.month ?? 0). \(c.year ?? 0) " + time
    : "\(monthNames[max(0,(c.month ?? 1)-1)]) \(c.day ?? 0), \(c.year ?? 0), " + time
}

/// A paragraph made only of empty placeholders is left out; the others are joined by an empty line.
func renderParagraphs(_ template: String, _ values: [String: String]) -> String {
  let expression = try! NSRegularExpression(
    pattern: "\\{(?:" + values.keys.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|") + ")\\}")
  func tokens(_ text: String) -> [String] {
    let ns = text as NSString
    return expression.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
      ns.substring(with: $0.range)
    }
  }
  return template.components(separatedBy: "\n\n").filter { paragraph in
    let found = tokens(paragraph)
    guard !found.isEmpty else { return true }
    let rest = expression.stringByReplacingMatches(
      in: paragraph, range: NSRange(location: 0, length: (paragraph as NSString).length), withTemplate: "")
    if !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
    return found.contains { !(values[String($0.dropFirst().dropLast())] ?? "").isEmpty }
  }.map { paragraph in
    let ns = paragraph as NSString
    var output = paragraph
    for match in expression.matches(in: paragraph, range: NSRange(location: 0, length: ns.length)).reversed() {
      output = (output as NSString).replacingCharacters(
        in: match.range, with: values[String(ns.substring(with: match.range).dropFirst().dropLast())] ?? "")
    }
    return output
  }.joined(separator: "\n\n")
}

private let elementLine = try! NSRegularExpression(
  pattern: "^- \\*\\*\\[\\d{1,6}\\] (?:Element|Kresba|Šipka|Kruh|Rámeček|Text|Drawing|Arrow|Circle|Rectangle)\\*\\*")
/// Annotation lines at the end of the caption; {elements} takes them out of {description}.
func splitElements(_ caption: String) -> (description: String, elements: String) {
  let ns = caption as NSString
  let at = ns.range(of: "\n\n", options: .backwards)
  let tail = at.location == NSNotFound ? caption : ns.substring(from: NSMaxRange(at))
  let lines = tail.components(separatedBy: "\n")
  func element(_ line: String) -> Bool {
    elementLine.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
  }
  guard element(lines[0]), lines.allSatisfy({ element($0) || $0.hasPrefix("  ") }) else { return (caption, "") }
  return (at.location == NSNotFound ? "" : ns.substring(to: at.location), tail)
}

/// Comments through the comment template, separated by an empty line; the text is already escaped.
/// `author_name` is the raw name from the server. {name} outside inline code is escaped like a title (IN-2: the name creates no link),
/// inside `…` only like server text, so no backslashes show; a backtick in the name is always `'` (it does not end the code). Same as the web.
func renderCommentList(
  _ comments: [RemoteNote.Comment], template: String?, language: String = AppLanguage.current,
  timeZone: TimeZone = .current
) -> String {
  let source = commentTemplateCodeNames(template ?? defaultCommentTemplate)
  return comments.map { comment in
    let date =
      parseServerDate(comment.created_at).map { formatTemplateDate($0, language: language, timeZone: timeZone) }
      ?? comment.created_at ?? ""
    let name = comment.author_name ?? ""
    // .literal: compares by character, not by grapheme; otherwise a backtick with a combining character gets through (like the web's replace).
    func quoted(_ text: String) -> String { text.replacingOccurrences(of: "`", with: "'", options: .literal) }
    return renderParagraphs(
      source,
      [
        "date": date, "name": quoted(titleWithoutLinks(name)), "name-code": quoted(serverTitle(name)),
        "text": comment.body,
      ])
  }.joined(separator: "\n\n")
}
/// {name} inside the template's inline code (`…` on one line) renders as {name-code}.
/// With an escaped backtick or a run of backticks the code cannot be told reliably: the name is then escaped everywhere like a title.
/// A {name-code} typed by hand is a plain {name}.
func commentTemplateCodeNames(_ template: String) -> String {
  let template = template.replacingOccurrences(of: "{name-code}", with: "{name}", options: .literal)
  if ["\\`", "``"].contains(where: { template.range(of: $0, options: .literal) != nil }) { return template }
  let expression = try! NSRegularExpression(pattern: "`[^`\n]*`")
  let ns = template as NSString
  var output = template
  for match in expression.matches(in: template, range: NSRange(location: 0, length: ns.length)).reversed() {
    output = (output as NSString).replacingCharacters(
      in: match.range,
      with: ns.substring(with: match.range).replacingOccurrences(of: "{name}", with: "{name-code}", options: .literal))
  }
  return output
}

/// One image for {screenshots}; the caption and comments are prepared for Markdown.
/// videoMs: the item is a video, {image} links the poster to `<name>.mp4` (web renderImageList).
struct ImageBlock {
  var name: String
  var caption: String
  var context: String = ""
  var comments: String = ""
  var videoMs: Int? = nil
}
func renderImageBlocks(_ images: [ImageBlock], template: String?) -> String {
  let source = template ?? defaultImageTemplate
  let separate = source.contains("{elements}")
  return images.enumerated().map { (offset, image) in
    let parts = separate ? splitElements(image.caption) : (image.caption, "")
    return renderParagraphs(
      source,
      [
        "image": image.videoMs.map { videoMarkdown(image.name, durationMs: $0) }
          ?? imageMarkdown(image.name, offset + 1), "description": parts.0, "comments": image.comments,
        "number": String(offset + 1), "context": image.context, "elements": parts.1,
      ])
  }.joined(separator: "\n\n")
}

/// {issues}: a bullet with the key and link, plus the title if any.
func renderIssueList(_ issues: [RemoteNote.Issue]) -> String {
  issues.map { issue in
    return "- [\(titleWithoutLinks(issue.label))](<\(issue.url)>)"
      + (issue.title.map { $0.isEmpty ? "" : " — " + titleWithoutLinks($0) } ?? "")
  }.joined(separator: "\n")
}

/// Template check: an error (empty, too long, no {image}) and unknown placeholders as a warning.
func checkItemTemplate(_ kind: String, _ value: String) -> (valid: Bool, unknown: [String]) {
  let known = kind == "comment" ? commentPlaceholders : imagePlaceholders
  let ns = value as NSString
  var unknown: [String] = []
  for match in (try! NSRegularExpression(pattern: "\\{([A-Za-z]+)\\}")).matches(
    in: value, range: NSRange(location: 0, length: ns.length))
  {
    let name = ns.substring(with: match.range(at: 1))
    if !known.contains(name) && !unknown.contains(name) { unknown.append(name) }
  }
  return (
    !value.isEmpty && value.count <= itemTemplateMaxLength && (kind == "comment" || value.contains("{image}")), unknown
  )
}

/// Rendered image comments of a cloud session by image name; reading the captions leaves exactly these out.
func cloudImageComments(
  _ note: RemoteNote, images names: [String], language: String = AppLanguage.current, timeZone: TimeZone = .current
) -> [String: String]? {
  let comments = (note.comments ?? []).map {
    RemoteNote.Comment(
      author_name: $0.author_name, body: escapeServerMarkdown($0.body), created_at: $0.created_at,
      image_index: $0.image_index)
  }
  var result: [String: String] = [:]
  for (offset, name) in names.enumerated() {
    let text = renderCommentList(
      comments.filter { $0.image_index == offset + 1 }, template: note.comment_template, language: language,
      timeZone: timeZone)
    if !text.isEmpty { result[name] = text }
  }
  return result.isEmpty ? nil : result
}

/// Regex of the template paragraphs; a paragraph made only of placeholders may be missing, the one with {image} is required.
private func paragraphPattern(_ paragraphs: [String], imageAtEnd: Bool, capture: Bool = true) -> (
  pattern: String, keys: [String]
) {
  let token = try! NSRegularExpression(pattern: "\\{(?:description|comments|number|context|elements)\\}")
  var pattern = ""
  var keys: [String] = []
  let required = imageAtEnd ? paragraphs.count - 1 : 0
  let open = capture ? "(" : "(?:"
  for (index, paragraph) in paragraphs.enumerated() {
    let ns = paragraph as NSString
    let matches = token.matches(in: paragraph, range: NSRange(location: 0, length: ns.length))
    var piece = ""
    var offset = 0
    for match in matches {
      piece += NSRegularExpression.escapedPattern(
        for: ns.substring(with: NSRange(location: offset, length: match.range.location - offset)))
      switch ns.substring(with: match.range) {
      case "{description}":
        piece += open + "[\\s\\S]*)"
        if capture { keys.append("description") }
      case "{elements}":
        piece += open + "- \\*\\*\\[\\d+\\][^\\n]*(?:\\n(?:- \\*\\*\\[\\d+\\]|  )[^\\n]*)*)"
        if capture { keys.append("elements") }
      case "{context}": piece += "> \\[!bug\\]- [^\\n]*(?:\\n> [^\\n]*)*"
      case "{number}": piece += "\\d+"
      // Comments are removed from the text beforehand.
      default: piece += ""
      }
      offset = NSMaxRange(match.range)
    }
    piece += NSRegularExpression.escapedPattern(for: ns.substring(from: offset))
    if index == required {
      pattern += piece
      continue
    }
    // {number} always renders, so its paragraph is never missing.
    let placeholderOnly =
      !matches.isEmpty && !paragraph.contains("{number}")
      && token.stringByReplacingMatches(in: paragraph, range: NSRange(location: 0, length: ns.length), withTemplate: "")
        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let part = imageAtEnd ? piece + "\\n\\n" : "\\n\\n" + piece
    pattern += placeholderOnly ? "(?:" + part + ")?" : part
  }
  return (pattern, keys)
}
private func captures(_ regex: NSRegularExpression?, _ keys: [String], in text: String) -> [String: String]? {
  guard let regex,
    let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length))
  else { return nil }
  var values: [String: String] = [:]
  for (i, key) in keys.enumerated() where match.range(at: i + 1).location != NSNotFound {
    values[key] = (text as NSString).substring(with: match.range(at: i + 1))
  }
  return values
}
/// Removes the image's rendered comments at the {comments} spot (last occurrence) and the empty lines left over.
/// lead and trail are the template literals around {comments} in its paragraph.
private func removing(
  _ comments: String?, from text: String, lead: String = "", trail: String = "", forward: Bool = false
) -> String {
  guard let comments, !comments.isEmpty else { return text }
  // Comments before the description are searched from the start, after it from the end.
  var search = forward ? text.startIndex : text.endIndex
  while let range = text.range(
    of: comments, options: forward ? [] : .backwards, range: forward ? search..<text.endIndex : text.startIndex..<search
  ) {
    let before = text[..<range.lowerBound]
    let after = text[range.upperBound...]
    // Line boundary; the empty lines around are trimmed both in the text and in the frame.
    let starts = before.hasSuffix(lead) && (before.count == lead.count || before.dropLast(lead.count).hasSuffix("\n"))
    let ends = after.hasPrefix(trail) && (after.count == trail.count || after.dropFirst(trail.count).hasPrefix("\n"))
    if starts && ends {
      var value = text
      value.removeSubrange(range)
      while value.contains("\n\n\n") { value = value.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
      return value.trimmingCharacters(in: .newlines)
    }
    search = forward ? range.upperBound : range.lowerBound
  }
  return text
}
/// Literals around {comments} in its paragraph; nil when another placeholder is there.
private func commentFrame(_ part: String) -> (lead: String, trail: String, forward: Bool)? {
  guard let at = part.range(of: "{comments}") else { return nil }
  let lead = String(part[..<at.lowerBound]).components(separatedBy: "\n").last ?? ""
  let trail = String(part[at.upperBound...]).components(separatedBy: "\n").first ?? ""
  let field = [part.range(of: "{description}"), part.range(of: "{elements}")].compactMap { $0?.lowerBound }.min()
  let forward = field.map { at.lowerBound < $0 } ?? false
  return lead.contains("{") || trail.contains("{") ? ("", "", forward) : (lead, trail, forward)
}

/// Image caption by the image template: before = text before the link (from the previous link), after = after it.
/// comments = rendered comments of this image (cloud), left out of the caption.
/// previous = comments of the previous image, which may be in before.
/// following = comments of the next image, which may be in after.
func imageCaption(
  _ after: String, before: String = "", template: String?, next: Int?, comments: String? = nil, previous: String? = nil,
  following: String? = nil, first: Bool = true
) -> String {
  let source = template ?? defaultImageTemplate
  let at = source.range(of: "{image}") ?? source.endIndex..<source.endIndex
  let prefix = String(source[..<at.lowerBound])
  let suffix = String(source[at.upperBound...])
  // Comments are searched only where the template puts them: before the image (its own and the next image's), or after it (its own and the previous image's).
  var after = after.trimmingCharacters(in: .newlines)
  var before = before.trimmingCharacters(in: .newlines)
  if let frame = commentFrame(suffix) {
    after = removing(comments, from: after, lead: frame.lead, trail: frame.trail, forward: frame.forward)
    before = removing(previous, from: before, lead: frame.lead, trail: frame.trail, forward: frame.forward)
  }
  if let frame = commentFrame(prefix) {
    before = removing(comments, from: before, lead: frame.lead, trail: frame.trail, forward: frame.forward)
    after = removing(following, from: after, lead: frame.lead, trail: frame.trail, forward: frame.forward)
  }
  guard let template, template != defaultImageTemplate, template.contains("{image}") else {
    return stripContextCallout(after).trimmingCharacters(in: .newlines)
  }
  var values: [String: String] = [:]
  // Fields before the image: from the end of the previous image (its generated paragraphs are skipped).
  if prefix.contains("{description}") || prefix.contains("{elements}") {
    let previous = paragraphPattern(suffix.components(separatedBy: "\n\n"), imageAtEnd: false, capture: false)
    let own = paragraphPattern(prefix.components(separatedBy: "\n\n"), imageAtEnd: true)
    // Text before the link ends with what the template has before {image} (empty lines are trimmed).
    let source = before + String(prefix.reversed().prefix { $0 == "\n" })
    let regex = try? NSRegularExpression(pattern: "\\A(?:" + previous.pattern + "\\n\\n)?" + own.pattern + "\\z")
    // Trimmed start: the previous image's generated paragraphs start with an empty line.
    // The first image has no previous one; all text before it belongs to it.
    if first {
      let anchored = try? NSRegularExpression(pattern: "\\A" + own.pattern + "\\z")
      let lead = String(prefix.prefix { $0 == "\n" })
      values.merge(captures(anchored, own.keys, in: lead + source) ?? captures(anchored, own.keys, in: source) ?? [:]) {
        a, _ in a
      }
    } else {
      values.merge(
        captures(regex, own.keys, in: "\n\n" + source) ?? captures(regex, own.keys, in: source) ?? captures(
          try? NSRegularExpression(pattern: own.pattern + "\\z"), own.keys, in: source) ?? [:]
      ) { a, _ in a }
    }
  }
  // Fields after the image; the end of the block holds the start of the next image (e.g. a heading with {number}).
  var text = after
  let head = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
  if let next, !head.isEmpty, !prefix.contains("{description}"), !prefix.contains("{elements}") {
    let rendered = head.replacingOccurrences(of: "{number}", with: String(next))
    if !rendered.contains("{"), text.hasSuffix(rendered) {
      text = String(text.dropLast(rendered.count)).trimmingCharacters(in: .newlines)
    }
  }
  if suffix.contains("{description}") || suffix.contains("{elements}") {
    let own = paragraphPattern(suffix.components(separatedBy: "\n\n"), imageAtEnd: false)
    // Description before the image: this image's fields are followed by the next one's description.
    let rest = prefix.contains("{description}") || prefix.contains("{elements}") ? "(?:\\n\\n[\\s\\S]*)?" : ""
    guard
      let found = captures(
        try? NSRegularExpression(pattern: "\\A(?:\\n\\n)?" + own.pattern + rest + "\\s*\\z"), own.keys,
        in: "\n\n" + text)
    else {
      return values.isEmpty ? stripContextCallout(text).trimmingCharacters(in: .newlines) : join(values)
    }
    values.merge(found) { a, _ in a }
  }
  return join(values)
}
private func join(_ values: [String: String]) -> String {
  [stripContextCallout(values["description"] ?? "").trimmingCharacters(in: .newlines), values["elements"] ?? ""].filter
  { !$0.isEmpty }.joined(separator: "\n\n")
}
