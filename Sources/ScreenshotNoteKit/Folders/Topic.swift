import AppKit

struct Topic: Codable, Equatable {
  var id: String
  var name: String
  var detail: String
  var folder: String
  var combined: Bool
  var combinedFile: String
  var markdownTemplate: String? = nil
  var uploadToCloud: Bool? = nil
  var cloudOnly: Bool? = nil
  var cloudFolderID: UUID? = nil
  var cloudOwnerID: UUID? = nil
  var cloudOrigin: String? = nil
  // Šablona celého společného souboru; nil znamená výchozí.
  var combinedTemplate: String? = nil
  // Šablony komentáře a obrázku; nil znamená vestavěnou.
  var commentTemplate: String? = nil
  var imageTemplate: String? = nil
  // Dřívější cloudová složka po odhlášení; slouží k nabídce znovupropojení.
  var formerCloudFolderID: UUID? = nil
  var formerCloudOwnerID: UUID? = nil
  var formerCloudOrigin: String? = nil
  // Odpojená kopie týmové složky: název týmu pro popisek.
  var formerCloudOwnerName: String? = nil
  var detachedCopy: Bool? = nil
  // Jen pro cloudovou složku na tomto Macu: false = smazání z disku jde do Koše bez dotazu.
  var confirmLocalDeletes: Bool? = nil
  // Týmová složka: název týmu a role přihlášeného uživatele z katalogu.
  var cloudOwnerName: String? = nil
  var cloudTeam: Bool? = nil
  var cloudRole: String? = nil
  // Cloudová složka: AI návrh názvu relace (nastavení serveru).
  var aiTitle: Bool? = nil
  // Výchozí název relace bez názvu; nil = globální nastavení.
  var defaultTitle: String? = nil
  // Kontext z prohlížeče u lokální složky; nil znamená výchozí politiku.
  var contextPolicy: ContextPolicy? = nil
  // Cloudová složka: strom podsložek ze serveru.
  var subfolders: [CloudSubfolder]? = nil
  /// Zobrazovaný název; týmová složka má vždy předponu týmu.
  var displayName: String {
    cloudTeam == true ? LF("folders.topic.teamFolderName", cloudOwnerName ?? L("common.team"), name) : name
  }
  /// Přejmenovat, nastavit a smazat týmovou složku smí jen vlastník nebo správce týmu.
  var canManageCloudFolder: Bool { cloudTeam != true || LibraryRole.manages(cloudRole) }
  var savesLocally: Bool { cloudFolderID == nil ? cloudOnly != true : !folder.isEmpty }
  var savesToCloud: Bool { cloudFolderID != nil || cloudOnly == true || uploadToCloud == true }
  var destination: URL { URL(fileURLWithPath: folder, isDirectory: true) }
  /// Typ úložiště pro výběr složky: tým, osobní cloud, nebo jen na tomto Macu.
  var storageKind: String {
    cloudTeam == true
      ? LF("common.teamNamed", cloudOwnerName ?? L("common.team"))
      : cloudFolderID != nil
        ? L("common.personalCloud")
        : detachedCopy == true
          ? LF("folders.topic.detachedCopyTeam", formerCloudOwnerName ?? L("common.team")) : L("folders.onlyMac")
  }
  var storageSymbol: String {
    cloudTeam == true
      ? "person.2" : cloudFolderID != nil ? "icloud" : detachedCopy == true ? "person.2.slash" : "folder"
  }
  /// Řádek pod názvem ve výběru: typ, popis a místní adresář bez prázdných částí.
  var choiceDetail: String { [storageKind, detail, folder].filter { !$0.isEmpty }.joined(separator: " · ") }
}
enum Topics {
  static func checkedDestination(_ path: String) throws -> URL {
    guard path.hasPrefix("/"), !path.contains("\0") else {
      throw CloudFailure(L("folders.topic.chooseAbsolutePathLocal"))
    }
    var current = URL(fileURLWithPath: "/", isDirectory: true)
    for component in path.split(separator: "/") {
      if component == "." { continue }
      if component == ".." {
        current.deleteLastPathComponent()
        continue
      }
      let candidate = current.appendingPathComponent(String(component), isDirectory: true)
      var directory: ObjCBool = false
      if fm.fileExists(atPath: candidate.path, isDirectory: &directory) {
        guard directory.boolValue else { throw CloudFailure(L("folders.topic.chooseAbsolutePathLocal")) }
        current = candidate.resolvingSymlinksInPath()
      } else {
        if (try? fm.attributesOfItem(atPath: candidate.path)[.type]) as? FileAttributeType == .typeSymbolicLink {
          throw CloudFailure(L("folders.topic.chooseAbsolutePathLocal"))
        }
        current = candidate
      }
    }
    return current
  }
  static func sameDestination(_ lhs: URL, _ rhs: URL) -> Bool {
    if let a = try? fm.attributesOfItem(atPath: lhs.path), let b = try? fm.attributesOfItem(atPath: rhs.path),
      let deviceA = a[.systemNumber] as? NSNumber, let deviceB = b[.systemNumber] as? NSNumber,
      let inodeA = a[.systemFileNumber] as? NSNumber, let inodeB = b[.systemFileNumber] as? NSNumber,
      deviceA == deviceB, inodeA == inodeB
    {
      return true
    }
    func key(_ url: URL) -> String {
      var parent = url
      while !fm.fileExists(atPath: parent.path), parent.path != "/" { parent.deleteLastPathComponent() }
      let sensitive =
        (try? parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames
        == true
      let value = url.path.precomposedStringWithCanonicalMapping
      return sensitive ? value : value.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }
    return key(lhs) == key(rhs)
  }
  /// `child` leží uvnitř `parent`; porovnává se po předcích jako `sameDestination`.
  static func inside(_ child: URL, _ parent: URL) -> Bool {
    if parent.standardizedFileURL.path == "/" { return child.standardizedFileURL.path != "/" }
    var current = child.standardizedFileURL
    while current.path != "/" {
      current.deleteLastPathComponent()
      if current.path != "/", sameDestination(current, parent) { return true }
    }
    return false
  }
  /// Stejný adresář, předek nebo potomek; složky se nesmí překrývat.
  static func overlaps(_ lhs: URL, _ rhs: URL) -> Bool {
    sameDestination(lhs, rhs) || inside(lhs, rhs) || inside(rhs, lhs)
  }
  static func nestedError(_ other: Topic) -> CloudFailure {
    CloudFailure(LF("folders.topic.directoryInsideFolderContains", other.displayName))
  }
  /// První jiná složka, se kterou se adresář překrývá (i dřív uložené vnoření).
  static func overlapping(_ topic: Topic, among list: [Topic]) -> Topic? {
    guard topic.savesLocally, let target = try? checkedDestination(topic.folder) else { return nil }
    return list.first {
      $0.id != topic.id && $0.savesLocally && (try? checkedDestination($0.folder)).map { overlaps(target, $0) } == true
    }
  }
  /// Nadřazená složka cloudu nesmí být složkou ani ležet uvnitř žádné složky.
  static func validateParent(_ root: URL, among list: [Topic]) throws {
    let target = try checkedDestination(root.path)
    for other in list where other.savesLocally {
      let folder = try checkedDestination(other.folder)
      if sameDestination(target, folder) || inside(target, folder) { throw nestedError(other) }
    }
  }
  /// Uložený seznam: kolize jen u stejného adresáře, aby starší vnořené složky nezablokovaly ukládání ostatních.
  static func validateDestinations(_ list: [Topic]) throws {
    var checked: [(Topic, URL)] = []
    for topic in list where topic.savesLocally {
      let target = try checkedDestination(topic.folder)
      if let other = checked.first(where: { sameDestination($0.1, target) }) {
        throw CloudFailure(
          LF("folders.topic.folderAlreadyUsedChoose", other.0.displayName, topic.displayName))
      }
      checked.append((topic, target))
    }
  }
  /// Adresář nastavované složky; `nested` povolí dřív uložené vnoření (synchronizace, ukládání snímku).
  static func validateDestination(_ topic: Topic, folder: URL, among supplied: [Topic]? = nil, nested: Bool = false)
    throws
  {
    if supplied == nil && !CloudFolders.shared.readable { throw CloudFailure.invalid }
    let list = supplied ?? (Topics.local + CloudFolders.shared.allTopics)
    let target = try checkedDestination(folder.path)
    for other in list where other.id != topic.id && other.savesLocally {
      let existing = try checkedDestination(other.folder)
      if sameDestination(target, existing) {
        throw CloudFailure(
          LF("folders.topic.folderAlreadyUsedChoose", other.displayName, topic.displayName))
      }
      if !nested, inside(target, existing) || inside(existing, target) { throw nestedError(other) }
    }
  }
  /// Adresář leží na disku v /Volumes, který teď není připojený; nesmí vzniknout na systémovém disku.
  static func volumeMissing(_ path: String) -> Bool {
    let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
    return parts.count >= 3 && parts[1] == "Volumes" && !fm.fileExists(atPath: "/Volumes/" + parts[2])
  }
  static func ensureVolume(_ path: String) throws {
    if volumeMissing(path) {
      throw CloudFailure(L("folders.topic.diskFolderNotConnected"))
    }
  }
  /// Lokální složka, jejíž adresář zmizel, ačkoli do něj aplikace dřív ukládala relace.
  static func missingLocal(_ topic: Topic) -> Bool {
    guard topic.cloudFolderID == nil, topic.savesLocally, !topic.folder.isEmpty, !fm.fileExists(atPath: topic.folder)
    else { return false }
    let key = SessionIndex.key(topic.destination) + "/"
    return SessionIndex.shared.all.contains { !$0.isCloud && $0.file.hasPrefix(key) }
  }
  /// Nový adresář lokální složky po zmizení starého; kontroluje kolize i vnoření.
  static func relocateLocal(_ topic: Topic, to url: URL) throws {
    guard CloudFolders.shared.readable else { throw CloudFailure.invalid }
    var list = storedLocal
    guard let i = list.firstIndex(where: { $0.id == topic.id }) else { throw CloudFailure.invalid }
    try validateDestination(topic, folder: url, among: local + CloudFolders.shared.allTopics)
    list[i].folder = url.path
    try storeLocal(list)
  }
  static var storedLocal: [Topic] {
    if let data = UserDefaults.standard.data(forKey: "topics"),
      let list = try? JSONDecoder().decode([Topic].self, from: data), !list.isEmpty
    {
      return list.map(localProjection)
    }
    return [
      Topic(
        id: "default", name: L("folders.topic.default"), detail: L("folders.topic.everydayScreenshots"),
        folder: destination.path, combined: false,
        combinedFile: AppLanguage.current == "cs" ? "Screenshoty.md" : "Screenshots.md")
    ]
  }
  static var local: [Topic] { storedLocal.filter { !CloudFolders.shared.migratedLocalIDs.contains($0.id) } }
  static func localProjection(_ saved: Topic) -> Topic {
    var topic = saved
    topic.uploadToCloud = nil
    topic.cloudOnly = nil
    return topic
  }
  static var all: [Topic] {
    let result = local + CloudFolders.shared.topics
    if !result.isEmpty { return result }
    var index = 1
    while true {
      let path = destination.appendingPathComponent(index == 1 ? "Local Notes" : "Local Notes \(index)").path
      let topic = Topic(
        id: "new-local-default", name: L("folders.topic.default"), detail: "", folder: path, combined: false,
        combinedFile: "Notes.md"
      )
      if (try? validateDestinations([topic] + CloudFolders.shared.allTopics)) != nil { return [topic] }
      index += 1
    }
  }
  // Nová relace začíná ve složce, kam se naposledy ukládalo.
  // Cloudová složka bez místního adresáře nemá kam ukládat, proto se nenabízí jako první.
  static func hasNoLocalDirectory(_ topic: Topic) -> Bool { topic.cloudFolderID != nil && topic.folder.isEmpty }
  static var initialTopic: Topic {
    let list = all
    let usable = list.filter { !hasNoLocalDirectory($0) }
    return usable.first { $0.id == UserDefaults.standard.string(forKey: "lastTopic") } ?? usable.first {
      $0.id == UserDefaults.standard.string(forKey: "defaultTopic")
    } ?? usable.first ?? defaultTopic
  }
  static func rememberLast(_ topic: Topic?) {
    if let topic, !isExportingDesign { UserDefaults.standard.set(topic.id, forKey: "lastTopic") }
  }
  static var defaultTopic: Topic {
    let list = all
    return list.first { $0.id == UserDefaults.standard.string(forKey: "defaultTopic") } ?? list[0]
  }
  /// Uloží lokální složky bez kontroly; volající kontroluje kolize sám.
  static func storeLocal(_ list: [Topic]) throws {
    UserDefaults.standard.set(try JSONEncoder().encode(list.filter { $0.cloudFolderID == nil }), forKey: "topics")
    prepareLocalDirectories()
  }
  /// Adresář lokální složky vznikne hned, ne až s první relací (jinak v nastavení ukazuje cestu, která na disku není).
  /// Adresář, který zmizel po uložení relací, se nezakládá znovu: appka se zeptá, kam se složka přesunula (missingLocal).
  static func prepareLocalDirectories() {
    for topic in local
    where topic.savesLocally && !topic.folder.isEmpty && !fm.fileExists(atPath: topic.folder)
      && !volumeMissing(topic.folder) && !missingLocal(topic)
    {
      do { try fm.createDirectory(at: topic.destination, withIntermediateDirectories: true) } catch {
        NSLog("Local folder directory not created: %@", error.localizedDescription)
      }
    }
  }
  static func save(_ list: [Topic], defaultID: String) throws {
    guard CloudFolders.shared.readable else { throw CloudFailure.invalid }
    let local = list.filter { $0.cloudFolderID == nil }
    try validateDestinations(local + CloudFolders.shared.allTopics)
    let data = try JSONEncoder().encode(local)
    UserDefaults.standard.set(data, forKey: "topics")
    UserDefaults.standard.set(defaultID, forKey: "defaultTopic")
  }
}
