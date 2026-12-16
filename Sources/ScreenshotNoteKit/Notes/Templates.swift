import AppKit

/// Výchozí šablony pro nové složky: lokálně bez účtu, s účtem z /api/v1/account/templates.
final class TemplateDefaults {
  static var shared = TemplateDefaults()
  private struct Remote: Codable {
    let session_template: String?
    let file_template: String?
    let revision: String?
    // Šablony položek; items = server je zná (starší server cizí klíče odmítne).
    var comment_template: String? = nil
    var image_template: String? = nil
    var items = false
    enum CodingKeys: String, CodingKey {
      case session_template, file_template, revision, comment_template, image_template
    }
    init(
      session_template: String?, file_template: String?, revision: String?, comment_template: String? = nil,
      image_template: String? = nil, items: Bool = false
    ) {
      self.session_template = session_template
      self.file_template = file_template
      self.revision = revision
      self.comment_template = comment_template
      self.image_template = image_template
      self.items = items
    }
    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      session_template = try c.decodeIfPresent(String.self, forKey: .session_template)
      file_template = try c.decodeIfPresent(String.self, forKey: .file_template)
      revision = try c.decodeIfPresent(String.self, forKey: .revision)
      comment_template = try c.decodeIfPresent(String.self, forKey: .comment_template)
      image_template = try c.decodeIfPresent(String.self, forKey: .image_template)
      items = c.contains(.comment_template) && c.contains(.image_template)
    }
    // Vestavěná šablona se posílá jako explicitní null.
    func encode(to encoder: Encoder) throws {
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(session_template, forKey: .session_template)
      try c.encode(file_template, forKey: .file_template)
      try c.encode(revision, forKey: .revision)
      if items {
        try c.encode(comment_template, forKey: .comment_template)
        try c.encode(image_template, forKey: .image_template)
      }
    }
  }
  private struct Envelope: Decodable { let data: Remote }
  private let store: UserDefaults
  private let connection: () -> CloudConnection?
  private let request: (CloudEndpoint, String, String) async throws -> Data
  private let send: (CloudEndpoint, String, String, Data) async throws -> Data
  init(
    store: UserDefaults = .standard, connection: @escaping () -> CloudConnection? = { CloudLibrary.shared.connection },
    request: @escaping (CloudEndpoint, String, String) async throws -> Data = { endpoint, path, token in
      try await CloudTransport.shared.request(endpoint, path, token: token)
    },
    send: @escaping (CloudEndpoint, String, String, Data) async throws -> Data = { endpoint, path, token, body in
      try await CloudTransport.shared.request(endpoint, path, method: "PUT", token: token, body: body)
    }
  ) {
    self.store = store
    self.connection = connection
    self.request = request
    self.send = send
  }
  // nil znamená vestavěnou šablonu.
  var session: String? { store.string(forKey: "defaultSessionTemplate") }
  var file: String? { store.string(forKey: "defaultFileTemplate") }
  var effectiveSession: String { session ?? defaultMarkdownTemplate }
  var effectiveFile: String { file ?? defaultCombinedTemplate }
  var comment: String? { store.string(forKey: "defaultCommentTemplate") }
  var image: String? { store.string(forKey: "defaultImageTemplate") }
  /// Kopie výchozích šablon pro novou složku (šablona relace, šablona souboru nebo nil).
  var newFolderTemplates: (String, String?) { (effectiveSession, file) }
  private var revision: String? { store.string(forKey: "defaultTemplatesRevision") }
  private var remoteItems: Bool { store.bool(forKey: "defaultItemTemplatesRemote") }
  private func keep(_ session: String?, _ file: String?, revision: String?) {
    for (key, value) in [
      ("defaultSessionTemplate", session), ("defaultFileTemplate", file), ("defaultTemplatesRevision", revision),
    ] { if let value { store.set(value, forKey: key) } else { store.removeObject(forKey: key) } }
  }
  private func keepItems(_ comment: String?, _ image: String?) {
    for (key, value) in [("defaultCommentTemplate", comment), ("defaultImageTemplate", image)] {
      if let value { store.set(value, forKey: key) } else { store.removeObject(forKey: key) }
    }
  }
  static func valid(session: String, file: String) -> Bool {
    ["{title}", "{screenshots}", "{text}"].allSatisfy { session.contains($0) } && session.count <= 20000
      && validCombinedTemplate(file)
  }
  /// Účet má přednost; starý server bez endpointu nechá lokální hodnoty.
  @MainActor func refresh() async {
    guard let c = connection(), c.ownerID != nil, let endpoint = CloudEndpoint(c.endpoint),
      let data = try? await request(endpoint, "/api/v1/account/templates", c.token),
      let remote = try? JSONDecoder().decode(Envelope.self, from: data).data
    else { return }
    keep(remote.session_template, remote.file_template, revision: remote.revision)
    store.set(remote.items, forKey: "defaultItemTemplatesRemote")
    if remote.items { keepItems(remote.comment_template, remote.image_template) }
  }
  /// Uloží výchozí šablony; vestavěné hodnoty se ukládají jako null.
  @MainActor func save(
    session: String, file: String, comment: String = defaultCommentTemplate, image: String = defaultImageTemplate
  ) async throws {
    guard Self.valid(session: session, file: file) else {
      throw CloudFailure(
        L("Šablona relace musí obsahovat {title}, {screenshots} a {text}; šablona souboru {sessions} právě jednou."))
    }
    guard validTagLines(session) else { throw CloudFailure(tagLineProblem) }
    guard checkItemTemplate("comment", comment).valid, checkItemTemplate("image", image).valid else {
      throw CloudFailure(L("Šablona obrázku musí obsahovat {image}."))
    }
    let sessionValue = session == defaultMarkdownTemplate ? nil : session
    let fileValue = file == defaultCombinedTemplate ? nil : file
    let commentValue = comment == defaultCommentTemplate ? nil : comment
    let imageValue = image == defaultImageTemplate ? nil : image
    guard let c = connection(), c.ownerID != nil, let endpoint = CloudEndpoint(c.endpoint) else {
      keep(sessionValue, fileValue, revision: nil)
      keepItems(commentValue, imageValue)
      return
    }
    // První uložení na účet má revizi "0".
    let body = try JSONEncoder().encode(
      Remote(
        session_template: sessionValue, file_template: fileValue, revision: revision ?? "0",
        comment_template: commentValue, image_template: imageValue, items: remoteItems))
    do {
      let data = try await send(endpoint, "/api/v1/account/templates", c.token, body)
      let remote = try JSONDecoder().decode(Envelope.self, from: data).data
      keep(remote.session_template, remote.file_template, revision: remote.revision)
      // Starší server šablony položek nezná; zůstanou na tomto Macu.
      keepItems(
        remote.items ? remote.comment_template : commentValue, remote.items ? remote.image_template : imageValue)
    } catch let failure as CloudFailure where failure.status == 409 {
      await refresh()
      throw CloudFailure(L("Změněno jinde. Načetl jsem novou verzi."), status: 409, code: failure.code)
    }  // Server bez výchozích šablon: hodnoty zůstanou aspoň na tomto Macu.
    catch let failure as CloudFailure where failure.status == 404 {
      keep(sessionValue, fileValue, revision: nil)
      keepItems(commentValue, imageValue)
    }
  }
  /// Po odhlášení zůstanou poslední hodnoty účtu jako lokální.
  func forgetAccount() { store.removeObject(forKey: "defaultTemplatesRevision") }
}

/// Nápověda proměnných šablon pro editor; jediné místo textu.
var tagLineProblem: String { L("Řádek s {tags} nesmí obsahovat jinou proměnnou relace.") }
var sessionTemplateHint: String {
  L("Proměnné: {title}, {tags}, {screenshots}, {text}, {comments}, {author}, {context}, {issues}")
}
var commentTemplateHint: String { L("Proměnné: {text}, {name}, {date} (podle jazyka aplikace)") }
var imageTemplateHint: String {
  L("Proměnné: {image} (povinná), {description}, {comments}, {number}, {context}, {elements}")
}
var fileTemplateHint: String { L("Proměnné: {folderName}, {folderDescription}, {sessions}") }
/// Počet relací ve složce, kterých se změna šablony týká.
func indexedSessionCount(_ topic: Topic) -> Int {
  let folder = SessionIndex.key(topic.destination)
  if let id = topic.cloudFolderID?.uuidString.lowercased() {
    return SessionIndex.shared.all.filter { $0.isCloud && $0.folder == id && $0.trashed != true }.count
  }
  return SessionIndex.shared.all.filter { !$0.isCloud && SessionIndex.key($0.directory) == folder }.count
}
/// Přerenderuje relace lokální složky novou šablonou; upravené dostanou vedle soubor _template.md.
@discardableResult func rerenderFolder(_ topic: Topic, previous: Topic) -> (updated: Int, edited: Int) {
  guard topic.cloudFolderID == nil else { return (0, 0) }
  migrateLegacyMarkers(in: topic.destination)
  let index = SessionIndex.shared
  let folder = SessionIndex.key(topic.destination)
  let template = topic.markdownTemplate ?? defaultMarkdownTemplate
  let imageTemplate = topic.imageTemplate
  let records = index.all.filter { !$0.isCloud && SessionIndex.key($0.directory) == folder }
  func body(_ r: SessionRecord) -> String {
    let rendered = screenshotsWithContext(
      r.images, r.images.map { r.notes[$0] ?? "" }, assets: r.directory.appendingPathComponent("assets"),
      imageTemplate: imageTemplate)
    return renderSessionTemplate(
      template, title: r.title, screenshots: rendered.screenshots, text: r.comment, context: rendered.context,
      tags: r.tags ?? [])
  }
  func exact(_ r: SessionRecord, _ ns: NSString) -> Bool {
    r.start >= 0 && r.start + r.length <= ns.length
      && sessionFingerprint(Data(ns.substring(with: NSRange(location: r.start, length: r.length)).utf8)) == r.hash
  }
  var updated = 0
  var edited = 0
  index.batch {
    for (path, group) in Dictionary(grouping: records, by: \.file) {
      let file = URL(fileURLWithPath: path)
      guard let text = (try? boundedData(file, max: markdownReadLimit)).flatMap({ String(data: $0, encoding: .utf8) })
      else { continue }
      let ns = text as NSString
      let stem = (file.lastPathComponent as NSString).deletingPathExtension
      // Ručně změněné štítky se převezmou, jiná úprava dál vede na _template.
      let kept = group.filter { exact($0, ns) }.map { NSRange(location: $0.start, length: $0.length) }
      let blocks = group.map { exact($0, ns) ? $0 : (refreshedTags($0, in: ns, avoid: kept) ?? $0) }.sorted {
        $0.start < $1.start
      }
      let sidecar = file.deletingLastPathComponent().appendingPathComponent(stem + "_template.md")
      if blocks.count == 1 && !blocks[0].combined {
        var r = blocks[0]
        let next = body(r)
        guard exact(r, ns), r.start == 0, r.length == ns.length else {
          if bestEffort("template copy write", { _ = try writeGeneratedCopy(Data(next.utf8), to: sidecar) }) {
            edited += 1
          }
          continue
        }
        guard bestEffort("template rewrite", { try Data(next.utf8).write(to: file, options: .atomic) }) else {
          continue
        }
        r.length = (next as NSString).length
        r.hash = sessionFingerprint(Data(next.utf8))
        r.heading = firstLine(next)
        r.template = template
        r.imageTemplate = imageTemplate
        index.put(r)
        writeSessionTag(file, r.id)
        updated += 1
        continue
      }
      // Společný soubor se přepíše jen tehdy, když odpovídá přesně tomu, co aplikace zapsala.
      let (oldHeader, oldFooter) = combinedTemplateParts(
        previous.combinedTemplate ?? defaultCombinedTemplate, folderName: previous.name,
        folderDescription: previous.detail)
      let (header, footer) = combinedTemplateParts(
        topic.combinedTemplate ?? defaultCombinedTemplate, folderName: topic.name, folderDescription: topic.detail)
      let old = blocks.map {
        ns.substring(
          with: NSRange(location: min($0.start, ns.length), length: max(0, min($0.length, ns.length - $0.start))))
      }
      let pristine =
        blocks.allSatisfy { exact($0, ns) } && oldHeader + old.joined(separator: "\n\n---\n\n") + oldFooter == text
      var output = header
      var placed: [(SessionRecord, Int, String)] = []
      for (i, r) in blocks.enumerated() {
        if i > 0 { output += "\n\n---\n\n" }
        let value = body(r)
        placed.append((r, (output as NSString).length, value))
        output += value
      }
      output += footer
      if !pristine {
        if bestEffort("template copy write", { _ = try writeGeneratedCopy(Data(output.utf8), to: sidecar) }) {
          edited += max(1, blocks.filter { !exact($0, ns) }.count)
        }
        continue
      }
      guard bestEffort("template rewrite", { try Data(output.utf8).write(to: file, options: .atomic) }) else {
        continue
      }
      for (r, start, value) in placed {
        var next = r
        next.start = start
        next.length = (value as NSString).length
        next.hash = sessionFingerprint(Data(value.utf8))
        next.heading = firstLine(value)
        next.template = template
        next.imageTemplate = imageTemplate
        next.footer = footer
        index.put(next)
        updated += 1
      }
      tagCombinedFile(file)
    }
  }
  return (updated, edited)
}

/// Záznam místní relace se štítky z disku, když se blok liší jen řádkem {tags}; jinak nil.
func refreshedTags(_ r: SessionRecord, in ns: NSString, avoid: [NSRange] = []) -> SessionRecord? {
  guard let (range, _) = locateSession(r, in: ns, avoid: avoid) else { return nil }
  let text = ns.substring(with: range)
  guard let values = extractTemplateValues(r.template, from: text, tags: r.tags ?? []) else { return nil }
  // Chybějící řádek je jiný případ než prázdný řádek „Tags: “.
  let raw = values["{tags}"]
  guard raw.map({ !$0.contains("{") && !$0.contains("\n") }) ?? true else { return nil }
  // Porovnání s původním zápisem a doslovným řádkem štítků; pořadí se srovná až přegenerováním.
  let literal =
    raw.map { effectiveSessionTemplate(r.template).replacingOccurrences(of: "{tags}", with: $0) }
    ?? templateWithoutTags(effectiveSessionTemplate(r.template))
  let rendered = screenshotsWithContext(
    r.images, r.images.map { r.notes[$0] ?? "" }, assets: r.directory.appendingPathComponent("assets"),
    imageTemplate: r.imageTemplate)
  guard
    renderSessionTemplate(
      literal, title: r.title, screenshots: rendered.screenshots, text: r.comment, context: rendered.context) == text
  else { return nil }
  let tags = sortedTags(parseTagsValue(raw ?? ""))
  var next = r
  next.start = range.location
  next.length = range.length
  next.hash = sessionFingerprint(Data(text.utf8))
  next.heading = firstLine(text)
  next.tags = tags.isEmpty ? nil : tags
  return next
}
