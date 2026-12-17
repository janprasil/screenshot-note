import AppKit

private struct CloudShareLink: Decodable {
  let url: String
  var audience: String? = nil
  var revocable: Bool? = nil
}
/// Publikum sdíleného odkazu relace.
enum ShareAudience: String { case `public`, team }
/// Aktivní odkaz relace pro dialog Sdílet odkaz.
struct ShareState: Equatable {
  var audience: ShareAudience
  var url: URL
  var revocable: Bool
}
extension CloudLibrary {
  private var shareAccount: String? { connection.flatMap { c in c.ownerID.map { c.endpoint + "|" + $0.uuidString } } }
  var shareRetryAt: Date { shareRetry.flatMap { $0.account == shareAccount ? $0.until : nil } ?? .distantPast }
  /// ID relace pro Kopírovat odkaz: cloudová složka tohoto účtu, server relaci má a index ji nevede v koši.
  func shareableSessionID(
    _ draft: Draft, index: SessionIndex, serverImages: (PreviousSessionTarget, Topic) -> (UUID, [String])?,
    folders: [Topic]? = nil
  ) -> UUID? {
    guard let previous = draft.previous, let topic = draft.topic, let folder = topic.cloudFolderID, let c = connection,
      let owner = c.ownerID,
      topic.cloudOrigin == c.endpoint,
      topic.cloudOwnerID == owner
        || (folders ?? CloudFolders.shared.topics).contains(where: {
          $0.cloudFolderID == folder && $0.cloudOwnerID == topic.cloudOwnerID && $0.cloudOrigin == c.endpoint
        }),
      let id = previous.session.flatMap({ UUID(uuidString: $0) }) ?? cloudSessionID(previous.original)
    else { return nil }
    let lower = id.uuidString.lowercased()
    let folderKey = folder.uuidString.lowercased()
    guard
      !index.all.contains(where: {
        $0.id == lower && $0.folder == folderKey
          && ($0.trashed == true || $0.askDelete == true || $0.missingSince != nil)
      })
    else { return nil }
    if let (server, _) = serverImages(previous, topic), server == id { return id }
    return isCommitted(id, folder: folder) ? id : nil
  }
  /// Veřejná URL sdílené relace; server vrací pro aktivní odkaz pořád stejnou.
  @MainActor func shareLink(_ id: UUID) async throws -> URL {
    try await createShare(id, audience: .public, replace: false)
  }
  /// Aktivní odkaz relace (nejvýš jeden: veřejný, nebo týmový) s informací, zda ho smím zrušit.
  @MainActor func shareState(_ id: UUID) async throws -> ShareState? {
    let (endpoint, data) = try await shareCall(id, method: "GET")
    guard let links = try? APIEnvelope<[CloudShareLink]>.decode(data) else {
      throw CloudFailure.invalid
    }
    guard let link = links.first(where: { $0.audience == ShareAudience.public.rawValue }) ?? links.first,
      let audience = ShareAudience(rawValue: link.audience ?? "public"),
      let url = Self.shareURL(link.url, endpoint: endpoint)
    else { return nil }
    return ShareState(audience: audience, url: url, revocable: link.revocable ?? true)
  }
  /// Vytvoří odkaz; `replace` v jedné transakci zruší odkaz druhého publika.
  @MainActor func createShare(_ id: UUID, audience: ShareAudience, replace: Bool) async throws -> URL {
    let body = try JSONSerialization.data(
      withJSONObject: ["audience": audience.rawValue, "replace": replace] as [String: Any])
    let (endpoint, data) = try await shareCall(id, method: "POST", body: body)
    guard let link = try? APIEnvelope<CloudShareLink>.decode(data),
      let url = Self.shareURL(link.url, endpoint: endpoint)
    else { throw CloudFailure.invalid }
    return url
  }
  /// Zruší všechny aktivní odkazy relace, které smím zrušit.
  @MainActor func revokeShares(_ id: UUID) async throws { _ = try await shareCall(id, method: "DELETE") }
  @MainActor private func shareCall(_ id: UUID, method: String, body: Data? = nil) async throws -> (CloudEndpoint, Data)
  {
    try requireAccount()
    guard let c = connection, let account = shareAccount, let endpoint = CloudEndpoint(c.endpoint),
      endpoint == self.endpoint
    else { throw CloudFailure.invalid }
    func limited(_ wait: TimeInterval) -> CloudFailure {
      CloudFailure(
        LF("Příliš mnoho požadavků na sdílení. Zkus to znovu za %ld s.", max(1, Int(ceil(wait)))), status: 429,
        retryAfter: wait, code: .rateLimited)
    }
    let wait = shareRetryAt.timeIntervalSince(now())
    guard wait <= 0 else { throw limited(wait) }
    let path = "/api/v1/sessions/" + id.uuidString.lowercased() + "/share"
    do {
      return (
        endpoint,
        try await CloudTransport.shared.request(
          endpoint, path, method: method, token: c.token, body: body, limit: 65536)
      )
    } catch let failure as CloudFailure {
      // Vlastní hlášky sdílení; obecné hlášky přenosu mluví o nahrávání.
      let message: String
      switch (failure.status, failure.code) {
      case (401, _): throw failure
      case (402, .planRequired?):
        message = L(
          "Veřejné odkazy potřebují aktivní placený tarif, ve zkušebním období nejsou. Tarif vybereš na webu v nastavení."
        )
      case (403, .roleForbidden?): message = L("V týmové složce můžeš sdílet jen vlastní relace.")
      case (403, _):
        message = L("Tuto relaci nemůžeš sdílet. Zkontroluj na webu, že má tento Mac oprávnění zapisovat do knihovny.")
      case (404, _): message = L("Relace v cloudu není dostupná nebo je sdílení vypnuté.")
      case (409, .sessionTrashed?): message = L("Relace je v koši. Obnov ji na webu a odkaz zkopíruj znovu.")
      case (409, .linkExists?): message = L("Relace už má týmový odkaz. Zkopíruj ho nebo ho změň na webu.")
      case (409, .shareLinkLimit?):
        message = L("Je dosažen limit sdílených odkazů. Odvolej nepotřebný odkaz na webu a zkus to znovu.")
      // Web před katalogem kódů hlásí limit odkazů jako 413 resource_limit (stejný kód má i příliš velké tělo,
      // z Macu prakticky nedosažitelné); 413 bez tohoto kódu je příliš velký požadavek.
      // Odstranit, až produkční web posílá 409 share_link_limit (fáze 3 webu).
      case (413, .resourceLimit?):
        message = L("Je dosažen limit sdílených odkazů. Odvolej nepotřebný odkaz na webu a zkus to znovu.")
      case (413, _): message = failure.message
      case (429, _):
        let delay = failure.retryAfter > 0 ? failure.retryAfter : 30
        shareRetry = (account, now().addingTimeInterval(delay))
        throw failure.withMessage(limited(delay).message, retryAfter: delay)
      case (0, _), (500..., _): message = L("Sdílení je teď dočasně nedostupné. Zkus to znovu za chvíli.")
      default: message = LF("Odkaz se nepodařilo vytvořit (HTTP %ld).", failure.status)
      }
      throw failure.withMessage(message)
    } catch { throw CloudFailure(L("Odkaz se nepodařilo získat. Zkontroluj připojení k internetu a zkus to znovu.")) }
  }
  /// Přijme jen `/s/sn_share_v1_<43 znaků>` na stejném originu jako API (schéma, host bez velikosti písmen, efektivní port).
  static func shareURL(_ raw: String, endpoint: CloudEndpoint) -> URL? {
    func origin(_ url: URL) -> String? {
      guard let p = URLComponents(url: url, resolvingAgainstBaseURL: false), let scheme = p.scheme?.lowercased(),
        let host = p.host?.lowercased(), !host.isEmpty
      else { return nil }
      return scheme + "://" + host + ":" + String(p.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : -1))
    }
    guard let url = URL(string: raw), let p = URLComponents(url: url, resolvingAgainstBaseURL: false), p.user == nil,
      p.password == nil, p.query == nil, p.fragment == nil,
      let mine = origin(url), mine == origin(endpoint.url),
      p.percentEncodedPath.range(of: "^/s/sn_share_v1_[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil
    else { return nil }
    return url
  }
}
/// Zapíše odkaz do schránky jako prostý text.
func copyShareLink(_ url: URL, to pasteboard: NSPasteboard = .general) {
  pasteboard.clearContents()
  pasteboard.setString(url.absoluteString, forType: .string)
}
