import AppKit

private struct Pairing: Decodable {
  let id: UUID
  let expires_at: String
  let device_token: String
  let comparison_code: String
  let verification_uri: String
  let interval: Int
}
private struct PairingStatus: Decodable {
  let state: String
  let expires_at: String
  let interval: Int
}
extension CloudLibrary {
  var signedInEmail: String? { connection.flatMap { c in c.ownerID.map { c.email ?? $0.uuidString } } }
  /// Aktivní připojení, které server odvolal nebo kterému vypršela platnost.
  var needsRepair: Bool {
    guard let c = connection, c.ownerID != nil else { return false }
    return c.revoked == true || (Self.date(c.expiresAt).map { $0 <= now() } ?? true)
  }
  /// Po 403 device_forbidden se připojení ověří hned, ne až za 15 minut; true = ověření naplánováno.
  /// Nejvýš jednou za 5 minut, zařízení bez práva zápisu dostává 403 opakovaně.
  @discardableResult func verifySoon(token: String) -> Bool {
    guard let c = connection, c.ownerID != nil, c.token == token, c.revoked != true,
      lastForcedVerify.map({ now().timeIntervalSince($0) >= 300 }) ?? true
    else { return false }
    lastForcedVerify = now()
    nextPoll = .distantPast
    return true
  }
  /// Po 401 nebo zjištěném odvolání se připojení přepne do stavu nového párování.
  func markRevoked(token: String) {
    // Pozdní 401 požadavku se starým pověřením nesmí označit nové připojení.
    guard var c = connection, c.ownerID != nil, c.token == token else { return }
    c.revoked = true
    try? vault.save(c)
    connection = c
    nextPoll = .distantFuture
    lastError = L(
      "Tento Mac už nemá přístup do cloudu (odvoláno nebo vypršelo). Připoj ho znovu; data ve frontě zůstávají.")
    didChange?()
  }
  static func browserURL(_ c: CloudConnection) -> URL? {
    guard let endpoint = CloudEndpoint(c.endpoint), let url = URL(string: c.verificationURI),
      url == endpoint.path("/pair-device/" + c.id.uuidString.lowercased())
    else { return nil }
    return url
  }
  private static func date(_ raw: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
  }
  @MainActor func startPairing(endpoint: CloudEndpoint, name: String) async throws {
    guard endpoint == self.endpoint, !syncing, !connecting, now() >= retryAt, connection == nil else {
      throw CloudFailure.invalid
    }
    connecting = true
    defer {
      connecting = false
      didChange?()
    }
    let clean = String(
      String.UnicodeScalarView(
        name.unicodeScalars.filter { !CharacterSet.controlCharacters.union(.illegalCharacters).contains($0) }.prefix(
          100)))
    let body = try JSONEncoder().encode(["device_name": clean.isEmpty ? "Mac" : clean])
    let data: Data
    do {
      data = try await CloudTransport.shared.request(endpoint, "/api/v1/device-pairings", method: "POST", body: body)
    } catch {
      retryAt = now().addingTimeInterval(max(5, (error as? CloudFailure)?.retryAfter ?? 15))
      throw error
    }
    let result = try APIEnvelope<Pairing>.decode(data)
    let saved = CloudConnection(
      endpoint: endpoint.url.absoluteString, token: result.device_token, id: result.id,
      comparisonCode: result.comparison_code, verificationURI: result.verification_uri, expiresAt: result.expires_at)
    guard CloudConnection.validToken(saved.token),
      saved.comparisonCode.range(of: "^[A-F0-9]{8}$", options: .regularExpression) != nil,
      Self.browserURL(saved) != nil, let expires = Self.date(saved.expiresAt), expires > now(),
      expires < now().addingTimeInterval(660), result.interval >= 5
    else { throw CloudFailure.invalid }
    try vault.save(saved)
    connection = saved
    nextPoll = now().addingTimeInterval(TimeInterval(result.interval))
    lastError = nil
    didChange?()
  }
  @MainActor func refreshConnection() async throws {
    guard !connecting, !syncing, let current = connection, let endpoint = CloudEndpoint(current.endpoint) else {
      return
    }
    guard now() >= nextPoll else { return }
    connecting = true
    defer {
      connecting = false
      didChange?()
    }
    nextPoll = now().addingTimeInterval(5)
    let data: Data
    do {
      data = try await CloudTransport.shared.request(endpoint, "/api/v1/device-pairing", token: current.token)
    } catch {
      if (error as? CloudFailure)?.status == 401 {
        markRevoked(token: current.token)
        throw error
      }
      nextPoll = now().addingTimeInterval(max(30, (error as? CloudFailure)?.retryAfter ?? 30))
      throw error
    }
    let status = try APIEnvelope<PairingStatus>.decode(data)
    nextPoll = now().addingTimeInterval(TimeInterval(max(5, min(3600, status.interval))))
    guard status.state == "active" else {
      if status.state == "pending", current.ownerID == nil, let expiry = Self.date(status.expires_at), expiry > now() {
        return
      }
      nextPoll = .distantFuture
      if current.ownerID != nil { markRevoked(token: current.token) }
      throw CloudFailure(L("Párování bylo odmítnuto, odvoláno nebo vypršelo. Připoj zařízení znovu."), status: 403)
    }
    let ownerData = try await CloudTransport.shared.request(endpoint, "/api/v1/me", token: current.token)
    let owner = try APIEnvelope<CloudOwner>.decode(ownerData)
    guard current.ownerID == nil || current.ownerID == owner.id, let expiry = Self.date(status.expires_at),
      expiry > now()
    else { throw CloudFailure.invalid }
    var saved = current
    saved.ownerID = owner.id
    saved.email = owner.email
    saved.expiresAt = status.expires_at
    saved.revoked = nil
    try vault.save(saved)
    connection = saved
    lastError = nil
    // Aktivní připojení se ověřuje jen občas, aby se odvolání projevilo bez zátěže serveru.
    if current.ownerID != nil {
      nextPoll = now().addingTimeInterval(900)
    }
    // Nově potvrzené párování: složky a nabídka synchronizace hned, ne až za minutu.
    else {
      NotificationCenter.default.post(name: .cloudConnectionActivated, object: nil)
    }
  }
  @MainActor func cancelPairing() async throws {
    guard !connecting, !syncing, let c = connection, c.ownerID == nil, let endpoint = CloudEndpoint(c.endpoint) else {
      return
    }
    connecting = true
    defer {
      connecting = false
      didChange?()
    }
    _ = try await CloudTransport.shared.request(endpoint, "/api/v1/device-pairing", method: "DELETE", token: c.token)
    try vault.save(nil)
    connection = nil
    lastError = nil
  }
  /// Pairs this Mac (a revoked pairing is forgotten first) and opens the confirmation page; failures go to lastError.
  @MainActor func connectThisMac() async {
    do {
      // Nové párování po odvolání: staré pověření zmizí, složky a fronta zůstávají.
      if needsRepair { try forgetConnection() }
      try await startPairing(endpoint: endpoint, name: Host.current().localizedName ?? "Mac")
      openInBrowser()
    } catch {
      lastError = (error as? CloudFailure)?.message ?? L("Připojení se nezdařilo. Zkus to později znovu.")
    }
  }
  /// Pending pairing opens its confirmation page, a connected Mac the web library.
  func openInBrowser() {
    guard let c = connection, let endpoint = CloudEndpoint(c.endpoint) else { return }
    if let url = c.ownerID == nil ? Self.browserURL(c) : endpoint.path("/library") { NSWorkspace.shared.open(url) }
  }
  /// Cancels a pending pairing; failures go to lastError.
  @MainActor func cancelPendingPairing() async {
    do { try await cancelPairing() } catch {
      lastError =
        (error as? CloudFailure)?.message
        ?? L("Párování nelze zrušit. Můžeš zapomenout místní připojení; nedokončené párování vyprší.")
    }
  }
  func forgetConnection() throws {
    guard !syncing, !connecting else { throw CloudFailure.invalid }
    try vault.save(nil)
    connection = nil
    lastError = nil
    didChange?()
  }
  func requireAccount() throws {
    guard let c = connection, c.ownerID != nil, c.revoked != true, let expiry = Self.date(c.expiresAt), expiry > now()
    else {
      throw CloudFailure(L("Nejprve připoj a potvrď tento Mac v Cloudové knihovně."))
    }
  }
}
