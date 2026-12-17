import AppKit
import CryptoKit

private struct FolderTransfer: Codable {
  // local je ID relace v indexu; podle něj se pozná i relace upravená během přesunu.
  struct Entry: Codable {
    let key: String
    let id: UUID
    var local: String? = nil
  }
  let source: Topic
  let target: Topic
  let owner: UUID
  let origin: String
  var entries: [Entry] = []
}
final class FolderTransfers {
  static let shared = FolderTransfers()
  private let directory: URL
  private(set) var busy = false
  init(directory: URL = draftRoot.deletingLastPathComponent().appendingPathComponent("Folder Transfers")) {
    self.directory = directory
  }
  private func location(_ source: Topic, _ c: CloudConnection) -> URL {
    directory.appendingPathComponent(
      sessionFingerprint(Data((c.endpoint + (c.ownerID?.uuidString ?? "") + source.id).utf8)) + ".json")
  }
  private func save(_ plan: FolderTransfer, to file: URL) throws {
    try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let data = try JSONEncoder().encode(plan)
    guard data.count <= 10_000_000 else { throw CloudFailure.invalid }
    try data.write(to: file, options: .atomic)
  }
  private func key(_ session: PreviousSession, source: Topic) throws -> String {
    var value = source.id + "\0" + session.target.path + "\0" + String(session.section) + "\0" + session.target.original
    let assets = URL(fileURLWithPath: session.target.path).deletingLastPathComponent().appendingPathComponent("assets")
    for image in session.images {
      let url = assets.appendingPathComponent(image)
      let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      guard size <= 100_000_000 else { throw CloudFailure.invalid }
      value += "\0" + sessionFingerprint(try Data(contentsOf: url, options: .mappedIfSafe))
    }
    return sessionFingerprint(Data(value.utf8))
  }
  /// Relace k nahrání; při návratu do dřívější cloudové složky jen ty, které v ní nikdy nebyly.
  private func uploadable(_ source: Topic, target: Topic) throws -> [PreviousSession] {
    // Vlastní šablona složky pomáhá rozpoznat relace bez indexu.
    let sessions = try previousSessions(in: source.destination, template: source.markdownTemplate)
    // Do jiné cloudové složky se nahrají všechny relace.
    guard let former = source.formerCloudFolderID?.uuidString.lowercased(),
      source.formerCloudFolderID == target.cloudFolderID
    else { return sessions }
    let cloud = Set(SessionIndex.shared.all.filter { $0.isCloud && $0.folder == former }.map(\.id))
    return sessions.filter { session in !(session.target.session.map { cloud.contains($0.lowercased()) } ?? false) }
  }
  @MainActor @discardableResult func move(
    _ source: Topic, to target: Topic, library: CloudLibrary = .shared, folders: CloudFolders = .shared
  ) async throws -> Bool {
    guard !busy else {
      throw CloudFailure(L("Přesun složky do cloudu už probíhá. Dokončí se sám, místní složka zůstává dostupná."))
    }
    guard let c = library.connection, let owner = c.ownerID, source.cloudFolderID == nil,
      target.cloudOrigin == c.endpoint,
      folders.topics.contains(where: {
        $0.cloudFolderID == target.cloudFolderID && $0.cloudOwnerID == target.cloudOwnerID
      })
    else { throw CloudFailure.invalid }
    busy = true
    defer {
      busy = false
      NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    }
    let file = location(source, c)
    var plan: FolderTransfer
    if fm.fileExists(atPath: file.path) {
      let data = try Data(contentsOf: file)
      guard data.count <= 10_000_000 else { throw CloudFailure.invalid }
      plan = try JSONDecoder().decode(FolderTransfer.self, from: data)
      guard plan.owner == owner, plan.origin == c.endpoint, plan.source == source,
        plan.target.cloudFolderID == target.cloudFolderID
      else { throw CloudFailure(L("Pro tuto složku už je rozpracovaný jiný přesun. Nejprve jej dokonči.")) }
    } else {
      plan = FolderTransfer(source: source, target: target, owner: owner, origin: c.endpoint)
    }
    let sessions = try uploadable(source, target: target)
    var keys: [String] = []
    func entry(_ session: PreviousSession, _ fingerprint: String) -> FolderTransfer.Entry? {
      plan.entries.first { $0.local != nil && $0.local == session.target.session }
        ?? plan.entries.first { $0.key == fingerprint }
    }
    for session in sessions {
      let fingerprint = try key(session, source: source)
      keys.append(fingerprint)
      if entry(session, fingerprint) == nil {
        plan.entries.append(.init(key: fingerprint, id: UUID(), local: session.target.session))
      }
    }
    try save(plan, to: file)
    for (index, session) in sessions.enumerated() {
      guard library.connection?.ownerID == owner, library.connection?.endpoint == c.endpoint else {
        throw CloudFailure.invalid
      }
      let entry = entry(session, keys[index])!
      if library.isCommitted(entry.id, folder: target.cloudFolderID) { continue }
      let root = fm.temporaryDirectory.appendingPathComponent("sn-folder-transfer-" + UUID().uuidString)
      try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      defer { try? fm.removeItem(at: root) }
      var draft = try workingDraft(from: session, topic: source, root: root)
      var frozen = plan.target
      frozen.markdownTemplate = source.markdownTemplate
      frozen.commentTemplate = source.commentTemplate
      frozen.imageTemplate = source.imageTemplate
      frozen.defaultTitle = frozen.defaultTitle ?? source.defaultTitle
      draft.topic = frozen
      draft.previous = nil
      try library.enqueue(draft, root: root, sessionID: entry.id, folders: folders.topics)
      await Task.yield()
    }
    await library.sync()
    guard library.connection?.ownerID == owner, library.connection?.endpoint == c.endpoint else {
      throw CloudFailure.invalid
    }
    guard plan.entries.allSatisfy({ library.isCommitted($0.id, folder: target.cloudFolderID) }) else { return false }
    // Nová relace přidaná během přesunu se musí nejdřív nahrát.
    let current = try uploadable(source, target: target)
    let matched = try current.map { session -> (PreviousSession, FolderTransfer.Entry, Bool) in
      let fingerprint = try key(session, source: source)
      guard let found = entry(session, fingerprint) else {
        throw CloudFailure(L("Obsah místní složky se během přesunu změnil. Spusť kontrolu přesunu znovu."))
      }
      return (session, found, found.key != fingerprint)
    }
    // Nahrané místní soubory se převezmou jako cloudová relace, aby se nestáhly podruhé.
    for (session, found, changed) in matched {
      folders.adoptUpload(session, id: found.id, source: source, target: target, changed: changed)
    }
    try folders.finishTransfer(source, to: target)
    return true
  }
  /// Zahodí rozpracované přesuny do cloudové složky; místní zdrojové složky zůstávají lokální.
  func dropPlans(target: UUID) {
    for file in ((try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
    where file.pathExtension == "json" {
      guard let data = try? Data(contentsOf: file), data.count <= 10_000_000,
        let plan = try? JSONDecoder().decode(FolderTransfer.self, from: data), plan.target.cloudFolderID == target
      else { continue }
      try? fm.removeItem(at: file)
    }
  }
  @MainActor func resume(library: CloudLibrary = .shared, folders: CloudFolders = .shared) async {
    guard !busy, let c = library.connection, let owner = c.ownerID else { return }
    let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    for file in files where file.pathExtension == "json" {
      guard let data = try? Data(contentsOf: file), data.count <= 10_000_000,
        let plan = try? JSONDecoder().decode(FolderTransfer.self, from: data), plan.owner == owner,
        plan.origin == c.endpoint,
        Topics.local.contains(where: { $0 == plan.source })
      else { continue }
      do { _ = try await move(plan.source, to: plan.target, library: library, folders: folders) } catch {
        folders.lastError = error.localizedDescription
      }
    }
  }
}

extension Notification.Name {
  static let folderSyncWorkChanged = Notification.Name("ScreenshotNoteFolderSyncWorkChanged")
}
func rememberMoved(_ mapping: [String: String]) {
  for key in ["defaultTopic", "lastTopic"] {
    if let id = UserDefaults.standard.string(forKey: key), let next = mapping[id] {
      UserDefaults.standard.set(next, forKey: key)
    }
  }
}
/// Systémová notifikace o přesunu do Koše s akcí Obnovit; bez povolení zůstane zpráva v okně Cloudu.
