import Foundation

// Session tags in Markdown; format and order the same as the web (lib/tag-model.ts).
let maxTagPart = 40
private let tagLetters =
  "ßàáâãäåæçèéêëìíîïðñòóôõöøùúûüýþÿāăąćĉċčďđēĕėęěĝğġģĥħĩīĭįıĳĵķĺļľŀłńņňŋōŏőœŕŗřśŝşšţťŧũūŭůűųŵŷźżž"
private let tagPartExpression = try! NSRegularExpression(
  pattern: "^[a-z0-9._" + NSRegularExpression.escapedPattern(for: tagLetters) + "-]{1,\(maxTagPart)}$")

func normalizeTagLabel(_ value: String) -> String {
  value.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased()
}

/// A valid label in normalized form (`group:value` or `value`), otherwise nil.
func validTagLabel(_ value: String) -> String? {
  let clean = normalizeTagLabel(value)
  guard !clean.isEmpty, clean.count <= maxTagPart * 2 + 1 else { return nil }
  let parts = clean.components(separatedBy: ":")
  guard parts.count <= 2,
    parts.allSatisfy({
      tagPartExpression.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) != nil
    })
  else { return nil }
  return clean
}

private let tagCollation = Locale(identifier: "en")
/// Order like the web's compareTags: groups alphabetically, ungrouped at the end.
func compareTagLabels(_ a: String, _ b: String) -> Bool {
  func split(_ label: String) -> (String?, String) {
    let parts = label.components(separatedBy: ":")
    return parts.count == 2 ? (parts[0], parts[1]) : (nil, label)
  }
  let (ga, na) = split(a)
  let (gb, nb) = split(b)
  if ga != gb {
    guard let ga else { return false }
    guard let gb else { return true }
    return ga.compare(gb, locale: tagCollation) == .orderedAscending
  }
  let order = na.compare(nb, locale: tagCollation)
  // Labels equal by language (e.g. ĳ and ij) are ordered by code points, so the output is stable.
  return order == .orderedSame ? a < b : order == .orderedAscending
}
func sortedTags(_ tags: [String]) -> [String] { Array(Set(tags)).sorted(by: compareTagLabels) }
/// Value for {tags}: sorted labels separated by a comma and a space.
func tagsMarkdown(_ tags: [String]) -> String { sortedTags(tags).joined(separator: ", ") }

/// Labels from the {tags} line; empty parts are left out, invalid ones stay unchanged.
func parseTagsValue(_ value: String) -> [String] {
  value.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map {
    validTagLabel($0) ?? $0
  }
}

private let sessionVariableExpression = try! NSRegularExpression(
  pattern: "\\{(?:title|screenshots|text|comments|author|context|issues)\\}")
/// A line with {tags} carries no other session variable (like the web's validTagLines).
func validTagLines(_ template: String) -> Bool {
  template.components(separatedBy: "\n").allSatisfy {
    !$0.contains("{tags}")
      || sessionVariableExpression.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length))
        == nil
  }
}
/// Template without the {tags} lines: with the line the following empty line disappears, otherwise the preceding empty one (like the web's dropTagLines, including blocks and \\r\\n).
func templateWithoutTags(_ template: String) -> String {
  guard template.contains("{tags}") else { return template }
  // Lines include the line end; an empty line is exactly "\n" or "\r\n".
  func blank(_ line: String) -> Bool {
    line.unicodeScalars.elementsEqual("\n".unicodeScalars) || line.unicodeScalars.elementsEqual("\r\n".unicodeScalars)
  }
  var lines: [String] = []
  var current = ""
  for scalar in template.unicodeScalars {
    current.unicodeScalars.append(scalar)
    if scalar == "\n" {
      lines.append(current)
      current = ""
    }
  }
  if !current.isEmpty { lines.append(current) }
  var i = 0
  while i < lines.count {
    guard lines[i].contains("{tags}") else {
      i += 1
      continue
    }
    // A line with another variable stays; only {tags} is removed from it.
    if !validTagLines(lines[i]) {
      lines[i] = lines[i].replacingOccurrences(of: "{tags}", with: "")
      i += 1
      continue
    }
    // A contiguous block of tag lines counts as one line.
    var end = i + 1
    while end < lines.count, lines[end].contains("{tags}"), validTagLines(lines[end]) { end += 1 }
    lines.removeSubrange(i..<end)
    if i < lines.count, blank(lines[i]) {
      lines.remove(at: i)
    } else if i > 0, blank(lines[i - 1]) {
      lines.remove(at: i - 1)
      i -= 1
    }
  }
  return lines.joined()
}

/// The former built-in template (with {comments}, without tags) renders and reads like the current one.
func effectiveSessionTemplate(_ template: String) -> String {
  template == previousDefaultMarkdownTemplate ? defaultMarkdownTemplate : template
}
/// The built-in template as the API returns it (the web's compatibleSessionTemplate).
func compatibleSessionTemplate(_ template: String) -> String {
  template == defaultMarkdownTemplate ? previousDefaultMarkdownTemplate : template
}

/// Session block in the file: range and fingerprint in the text written last, and the template and tags it was written with.
struct TagBlock {
  var start: Int
  var length: Int
  var template: String
  var tags: [String]
  var hash: String?
}
/// Restores the tag lines to their written form; returns the restored text, the tags in the file and the block ranges in the edited text.
/// A deleted line is restored only where the block then matches its fingerprint; otherwise nil.
func revertTagLines(_ text: String, blocks: [TagBlock]) -> (restored: String, tags: [[String]], ranges: [NSRange])? {
  let output = NSMutableString(string: text)
  var tags: [[String]] = []
  var ranges: [NSRange] = []
  var shift = 0
  for (index, block) in blocks.enumerated() {
    // An unchanged block is not read; a literal "Tags:" in its text is not mistaken for a tag line.
    // The last block may have a new tag line after its end.
    if let hash = block.hash, block.start + block.length <= output.length,
      index < blocks.count - 1 || block.start + block.length == output.length,
      sessionFingerprint(Data(output.substring(with: NSRange(location: block.start, length: block.length)).utf8))
        == hash
    {
      tags.append(block.tags)
      ranges.append(NSRange(location: block.start + shift, length: block.length))
      continue
    }
    let lines = effectiveSessionTemplate(block.template).components(separatedBy: "\n").filter {
      $0.contains("{tags}") && validTagLines($0)
    }
    let parts = lines.first?.components(separatedBy: "{tags}") ?? []
    // Only a single tag line with its own text (e.g. "Tags: "); a standalone {tags} cannot be recognized reliably.
    guard lines.count == 1, parts.count == 2, !(parts[0] + parts[1]).trimmingCharacters(in: .whitespaces).isEmpty,
      let expression = try? NSRegularExpression(
        pattern: "(?m)^" + NSRegularExpression.escapedPattern(for: parts[0]) + "([^\\n]*?)"
          + NSRegularExpression.escapedPattern(for: parts[1].replacingOccurrences(of: "\r", with: "")) + "\\r?$")
    else {
      tags.append(block.tags)
      ranges.append(NSRange(location: block.start + shift, length: block.length))
      continue
    }
    // The last block may have the line after its end too (the template ends with a tag line); the fingerprint checks it.
    let limit = index == blocks.count - 1 ? output.length + 1 : min(output.length, block.start + block.length)
    let match =
      block.start <= output.length
      ? expression.firstMatch(
        in: output as String, range: NSRange(location: block.start, length: output.length - block.start)) : nil
    let line = parts[0] + tagsMarkdown(block.tags) + parts[1].replacingOccurrences(of: "\r", with: "")
    // Deleted line: try inserting it at the start of the block's first lines and check with the block fingerprint.
    func recover() -> Int? {
      guard let hash = block.hash else { return nil }
      let ns = output as NSString
      let end = min(ns.length, block.start + block.length)
      var starts = [block.start]
      var at = block.start
      while at < end, starts.count < 64 {
        let r = ns.range(of: "\n", range: NSRange(location: at, length: ns.length - at))
        if r.location == NSNotFound || r.location + 1 > end { break }
        at = r.location + 1
        starts.append(at)
      }
      if !starts.contains(end) { starts.append(end) }
      for position in starts {
        for insert in [line + "\n", line + "\n\n", "\n" + line + "\n", "\n" + line, line] {
          let k = (insert as NSString).length
          let tail = block.start + block.length - k
          guard tail >= position, tail <= ns.length else { continue }
          let candidate =
            ns.substring(with: NSRange(location: block.start, length: position - block.start)) + insert
            + ns.substring(with: NSRange(location: position, length: tail - position))
          if sessionFingerprint(Data(candidate.utf8)) == hash {
            output.insert(insert, at: position)
            return k
          }
        }
      }
      return nil
    }
    guard let match, match.range.location < limit else {
      if block.tags.isEmpty {
        tags.append([])
        ranges.append(NSRange(location: block.start + shift, length: block.length))
        continue
      }
      guard let inserted = recover() else { return nil }
      tags.append([])
      ranges.append(NSRange(location: block.start + shift, length: block.length - inserted))
      shift -= inserted
      continue
    }
    let found = sortedTags(
      parseTagsValue(output.substring(with: match.range(at: 1)).replacingOccurrences(of: "\r", with: "")))
    let before = output.length
    if block.tags.isEmpty {
      // The block had no tags: the line disappears with one adjacent empty line, as when rendering.
      var remove = match.range
      let ns = output as NSString
      if NSMaxRange(remove) < ns.length, ns.character(at: NSMaxRange(remove)) == 10 { remove.length += 1 }
      output.deleteCharacters(in: remove)
      let at = remove.location
      let now = output as NSString
      if now.length > at, now.substring(from: at).hasPrefix("\n") {
        output.deleteCharacters(in: NSRange(location: at, length: 1))
      } else if now.length >= at + 2, now.substring(from: at).hasPrefix("\r\n") {
        output.deleteCharacters(in: NSRange(location: at, length: 2))
      } else if at >= 2, now.substring(to: at).hasSuffix("\n\n") {
        output.deleteCharacters(in: NSRange(location: at - 1, length: 1))
      } else if at >= 4, now.substring(to: at).hasSuffix("\r\n\r\n") {
        output.deleteCharacters(in: NSRange(location: at - 2, length: 2))
      }
    } else {
      let saved = output as String
      let cr = (output.substring(with: match.range).hasSuffix("\r") ? "\r" : "")
      output.replaceCharacters(in: match.range, with: line + cr)
      // The found line may belong to the next session (its own was deleted); the block fingerprint decides.
      if let hash = block.hash, block.start + block.length <= output.length,
        sessionFingerprint(Data(output.substring(with: NSRange(location: block.start, length: block.length)).utf8))
          != hash
      {
        output.setString(saved)
        if let inserted = recover() {
          tags.append([])
          ranges.append(NSRange(location: block.start + shift, length: block.length - inserted))
          shift -= inserted
          continue
        }
        output.replaceCharacters(in: match.range, with: line + cr)
      }
    }
    let delta = before - output.length
    tags.append(found)
    ranges.append(NSRange(location: block.start + shift, length: block.length + delta))
    shift += delta
  }
  return (output as String, tags, ranges)
}
