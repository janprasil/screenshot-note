import Foundation
import Security

/// Položky Klíčenky jen pro tuto appku. Položku, kterou předem vložil jiný proces s přístupem pro všechny aplikace, appka nepoužije.
enum KeychainOwnership {
  /// Přístup jen pro běžící appku; jiný proces se musí ptát uživatele.
  static func appOnlyAccess(label: String) -> SecAccess? {
    var me: SecTrustedApplication?
    guard SecTrustedApplicationCreateFromPath(nil, &me) == errSecSuccess, let me else { return nil }
    var access: SecAccess?
    guard SecAccessCreate(label as CFString, [me] as CFArray, &access) == errSecSuccess else { return nil }
    return access
  }

  /// Nějaké pravidlo pro čtení obsahu platí pro všechny aplikace (bez seznamu důvěryhodných appek).
  /// Cizí je položka jen s jasným důkazem; chyba při čtení pravidel položku nezahodí.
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

  /// Načte data položky; položku přístupnou všem aplikacím odmítne jako cizí.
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

  /// Vlastní položku přepíše na místě; cizí (přístupnou všem) smaže a založí novou jen pro appku.
  static func store(_ query: [String: Any], data: Data, accessible: CFString, label: String) -> OSStatus {
    let current = ownedData(query).status
    if current == errSecSuccess {
      return SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    }
    // Nečitelnou vlastní položku (zamčená Klíčenka, odmítnutý dialog) nemaže.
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
