import AppKit

private struct CloudShareLink: Decodable {
  let url: String
  var audience: String? = nil
  var revocable: Bool? = nil
}
/// Audience of a session share link.
enum ShareAudience: String { case `public`, team }
/// Active session link for the Share Link dialog.
struct ShareState: Equatable {
  var audience: ShareAudience
  var url: URL
  var revocable: Bool
}
extension CloudLibrary {
  private var shareAccount: String? { connection.flatMap { c in c.ownerID.map { c.endpoint + "|" + $0.uuidString } } }
  var shareRetryAt: Date { shareRetry.flatMap { $0.account == shareAccount ? $0.until : nil } ?? .distantPast }
  /// Session ID for Copy Link: a cloud folder of this account, the server has the session and the index does not list it in the trash.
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
    // The cloud deleted it after the plan ended; an old upload receipt must not offer a dead link.
    guard !index.isRetained(lower) else { return nil }
    guard
      !index.all.contains(where: {
        $0.id == lower && $0.folder == folderKey
          && ($0.trashed == true || $0.askDelete == true || $0.missingSince != nil)
      })
    else { return nil }
    if let (server, _) = serverImages(previous, topic), server == id { return id }
    return isCommitted(id, folder: folder) ? id : nil
  }
  /// Public URL of a shared session; the server returns the same one for an active link.
  @MainActor func shareLink(_ id: UUID) async throws -> URL {
    try await createShare(id, audience: .public, replace: false)
  }
  /// Active session link (at most one: public or team) with whether I may revoke it.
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
  /// Creates a link; `replace` revokes the other audience's link in one transaction.
  @MainActor func createShare(_ id: UUID, audience: ShareAudience, replace: Bool) async throws -> URL {
    let body = try JSONSerialization.data(
      withJSONObject: ["audience": audience.rawValue, "replace": replace] as [String: Any])
    let (endpoint, data) = try await shareCall(id, method: "POST", body: body)
    guard let link = try? APIEnvelope<CloudShareLink>.decode(data),
      let url = Self.shareURL(link.url, endpoint: endpoint)
    else { throw CloudFailure.invalid }
    return url
  }
  /// Revokes all active session links I may revoke.
  @MainActor func revokeShares(_ id: UUID) async throws { _ = try await shareCall(id, method: "DELETE") }
  @MainActor private func shareCall(_ id: UUID, method: String, body: Data? = nil) async throws -> (CloudEndpoint, Data)
  {
    try requireAccount()
    guard let c = connection, let account = shareAccount, let endpoint = CloudEndpoint(c.endpoint),
      endpoint == self.endpoint
    else { throw CloudFailure.invalid }
    func limited(_ wait: TimeInterval) -> CloudFailure {
      CloudFailure(
        LF("cloud.share.tooManySharingRequests", max(1, Int(ceil(wait)))), status: 429,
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
      // Own sharing messages; generic transfer messages talk about uploading.
      let message: String
      switch (failure.status, failure.code) {
      case (401, _): throw failure
      case (402, .planRequired?):
        message = L(
          "cloud.share.publicLinksNeedActive"
        )
      case (403, .roleForbidden?): message = L("cloud.share.teamFolderOnlyShare")
      case (403, _):
        message = L("cloud.share.cantShareSessionCheck")
      case (404, _): message = L("cloud.share.sessionIsntAvailableCloud")
      case (409, .sessionTrashed?): message = L("cloud.share.sessionTrashRestoreWeb")
      case (409, .linkExists?): message = L("cloud.share.sessionAlreadyTeamLink")
      case (409, .shareLinkLimit?):
        message = L("cloud.share.youveReachedSharedLink")
      // The web before the code catalog reports the link limit as 413 resource_limit (a too-large body has the same code,
      // practically unreachable from the Mac); a 413 without this code is a too-large request.
      // Remove once the production web sends 409 share_link_limit (web phase 3).
      case (413, .resourceLimit?):
        message = L("cloud.share.youveReachedSharedLink")
      case (413, _): message = failure.message
      case (429, _):
        let delay = failure.retryAfter > 0 ? failure.retryAfter : 30
        shareRetry = (account, now().addingTimeInterval(delay))
        throw failure.withMessage(limited(delay).message, retryAfter: delay)
      case (0, _), (500..., _): message = L("cloud.share.sharingTemporarilyUnavailableTry")
      default: message = LF("cloud.share.couldntCreateLinkHttp", failure.status)
      }
      throw failure.withMessage(message)
    } catch { throw CloudFailure(L("cloud.share.couldntGetLinkCheck")) }
  }
  /// Accepts only `/s/sn_share_v1_<43 characters>` on the same origin as the API (scheme, case-insensitive host, effective port).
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
/// Writes the link to the pasteboard as plain text.
func copyShareLink(_ url: URL, to pasteboard: NSPasteboard = .general) {
  pasteboard.clearContents()
  pasteboard.setString(url.absoluteString, forType: .string)
}
