import CryptoKit
import Foundation

private struct UploadStatus: Decodable {
  let session_id: UUID
  let state: String
  let manifest_digest: String
  let confirmed_indices: [Int]
}
/// Ořízne přílohu podle politiky složky (JSON přepíše na místě); false = přílohu vynechat.
func restrictContextFile(_ url: URL, har: Bool, policy: ContextPolicy) -> Bool {
  if har && !policy.includeNetwork { return false }
  guard let data = try? Data(contentsOf: url),
    var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  else { return false }
  // Soubor se přepíše jen při skutečné změně, jinak zůstanou bajty i hash.
  var changed = false
  if har {
    guard !policy.includeBodies, var log = object["log"] as? [String: Any],
      let entries = log["entries"] as? [[String: Any]]
    else { return true }
    log["entries"] = entries.map { entry -> [String: Any] in
      var entry = entry
      if var request = entry["request"] as? [String: Any], request.removeValue(forKey: "postData") != nil {
        entry["request"] = request
        changed = true
      }
      if var response = entry["response"] as? [String: Any], var content = response["content"] as? [String: Any],
        content.removeValue(forKey: "text") != nil
      {
        response["content"] = content
        entry["response"] = response
        changed = true
      }
      return entry
    }
    object["log"] = log
  } else {
    if !policy.includeConsole, (object["console"] as? [Any])?.isEmpty == false {
      object["console"] = []
      changed = true
    }
    if !policy.includeNetwork, var summary = object["summary"] as? [String: Any],
      (summary["failedRequests"] as? [Any])?.isEmpty == false
    {
      summary["failedRequests"] = []
      object["summary"] = summary
      changed = true
    }
    if !policy.includeElements, (object["elements"] as? [Any])?.isEmpty == false {
      object["elements"] = []
      changed = true
    } else if policy.includeElements, !policy.includeElementText, let elements = object["elements"] as? [[String: Any]],
      elements.contains(where: { $0["name"] != nil || $0["text"] != nil })
    {
      object["elements"] = elements.map {
        var e = $0
        e.removeValue(forKey: "name")
        e.removeValue(forKey: "text")
        return e
      }
      changed = true
    }
  }
  guard changed else { return true }
  guard let output = try? JSONSerialization.data(withJSONObject: object) else { return false }
  return (try? output.write(to: url, options: .atomic)) != nil
}
/// Vlastní hlavičky a query parametry cílové složky už musí být v politice, se kterou rozšíření kontext pořídilo.
func contextRedactionCovers(_ bundle: URL, policy: ContextPolicy) -> Bool {
  let wanted = { (names: [String]) in Set(names.map { $0.lowercased() }) }
  if policy.redactHeaders.isEmpty && policy.redactQueryParams.isEmpty { return true }
  guard let data = try? boundedData(bundle, max: CloudAttachment.limit),
    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
    let used = object["policy"] as? [String: Any]
  else { return false }
  let headers = wanted(used["redactHeaders"] as? [String] ?? [])
  let params = wanted(used["redactQueryParams"] as? [String] ?? [])
  return wanted(policy.redactHeaders).isSubset(of: headers) && wanted(policy.redactQueryParams).isSubset(of: params)
}
/// Před odesláním znovu podle aktuální politiky složky; mezitím mohl uživatel kontext vypnout nebo přidat redakci.
func cloudAttachmentAllowed(_ directory: URL, index: Int, folder: UUID?) -> Bool {
  guard let folder else { return true }
  let policy = CloudContextPolicies.policy(folder)
  return policy.enabled
    && contextRedactionCovers(directory.appendingPathComponent("\(index).context.json"), policy: policy)
}
/// Příloha položky v cloudu: kontext (`.context.json`, `.har`), video (`.mp4`) nebo klíčový snímek (`.frame-N.png`), soubor `<index>.<přípona>` ve složce jobu.
struct CloudAttachment: Codable, Equatable {
  static let limit = 16 * 1024 * 1024, videoLimit = 16 * 1024 * 1024, frameLimit = 4 * 1024 * 1024
  let index: Int
  let kind: String
  let bytes: Int
  let sha256: String
  /// Snímek: čas ve videu a sha256 videa, ke kterému patří.
  var timestampMs: Int? = nil
  var video: String? = nil
  /// Video: délka a rozměry, aby šlo odloženou úlohu uložit lokálně i s videem.
  var durationMs: Int? = nil
  var width: Int? = nil
  var height: Int? = nil
  var startedAtMs: Int64? = nil
  var filename: String {
    "\(index)." + (kind == "har" ? "har" : kind == "context" ? "context.json" : kind == "video" ? "mp4" : kind + ".png")
  }
  var isContext: Bool { kind == "context" || kind == "har" }
  static func validKind(_ kind: String) -> Bool {
    ["context", "har", "video"].contains(kind)
      || kind.range(of: "^frame-([1-9]|1[0-2])$", options: .regularExpression) != nil
  }
  var sizeLimit: Int { kind == "video" ? Self.videoLimit : isContext ? Self.limit : Self.frameLimit }
  var contentType: String { kind == "video" ? "video/mp4" : isContext ? "application/json" : "image/png" }
}
private struct CommittedUpload: Codable {
  let owner: UUID
  let origin: String
  let id: UUID
  let folder: UUID?
  let digest: String
}
extension CloudLibrary {
  private func committedFile(_ id: UUID, _ c: CloudConnection) -> URL {
    let name = SHA256.hash(data: Data((c.endpoint + (c.ownerID?.uuidString ?? "") + id.uuidString).utf8)).map {
      String(format: "%02x", $0)
    }.joined()
    return queue.appendingPathComponent(".committed").appendingPathComponent(name)
  }
  func isCommitted(_ id: UUID, folder: UUID?) -> Bool {
    guard let c = connection, let data = try? Data(contentsOf: committedFile(id, c)), data.count < 1024,
      let receipt = try? JSONDecoder().decode(CommittedUpload.self, from: data)
    else { return false }
    return receipt.owner == c.ownerID && receipt.origin == c.endpoint && receipt.id == id && receipt.folder == folder
      && receipt.digest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
  }
  @discardableResult func enqueue(
    _ draft: Draft, root: URL, sessionID: UUID = UUID(), folders: [Topic]? = nil, base: [String]? = nil,
    revision: String? = nil, original: CloudEdit.Fields? = nil
  ) throws -> UUID {
    try requireAccount()
    guard let c = connection, let owner = c.ownerID else { throw CloudFailure.invalid }
    guard (1...30).contains(draft.images.count) else {
      throw CloudFailure(L("Cloudová relace může obsahovat 1 až 30 snímků. Lokální ukládání tento limit nemá."))
    }
    let id = sessionID
    let title = draft.title?.trimmingCharacters(in: .whitespacesAndNewlines)
    if stopped(draft.topic?.cloudFolderID, id) { throw Self.stoppedFailure }
    // Nová cloudová relace musí patřit do cloudové složky.
    guard base != nil || draft.topic?.cloudFolderID != nil else {
      throw CloudFailure(
        L("Do cloudu lze ukládat jen do cloudové složky. Vyber cloudovou složku; poznámka zůstává uložená lokálně."),
        code: .folderRequired)
    }
    if base == nil && isCommitted(id, folder: draft.topic?.cloudFolderID) { return id }
    if let base {
      guard draft.images.count > base.count else {
        throw CloudFailure(L("Přidej do cloudové relace alespoň jeden nový snímek."))
      }
    }
    // Selektor a texty prvků jdou do cloudu jen se zapnutým kontextem složky.
    let policy = draft.topic?.effectiveContextPolicy
    let withContext = policy != nil
    // Selektor a texty prvků jen tehdy, když je cílová složka povoluje.
    let pageData = policy.map { $0.includeElements && $0.includeElementText } ?? false
    let captions = draft.images.map {
      captionWithElements(
        draft.imageNotes?[$0] ?? "", image: root.appendingPathComponent($0),
        pageData: pageData && fm.fileExists(atPath: contextSidecars(root.appendingPathComponent($0))[0].path),
        areas: true)
    }
    func valid(_ s: String, _ points: Int, _ bytes: Int) -> Bool {
      !s.contains("\0") && s.unicodeScalars.count <= points && s.utf8.count <= bytes
    }
    // Bez zadaného názvu: prázdný pro AI návrh nové relace, jinak výchozí název složky.
    // Doplnění AI relace bez názvu nechá název prázdný, aby ho AI mohla dodat.
    let heading = DefaultTitle.cloudTitle(title, topic: draft.topic, allowAI: true)
    let config = draft.topic?.name ?? ""
    let template = draft.topic?.markdownTemplate ?? defaultMarkdownTemplate
    guard valid(heading, 500, 2000), valid(draft.comment, 100000, 100000), valid(config, 200, 800),
      valid(template, 100000, 100000),
      captions.allSatisfy(CloudManifest.captionWithinLimits)
    else { throw CloudFailure(L("Text relace překračuje cloudový limit. Lokální data zůstávají zachovaná.")) }
    let staging = queue.appendingPathComponent("." + id.uuidString, isDirectory: true)
    try? fm.removeItem(at: staging)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: staging) }
    var images: [CloudManifest.Image] = []
    var bytes = 0
    var attachments: [CloudAttachment] = []
    for (index, filename) in draft.images.enumerated() {
      guard URL(fileURLWithPath: filename).lastPathComponent == filename, !filename.contains("/") else {
        throw CloudFailure.invalid
      }
      let data: Data
      if let base, index < base.count {
        // Původní snímky se posílají bajtově shodné se serverem, bez nového kódování.
        var raw = try boundedData(root.appendingPathComponent(filename), max: 52_428_800)
        // Převzatá místní kopie může mít originál; serverové bajty z něj vzniknou převodem.
        // Relace nahrané před zachováním DPI mají na serveru bajty bez pHYs.
        if sessionFingerprint(raw) != base[index],
          let normalized = [true, false].lazy.compactMap({
            try? cloudImage(root.appendingPathComponent(filename), density: $0)
          }).first(where: { sessionFingerprint($0) == base[index] })
        {
          raw = normalized
        }
        data = raw
        guard sessionFingerprint(data) == base[index] else {
          throw CloudFailure(
            L("U cloudové relace lze jen přidávat nové snímky. Původní snímky nelze upravit, odebrat ani přeřadit."))
        }
      } else {
        data = try cloudImage(root.appendingPathComponent(filename))
      }
      bytes += data.count
      guard bytes <= 100_000_000 else {
        throw CloudFailure(L("Relace překračuje limit 100 MB pro jeden cloudový přenos."))
      }
      try data.write(to: staging.appendingPathComponent("\(index + 1).png"), options: .atomic)
      images.append(.init(index: index + 1, bytes: data.count, sha256: sessionFingerprint(data)))
      // Původní snímky už přílohy na serveru mají; nové je přibalí podle politiky složky.
      // Kontext pořízený bez vlastní redakce cílové složky se neposílá vůbec (ani HAR).
      let sides = contextSidecars(root.appendingPathComponent(filename))
      if withContext, index >= (base?.count ?? 0), policy.map({ contextRedactionCovers(sides[0], policy: $0) }) ?? true
      {
        for (kind, source) in zip(["context", "har"], sides) where fm.fileExists(atPath: source.path) {
          let staged = staging.appendingPathComponent("\(index + 1)." + (kind == "har" ? "har" : "context.json"))
          // Příloha nad limit cloudu se vynechá; snímek se uloží bez ní.
          guard let raw = try? boundedData(source, max: CloudAttachment.limit) else { continue }
          try raw.write(to: staged, options: .atomic)
          // Ořez z editoru posune capture stejně jako lokální export, jinak by mapa po stažení neseděla.
          if kind == "context" {
            adjustContextCapture(staged, annotations: annotationSidecar(root.appendingPathComponent(filename)))
          }
          // Kontext pořízený pro jinou složku se ořízne podle politiky cílové cloudové složky.
          if let policy, !restrictContextFile(staged, har: kind == "har", policy: policy) {
            try? fm.removeItem(at: staged)
            continue
          }
          guard let side = try? boundedData(staged, max: CloudAttachment.limit) else {
            try? fm.removeItem(at: staged)
            continue
          }
          attachments.append(
            CloudAttachment(index: index + 1, kind: kind, bytes: side.count, sha256: sessionFingerprint(side)))
        }
      }
      // Video nové položky: MP4 a klíčové snímky s časem; nezávisí na politice kontextu z prohlížeče.
      let video = videoSidecars(root.appendingPathComponent(filename))
      // Video nad limit cloudu nezahodíme potichu: uložení selže a koncept zůstane.
      if index >= (base?.count ?? 0), readVideoInfo(video[1]) != nil,
        let size = try? video[0].resourceValues(forKeys: [.fileSizeKey]).fileSize, size > CloudAttachment.videoLimit
      {
        throw CloudFailure(
          LF(
            "Video položky %ld je větší než 16 MB a do cloudu ho nelze nahrát. Ulož ho do místní složky nebo nahraj kratší záznam.",
            index + 1))
      }
      // Nečitelné video se taky nezahodí potichu.
      if index >= (base?.count ?? 0), fm.fileExists(atPath: video[0].path),
        readVideoInfo(video[1]) == nil || (try? boundedData(video[0], max: CloudAttachment.videoLimit)) == nil
      {
        throw CloudFailure(
          LF("Video položky %ld se nepodařilo připravit k nahrání. Ulož ho do místní složky.", index + 1))
      }
      if index >= (base?.count ?? 0), let info = readVideoInfo(video[1]),
        let mp4 = try? boundedData(video[0], max: CloudAttachment.videoLimit)
      {
        try mp4.write(to: staging.appendingPathComponent("\(index + 1).mp4"), options: .atomic)
        let videoHash = sessionFingerprint(mp4)
        attachments.append(
          CloudAttachment(
            index: index + 1, kind: "video", bytes: mp4.count, sha256: videoHash, durationMs: info.durationMs,
            width: info.width, height: info.height, startedAtMs: info.startedAtMs))
        for (offset, frame) in info.frames.prefix(RecordingLimits.maxFrames).enumerated() {
          guard let png = try? boundedData(video[1].appendingPathComponent(frame.file), max: CloudAttachment.frameLimit)
          else { continue }
          let item = CloudAttachment(
            index: index + 1, kind: "frame-\(offset + 1)", bytes: png.count, sha256: sessionFingerprint(png),
            timestampMs: frame.ms, video: videoHash)
          try png.write(to: staging.appendingPathComponent(item.filename), options: .atomic)
          attachments.append(item)
        }
      }
    }
    if let folder = draft.topic?.cloudFolderID {
      // Osobní nebo týmová složka aktivního účtu; owner relace odvodí server z folder_id.
      guard draft.topic?.cloudOrigin == c.endpoint,
        (folders ?? CloudFolders.shared.topics).contains(where: {
          $0.cloudFolderID == folder && $0.cloudOwnerID == draft.topic?.cloudOwnerID && $0.cloudOrigin == c.endpoint
        })
      else { throw CloudFailure.invalid }
    }
    // Doplnění nese revizi stažené relace, aby nepřepsalo úpravy z webu.
    var manifest = CloudManifest(
      title: heading, comment: draft.comment, configuration: config, template: template, captions: captions,
      images: images, folder_id: draft.topic?.cloudFolderID, base_images: base?.count,
      revision: base != nil && CloudManifest.validRevision(revision) ? revision : nil)
    // Nová relace jde rovnou do zvolené podsložky, pokud ji složka pořád má.
    if base == nil, let key = draft.subfolder, let id = UUID(uuidString: key), let folder = draft.topic?.cloudFolderID,
      (folders ?? CloudFolders.shared.topics).first(where: {
        $0.cloudFolderID == folder && $0.cloudOwnerID == draft.topic?.cloudOwnerID
      })?.subfolders?.contains(where: { $0.id == id }) == true
    {
      manifest.subfolder_id = id
    }
    guard manifest.fitsRequest else {
      throw CloudFailure(L("Text relace překračuje cloudový limit. Lokální data zůstávají zachovaná."))
    }
    let job = CloudJob(
      schemaVersion: 1, endpoint: c.endpoint, ownerID: owner, sessionID: id, manifest: manifest,
      base: base != nil && original?.captions.count == base?.count ? original : nil,
      attachments: attachments.isEmpty ? nil : attachments)
    let final = queue.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    if fm.fileExists(atPath: final.path) {
      guard let existing = readJob(final), existing.ownerID == owner, existing.endpoint == c.endpoint,
        existing.manifest == manifest
      else {
        throw base == nil
          ? CloudFailure.invalid
          : CloudFailure(L("Předchozí doplnění této relace ještě čeká na nahrání. Zkus to znovu po jeho dokončení."))
      }
      return id
    }
    try JSONEncoder().encode(job).write(to: staging.appendingPathComponent("job.json"), options: .atomic)
    try fm.moveItem(at: staging, to: final)
    // Mazání příloh až po úspěšném zařazení doplnění.
    if base != nil { try enqueueAttachmentRemoval(draft, sessionID: id) }
    didChange?()
    return id
  }
  /// Chyba jedné úlohy: trvalá se po opakování odloží, přechodná počká; true zastaví celou frontu.
  @MainActor func jobFailed(_ error: Error, key: String, directory: URL, job: CloudJob) throws -> Bool {
    let (stop, parkIt) = noteFailure(error, key: key)
    if stop { return true }
    let message =
      (error as? CloudFailure)?.message ?? L("Přenos se nezdařil. Lokální fronta zůstává zachovaná pro další pokus.")
    if parkIt {
      parkJobOrHold(
        directory, job,
        reason: (error as? CloudFailure)?.status == 413
          ? LF("Relace „%@“ se nenahrála: %@", job.manifest.title, message)
          : LF("Nahrání relace „%@“ opakovaně selhalo: %@", job.manifest.title, message))
    } else {
      drainFailure = message
    }
    return false
  }
  /// Vrací čekání na AI název nové relace; úloha je z fronty pryč už po nahrání.
  @MainActor func upload(
    _ directory: URL, _ original: CloudJob, endpoint: CloudEndpoint, connection c: CloudConnection, owner: UUID
  ) async throws -> Task<Void, Never>? {
    var job = original
    let path = "/api/v1/uploads/" + job.sessionID.uuidString.lowercased()
    let created = try await CloudTransport.shared.request(
      endpoint, path, method: "PUT", token: c.token, body: JSONEncoder().encode(job.manifest))
    var state = try APIEnvelope<UploadStatus>.decode(created)
    func validate(_ state: UploadStatus) throws {
      guard state.session_id == job.sessionID,
        state.manifest_digest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
        job.manifestDigest == nil || job.manifestDigest == state.manifest_digest,
        Set(state.confirmed_indices).count == state.confirmed_indices.count,
        state.confirmed_indices.allSatisfy({ $0 >= 1 && $0 <= job.manifest.images.count }),
        ["uploading", "committed"].contains(state.state)
      else { throw CloudFailure.invalid }
    }
    try validate(state)
    if job.manifestDigest == nil {
      job.manifestDigest = state.manifest_digest
      try JSONEncoder().encode(job).write(to: directory.appendingPathComponent("job.json"), options: .atomic)
    }
    if state.state != "committed" {
      for image in job.manifest.images where !state.confirmed_indices.contains(image.index) {
        let file = directory.appendingPathComponent("\(image.index).png")
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard data.count == image.bytes, sessionFingerprint(data) == image.sha256 else { throw CloudFailure.invalid }
        _ = try await CloudTransport.shared.request(
          endpoint, path + "/images/\(image.index)", method: "PUT", token: c.token, file: file)
      }
      let committed = try await CloudTransport.shared.request(
        endpoint, path + "/commit", method: "POST", token: c.token)
      state = try APIEnvelope<UploadStatus>.decode(committed)
      try validate(state)
    }
    guard state.state == "committed", job.manifestDigest == state.manifest_digest,
      Set(state.confirmed_indices) == Set(job.manifest.images.map(\.index))
    else { throw CloudFailure.invalid }
    // Doplněná relace přepíše účtenku novým digestem; ID relace zůstává.
    let receipt = committedFile(job.sessionID, c)
    try fm.createDirectory(
      at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
    )
    // Složka se stáhne po uložení, i když přílohy ještě selžou.
    if let folder = job.manifest.folder_id { uploadedFolders.insert(folder) } else { changedAll = true }
    try JSONEncoder().encode(
      CommittedUpload(
        owner: owner, origin: c.endpoint, id: job.sessionID, folder: job.manifest.folder_id,
        digest: state.manifest_digest)
    ).write(to: receipt, options: .atomic)
    // Přílohy až po commitu a účtence; dočasná chyba nechá job ve frontě, opakování pošle znovu, stejný hash server jen potvrdí.
    var videoRejected: String? = nil
    var rejectedVideos = Set<Int>()
    for item in job.attachments ?? [] {
      let file = directory.appendingPathComponent(item.filename)
      guard CloudAttachment.validKind(item.kind),
        !item.isContext || cloudAttachmentAllowed(directory, index: item.index, folder: job.manifest.folder_id)
      else { continue }
      // Snímky k odmítnutému videu server nepřijme (409); job se hned odloží.
      if item.kind.hasPrefix("frame-"), rejectedVideos.contains(item.index) { continue }
      guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.count == item.bytes,
        data.count <= item.sizeLimit, sessionFingerprint(data) == item.sha256
      else { continue }
      var headers = ["Content-Type": item.contentType, "x-bytes": String(item.bytes), "x-sha256": item.sha256]
      if let ms = item.timestampMs, let video = item.video {
        headers["x-timestamp-ms"] = String(ms)
        headers["x-video-sha256"] = video
      }
      if item.kind == "video", let started = item.startedAtMs { headers["x-started-at-ms"] = String(started) }
      do {
        _ = try await CloudTransport.shared.request(
          endpoint, "/api/v1/sessions/\(job.sessionID.uuidString.lowercased())/attachments/\(item.index)/\(item.kind)",
          method: "PUT", token: c.token, file: file,
          headers: headers)
      } catch let failure as CloudFailure where OutboxPolicy.disposition(for: failure, operation: .attachment) == .skip
      {
        // Odmítnutá příloha relaci neblokuje; snímky jsou už v cloudu, uživatel dostane hlášku.
        lastError =
          item.isContext
          ? LF("Kontext snímku %ld se do cloudu nenahrál: %@", item.index, failure.message)
          : LF("Video položky %ld se do cloudu nenahrálo: %@", item.index, failure.message)
        if item.kind == "video" {
          videoRejected = lastError
          rejectedVideos.insert(item.index)
        }
      }
    }
    // Odmítnuté video je jediná kopie záznamu; job se odloží, místo aby se smazal.
    if let videoRejected {
      parkJobOrHold(directory, job, reason: videoRejected, report: false)
      return nil
    }
    // Nová relace bez názvu (AI složka): AI název se čeká před stažením, souběžně s dalšími úlohami.
    try fm.removeItem(at: directory)
    guard job.manifest.base_images == nil, job.manifest.title.isEmpty else { return nil }
    let id = job.sessionID
    return Task { @MainActor in await self.requestAITitle(id, endpoint: endpoint, token: c.token) }
  }
  /// Server zkusí AI název hned; po 15 s nebo při chybě zůstane výchozí název a worker ho dodá později.
  @MainActor private func requestAITitle(_ id: UUID, endpoint: CloudEndpoint, token: String) async {
    let path = "/api/v1/sessions/" + id.uuidString.lowercased() + "/ai-title"
    let call = Task { try? await CloudTransport.shared.request(endpoint, path, method: "POST", token: token) }
    let limit = Task {
      try? await Task.sleep(nanoseconds: Self.aiTitleWait)
      call.cancel()
    }
    _ = await call.value
    limit.cancel()
  }
  /// Odloží úlohu; když se přesun nepovede, úloha zůstane ve frontě s odstupem (průchod pokračuje dalšími)
  /// a hláška netvrdí, že je odložená. report: hláška odložení do lastError. true = odloženo.
  @discardableResult func parkJobOrHold(_ directory: URL, _ job: CloudJob, reason: String, report: Bool = true)
    -> Bool
  {
    do {
      try park(directory, job, reason: reason)
      if report { lastError = reason }
      return true
    } catch {
      holdUnparked(error, key: "job:" + directory.lastPathComponent)
      lastError = Self.unparkedReason(job.manifest.title, error)
      return false
    }
  }
  func park(_ directory: URL, _ job: CloudJob, reason: String) throws {
    let target = try parkedLocation(job.sessionID.uuidString.lowercased())
    try fm.moveItem(at: directory, to: target)
    bestEffort("parked reason write") {
      try Data(reason.utf8).write(to: target.appendingPathComponent("reason.txt"), options: .atomic)
    }
    clearFailure("job:" + directory.lastPathComponent)
    didChange?()
  }
  @MainActor func rebase(_ directory: URL, _ job: CloudJob, endpoint: CloudEndpoint, token: String) async throws {
    guard let oldBase = job.manifest.base_images else { throw CloudFailure.invalid }
    let path = "/api/v1/sessions/" + job.sessionID.uuidString.lowercased()
    let remote = try APIEnvelope<RemoteSession>.decode(
      await CloudTransport.shared.request(endpoint, path, token: token, limit: CloudTransport.jsonLimit))
    guard remote.id == job.sessionID, remote.captions.count == remote.images.count,
      (1...30).contains(remote.images.count), remote.images.count >= oldBase,
      remote.images.enumerated().allSatisfy({
        $0.element.index == $0.offset + 1 && $0.element.path == path + "/images/\($0.offset+1)"
      })
    else { throw CloudFailure.invalid }
    let added = Array(job.manifest.images[oldBase...])
    let addedCaptions = Array(job.manifest.captions[oldBase...])
    guard remote.images.count + added.count <= 30 else {
      throw CloudFailure(L("Relace by po doplnění překročila cloudový limit 30 snímků."))
    }
    // Texty: základ je stažená verze, cizí jsou serverové, naše z úlohy; stejné pole změněné oběma je konflikt.
    let theirs = CloudEdit.Fields(title: remote.title, comment: remote.comment, captions: remote.captions)
    let ours = CloudEdit.Fields(
      title: job.manifest.title, comment: job.manifest.comment, captions: Array(job.manifest.captions[..<oldBase]))
    let merged: CloudEdit.Fields
    if let base = job.base {
      guard let value = Self.merge(ours, base: base, remote: theirs) else {
        let reason = LF(
          "Relace „%@“ byla mezitím změněna jinde ve stejném textu. Doplnění se neodeslalo a zůstalo odložené.",
          job.manifest.title)
        parkJobOrHold(directory, job, reason: reason)
        return
      }
      merged = value
    } else {
      // Starší úloha bez základu: popisky původních snímků zůstávají z tohoto Macu.
      merged = CloudEdit.Fields(
        title: ours.title, comment: ours.comment,
        captions: remote.captions.indices.map { $0 < oldBase ? ours.captions[$0] : remote.captions[$0] })
    }
    let staging = queue.appendingPathComponent(".rebase-" + job.sessionID.uuidString.lowercased(), isDirectory: true)
    try? fm.removeItem(at: staging)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: staging) }
    var images: [CloudManifest.Image] = []
    for image in remote.images {
      let data = try await CloudTransport.shared.request(
        endpoint, image.path, token: token, limit: CloudTransport.imageLimit)
      guard connection?.token == token, data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
        throw CloudFailure.invalid
      }
      try data.write(to: staging.appendingPathComponent("\(image.index).png"), options: .atomic)
      images.append(.init(index: image.index, bytes: data.count, sha256: sessionFingerprint(data)))
    }
    var attachments: [CloudAttachment] = []
    for image in added {
      let index = images.count + 1
      try fm.copyItem(
        at: directory.appendingPathComponent("\(image.index).png"), to: staging.appendingPathComponent("\(index).png"))
      images.append(.init(index: index, bytes: image.bytes, sha256: image.sha256))
      // Přílohy jdou s novým indexem snímku.
      for item in (job.attachments ?? []) where item.index == image.index {
        let moved = CloudAttachment(
          index: index, kind: item.kind, bytes: item.bytes, sha256: item.sha256, timestampMs: item.timestampMs,
          video: item.video, durationMs: item.durationMs, width: item.width, height: item.height,
          startedAtMs: item.startedAtMs)
        try fm.copyItem(
          at: directory.appendingPathComponent(item.filename), to: staging.appendingPathComponent(moved.filename))
        attachments.append(moved)
      }
    }
    let revision = remote.revision.map(\.value).flatMap { CloudManifest.validRevision($0) ? $0 : nil }
    let manifest = CloudManifest(
      title: merged.title, comment: merged.comment, configuration: job.manifest.configuration,
      template: job.manifest.template, captions: merged.captions + addedCaptions, images: images,
      folder_id: job.manifest.folder_id, base_images: remote.images.count, revision: revision)
    guard manifest.valid else { throw CloudFailure(L("Relace by po doplnění překročila cloudový limit 30 snímků.")) }
    guard manifest.fitsRequest else {
      throw CloudFailure(L("Text relace překračuje cloudový limit. Lokální data zůstávají zachovaná."))
    }
    try JSONEncoder().encode(
      CloudJob(
        schemaVersion: 1, endpoint: job.endpoint, ownerID: job.ownerID, sessionID: job.sessionID, manifest: manifest,
        base: theirs, attachments: attachments.isEmpty ? nil : attachments)
    ).write(to: staging.appendingPathComponent("job.json"), options: .atomic)
    _ = try fm.replaceItemAt(directory, withItemAt: staging)
  }
}
