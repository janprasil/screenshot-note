import AppKit
import CryptoKit
import ImageIO
import Security

struct CloudConnection: Codable {
  let endpoint: String
  let token: String
  let id: UUID
  let comparisonCode: String
  let verificationURI: String
  var expiresAt: String
  var ownerID: UUID?
  var email: String?
  // The server revoked the device or returned 401; a new pairing is needed.
  var revoked: Bool? = nil
  static func validToken(_ token: String) -> Bool {
    token.range(of: "^sn_device_v1_[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil
  }
}

protocol CloudCredentialStore {
  func load() throws -> CloudConnection?
  func save(_ value: CloudConnection?) throws
}

struct CloudKeychain: CloudCredentialStore {
  let endpoint: CloudEndpoint
  init(endpoint: CloudEndpoint = CloudBuild.endpoint) { self.endpoint = endpoint }
  var service: String {
    let base = "cz.janprasil.screenshotnote.device.v1"
    if endpoint == CloudEndpoint("https://screenshotnote.com") { return base }
    return base + "."
      + SHA256.hash(data: Data(endpoint.url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
  }
  private var query: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service, kSecAttrAccount as String: "current",
      kSecAttrSynchronizable as String: false,
    ]
  }
  func load() throws -> CloudConnection? {
    let (status, value) = KeychainOwnership.ownedData(query)
    // A foreign item readable by all apps would send screenshots to someone else's account; the app acts as not connected.
    if status == errSecItemNotFound || status == errSecInvalidOwnerEdit { return nil }
    guard status == errSecSuccess, let data = value else { throw CloudFailure.keychain }
    return try JSONDecoder().decode(CloudConnection.self, from: data)
  }
  func save(_ value: CloudConnection?) throws {
    guard let value else {
      let s = SecItemDelete(query as CFDictionary)
      guard s == errSecSuccess || s == errSecItemNotFound else { throw CloudFailure.keychain }
      return
    }
    let data = try JSONEncoder().encode(value)
    guard
      KeychainOwnership.store(
        query, data: data, accessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly, label: "Screenshot Note cloud")
        == errSecSuccess
    else { throw CloudFailure.keychain }
  }
}
