import Foundation
import Security

/// Keychain items only for this app. The app does not use an item that another process put there beforehand with access for all apps.
enum KeychainOwnership {
  /// Access only for the running app; any other process must ask the user.
  static func appOnlyAccess(label: String) -> SecAccess? {
    var me: SecTrustedApplication?
    guard SecTrustedApplicationCreateFromPath(nil, &me) == errSecSuccess, let me else { return nil }
    var access: SecAccess?
    guard SecAccessCreate(label as CFString, [me] as CFArray, &access) == errSecSuccess else { return nil }
    return access
  }

  /// Some rule for reading the content applies to all apps (no list of trusted apps).
  /// An item counts as foreign only with clear proof; an error while reading the rules does not drop the item.
  static func readableByAnyApp(_ item: SecKeychainItem) -> Bool {
    var access: SecAccess?
    guard SecKeychainItemCopyAccess(item, &access) == errSecSuccess, let access else { return false }
    var list: CFArray?
    guard SecAccessCopyACLList(access, &list) == errSecSuccess, let acls = list as? [SecACL] else { return false }
    for acl in acls {
      let authorizations = SecACLCopyAuthorizations(acl) as? [String] ?? []
      guard
        authorizations.contains(kSecACLAuthorizationDecrypt as String)
          || authorizations.contains(kSecACLAuthorizationAny as String)
      else { continue }
      var apps: CFArray?
      var description: CFString?
      var prompt = SecKeychainPromptSelector()
      guard SecACLCopyContents(acl, &apps, &description, &prompt) == errSecSuccess else { continue }
      if apps == nil { return true }
    }
    return false
  }

  /// Loads the item's data; refuses an item accessible to all apps as foreign.
  static func ownedData(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
    var q = query
    q[kSecReturnData as String] = true
    q[kSecReturnRef as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var value: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &value)
    guard status == errSecSuccess else { return (status, nil) }
    guard let result = value as? [String: Any], let data = result[kSecValueData as String] as? Data else {
      return (errSecDecode, nil)
    }
    if let ref = result[kSecValueRef as String], CFGetTypeID(ref as CFTypeRef) == SecKeychainItemGetTypeID(),
      readableByAnyApp(ref as! SecKeychainItem)
    {
      return (errSecInvalidOwnerEdit, nil)
    }
    return (status, data)
  }

  /// Overwrites the app's own item in place; a foreign one (accessible to all) is deleted and a new app-only one created.
  static func store(_ query: [String: Any], data: Data, accessible: CFString, label: String) -> OSStatus {
    let current = ownedData(query).status
    if current == errSecSuccess {
      return SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    }
    // Does not delete the app's own item when it cannot be read (locked Keychain, declined dialog).
    guard [errSecItemNotFound, errSecInvalidOwnerEdit, errSecDecode].contains(current) else { return current }
    let deleted = SecItemDelete(query as CFDictionary)
    guard deleted == errSecSuccess || deleted == errSecItemNotFound else { return deleted }
    var q = query
    q[kSecValueData as String] = data
    q[kSecAttrAccessible as String] = accessible
    if let access = appOnlyAccess(label: label) { q[kSecAttrAccess as String] = access }
    return SecItemAdd(q as CFDictionary, nil)
  }
}
