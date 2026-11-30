import AppKit

/// Důvod, proč se poznámky nenahrávají do cloudu.
enum SyncBlock: String, CaseIterable {
 case revoked, trialEnded, subscriptionEnded, noPlan, storageFull

 /// Stav osobního tarifu z /me; aktivní nebo neznámý stav nic neblokuje.
 static func fromPlan(_ state: String?) -> SyncBlock? {
  switch state {
  case "trial_expired": return .trialEnded
  case "subscription_ended": return .subscriptionEnded
  case "not_started": return .noPlan
  default: return nil
  }
 }
 var title: String {
  switch self {
  case .revoked: return L("Tento Mac je odpojený od cloudu")
  case .trialEnded: return L("Zkušební období skončilo")
  case .subscriptionEnded: return L("Předplatné skončilo")
  case .noPlan: return L("Cloud nemá aktivní tarif")
  case .storageFull: return L("Cloudové úložiště je plné")
  }
 }
 var message: String {
  switch self {
  case .revoked: return L("Mac byl odebrán z připojených zařízení na webu nebo mu vypršelo připojení. Poznámky ve frontě se nahrají po novém připojení. Nové poznámky do té doby ukládej do lokální složky.")
  case .trialEnded: return L("Nové poznámky se ukládají jen na tento Mac, data v cloudu zůstávají. Pokračuj s placeným plánem, nebo používej Screenshot Note zdarma jen lokálně.")
  case .subscriptionEnded: return L("Platba neproběhla nebo bylo předplatné zrušeno. Nové poznámky se ukládají jen na tento Mac, data v cloudu zůstávají. Obnov předplatné, nebo používej Screenshot Note zdarma jen lokálně.")
  case .noPlan: return L("Nahrávání do cloudu potřebuje zkušební období nebo placený plán. Bez cloudu funguje Screenshot Note zdarma na tomto Macu.")
  case .storageFull: return L("Poznámky zůstávají uložené na Macu. Uvolni místo v cloudu nebo zvyš tarif, pak se nahrají samy.")
  }
 }
 /// Krátký důvod do menu a okna cloudu.
 var reason: String {
  switch self {
  case .revoked: return L("Mac je odpojený")
  case .trialEnded: return L("zkušební období skončilo")
  case .subscriptionEnded: return L("předplatné skončilo")
  case .noPlan: return L("chybí tarif")
  case .storageFull: return L("plné úložiště")
  }
 }
 var primary: String {
  switch self {
  case .revoked: return L("Připojit znovu")
  case .trialEnded: return L("Přejít na placený plán")
  case .subscriptionEnded: return L("Otevřít billing")
  case .noPlan: return L("Vybrat plán")
  case .storageFull: return L("Zvýšit tarif")
  }
 }
 /// Placený uživatel s plným úložištěm odpojení nepotřebuje.
 var offersLocalOnly: Bool { self != .storageFull }
}

/// Upozornění na pozastavenou synchronizaci: menu, okno cloudu a jednorázový dialog.
final class SyncBlockNotice {
 static let shared = SyncBlockNotice()
 private var planDeniedAt: Date?, storageFullAt: Date?, failedOwner: UUID?
 var onReconnect: (() -> Void)?
 var onLocalOnly: (() -> Void)?
 // Fronta po chybě tarifu čeká 15 minut; chyba platí, dokud další pokus neproběhne.
 private func recent(_ date: Date?) -> Bool { date.map { Date().timeIntervalSince($0) < 1200 } ?? false }

 /// Jen osobní knihovna; týmová chyba má vlastní hlášku se jménem složky.
 func record(_ failure: CloudFailure, library: CloudLibrary = .shared) {
  guard !failure.team, let owner = library.connection?.ownerID else { return }
  if owner != failedOwner { clear(); failedOwner = owner }
  if failure.status == 402 { planDeniedAt = Date() } else if failure.isQuota { storageFullAt = Date() }
 }
 func clear() { planDeniedAt = nil; storageFullAt = nil }
 func current(library: CloudLibrary = .shared, folders: CloudFolders = .shared) -> SyncBlock? {
  guard let owner = library.connection?.ownerID else { return nil }
  if library.needsRepair { return .revoked }
  let access = folders.personalCloudAccess, failed = owner == failedOwner
  // 402 po přechodu na tarif už neplatí; neznámý stav nechá poslední chybu.
  let denied = failed && recent(planDeniedAt) && access?.upload_allowed != true
  // Proaktivně jen s osobní cloudovou složkou; čistě týmového uživatele osobní tarif neruší.
  let personal = folders.topics.contains { $0.cloudTeam != true }
  if let access, !access.upload_allowed, let plan = SyncBlock.fromPlan(access.state), personal || denied { return plan }
  if denied { return .noPlan }
  if failed && recent(storageFullAt) { return .storageFull }
  return nil
 }
 /// Odpojení by zrušilo i týmové složky, ty tarif uživatele nepotřebují.
 func offersLocalOnly(_ block: SyncBlock, folders: CloudFolders = .shared) -> Bool {
  block.offersLocalOnly && !folders.topics.contains { $0.cloudTeam == true }
 }
 static func alert(_ block: SyncBlock, localOnly: Bool) -> NSAlert {
  let alert = NSAlert(); alert.alertStyle = .warning
  alert.icon = NSImage(systemSymbolName: "exclamationmark.icloud.fill", accessibilityDescription: nil)?
   .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 48, weight: .regular).applying(.init(hierarchicalColor: .systemOrange)))
  alert.messageText = block.title; alert.informativeText = block.message
  alert.addButton(withTitle: block.primary)
  if localOnly { alert.addButton(withTitle: L("Používat jen lokálně")) }
  let later = alert.addButton(withTitle: L("Později")); later.keyEquivalent = "\u{1b}"
  alert.window.level = .modalPanel
  return alert
 }
 static func planURL(_ library: CloudLibrary = .shared) -> URL? {
  library.connection.flatMap { CloudEndpoint($0.endpoint) }?.path("/settings/plan")
 }
 private func snoozeKey(_ block: SyncBlock) -> String { "sync-block-snooze:" + block.rawValue }
 /// Dialog jednou za den na důvod; `force` z menu ho ukáže vždy.
 func present(force: Bool = false) {
  guard let block = current() else { return }
  if !force, let until = UserDefaults.standard.object(forKey: snoozeKey(block)) as? Date, until > Date() { return }
  NSApp.activate(ignoringOtherApps: true)
  let localOnly = offersLocalOnly(block), answer = Self.alert(block, localOnly: localOnly).runModal()
  var snooze: TimeInterval = 86400
  switch answer {
  case .alertFirstButtonReturn:
   snooze = 3600
   if block == .revoked { onReconnect?() } else if let url = Self.planURL() { NSWorkspace.shared.open(url) }
  case .alertSecondButtonReturn where localOnly: onLocalOnly?(); return
  default: break
  }
  UserDefaults.standard.set(Date().addingTimeInterval(snooze), forKey: snoozeKey(block))
 }
}
