import BridgeWire
import Foundation
import Security

/// Zápis spárovaných iPhonů selhal; párování se nesmí tvářit jako hotové.
struct LinkStoreError: Error, Equatable { let status: OSStatus }

/// Spárované iPhony v Klíčence jedné položkou, jen pro tento Mac. Poslední spojení nejsou tajná, leží v UserDefaults.
final class KeychainLinkDeviceStore: LinkDeviceStore {
  static let standardService = AppEnvironment.current.identifier("link.v1")
  let macID: UUID
  let service: String
  private let defaults: UserDefaults
  /// Bez úspěšného načtení se nezapisuje; prázdný seznam by přepsal uložené klíče.
  private var loaded = false

  init(macID: UUID, service: String = standardService, defaults: UserDefaults = .standard) {
    self.macID = macID
    self.service = service
    self.defaults = defaults
  }

  static func standard() -> KeychainLinkDeviceStore { KeychainLinkDeviceStore(macID: LinkHost.standardMacID()) }

  private struct Record: Codable {
    let id: UUID
    let name: String
    let key: Data
    let pairedAt: Date
  }

  private var query: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrAccount as String: "devices", kSecAttrSynchronizable as String: false,
    ]
  }

  func load() throws -> [LinkDevice] {
    let (status, value) = KeychainOwnership.ownedData(query)
    // Položku přístupnou všem appkám vložil někdo jiný: klíče z ní neplatí, další zápis ji nahradí.
    if status == errSecItemNotFound || status == errSecInvalidOwnerEdit {
      loaded = true
      return []
    }
    guard status == errSecSuccess, let data = value else { throw LinkStoreError(status: status) }
    guard let records = try? JSONDecoder().decode([Record].self, from: data) else {
      throw LinkStoreError(status: errSecDecode)
    }
    loaded = true
    return records.map { LinkDevice(id: $0.id, name: $0.name, key: $0.key, pairedAt: $0.pairedAt) }
  }

  func save(_ devices: [LinkDevice]) throws {
    guard loaded else { throw LinkStoreError(status: errSecNotAvailable) }
    if devices.isEmpty {
      let s = SecItemDelete(query as CFDictionary)
      guard s == errSecSuccess || s == errSecItemNotFound else { throw LinkStoreError(status: s) }
      return
    }
    let data = try JSONEncoder().encode(
      devices.map { Record(id: $0.id, name: $0.name, key: $0.key, pairedAt: $0.pairedAt) })
    let stored = KeychainOwnership.store(
      query, data: data, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, label: "Screenshot Note iPhones")
    guard stored == errSecSuccess else { throw LinkStoreError(status: stored) }
  }

  var lastSeen: [UUID: Date] {
    get {
      let raw = defaults.dictionary(forKey: service + ".lastSeen") as? [String: Double] ?? [:]
      return Dictionary(
        uniqueKeysWithValues: raw.compactMap { k, v in UUID(uuidString: k).map { ($0, Date(timeIntervalSince1970: v)) }
        })
    }
    set {
      defaults.set(
        Dictionary(uniqueKeysWithValues: newValue.map { ($0.key.uuidString, $0.value.timeIntervalSince1970) }),
        forKey: service + ".lastSeen")
    }
  }

  /// Úklid po testu.
  func removeAll() {
    SecItemDelete(query as CFDictionary)
    defaults.removeObject(forKey: service + ".lastSeen")
  }
}
