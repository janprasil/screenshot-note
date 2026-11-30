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
  case .noPlan: return L("Nahrávání vyžaduje aktivní tarif")
  case .storageFull: return L("V cloudu není dost místa")
  }
 }
 var message: String {
  switch self {
  case .revoked: return L("Mac byl odebrán z připojených zařízení na webu nebo mu vypršelo připojení. Poznámky ve frontě se nahrají po novém připojení. Nové poznámky do té doby ukládej do lokální složky.")
  case .trialEnded: return L("Poznámky do osobních cloudových složek čekají ve frontě na tomto Macu a nahrají se po přechodu na placený plán. Data v cloudu zůstávají. Nebo používej Screenshot Note zdarma jen lokálně.")
  case .subscriptionEnded: return L("Platba neproběhla nebo bylo předplatné zrušeno. Poznámky do osobních cloudových složek čekají ve frontě na tomto Macu a nahrají se po obnovení předplatného. Data v cloudu zůstávají.")
  case .noPlan: return L("Poznámky do osobních cloudových složek čekají ve frontě na tomto Macu. Nahrají se, až spustíš zkušební období nebo vybereš plán. Bez cloudu funguje Screenshot Note zdarma.")
  case .storageFull: return L("Relace se do zbývajícího místa v cloudu nevejde. Poznámky čekají ve frontě na tomto Macu a nahrají se, až uvolníš místo nebo zvýšíš tarif.")
  }
 }
 /// Krátký důvod do menu a okna cloudu.
 var reason: String {
  switch self {
  case .revoked: return L("Mac je odpojený")
  case .trialEnded: return L("zkušební období skončilo")
  case .subscriptionEnded: return L("předplatné skončilo")
  case .noPlan: return L("chybí tarif")
  case .storageFull: return L("málo místa v cloudu")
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
}

/// Upozornění na pozastavenou synchronizaci: menu, okno cloudu a jednorázový dialog.
/// Volá se jen z hlavního vlákna (callbacky knihovny se přepínají na main).
final class SyncBlockNotice {
 static let shared = SyncBlockNotice()
 private var planDeniedAt: Date?, storageFullAt: Date?, failedOwner: UUID?
 var onReconnect: (() -> Void)?
 /// Odpojí Mac; vrací chybu, když se odpojení nepovedlo.
 var onLocalOnly: (() -> String?)?
 // Fronta po chybě tarifu čeká 15 minut; chyba platí, dokud další pokus neproběhne.
 private func recent(_ date: Date?) -> Bool { date.map { Date().timeIntervalSince($0) < 1200 } ?? false }

 /// Jen osobní knihovna; týmová chyba má vlastní hlášku se jménem složky.
 func record(_ failure: CloudFailure, library: CloudLibrary = .shared) {
  guard !failure.team, let owner = library.connection?.ownerID else { return }
  if owner != failedOwner { clear(); failedOwner = owner }
  if failure.status == 402 { planDeniedAt = Date() } else if failure.isQuota { storageFullAt = Date() }
 }
 func clear() { planDeniedAt = nil; storageFullAt = nil }
 /// /me spuštěné až po chybě: povolené nahrávání ruší zamítnutí tarifem; starší odpověď ne.
 func accessUpdated(_ access: CloudAccess?, requestedAt: Date) {
  if access?.upload_allowed == true, let denied = planDeniedAt, requestedAt > denied { planDeniedAt = nil }
 }
 func current(library: CloudLibrary = .shared, folders: CloudFolders = .shared) -> SyncBlock? {
  guard let owner = library.connection?.ownerID else { return nil }
  if library.needsRepair { return .revoked }
  let access = folders.personalCloudAccess, failed = owner == failedOwner
  // Čerstvá 402 platí, dokud ji nezruší novější /me nebo úspěšná fronta.
  let denied = failed && recent(planDeniedAt)
  // Proaktivně jen s osobní cloudovou složkou; čistě týmového uživatele osobní tarif neruší.
  let personal = folders.topics.contains { $0.cloudTeam != true }
  if let access, !access.upload_allowed, let plan = SyncBlock.fromPlan(access.state), personal || denied { return plan }
  if denied { return .noPlan }
  if failed && recent(storageFullAt) { return .storageFull }
  return nil
 }
 /// Má uživatel i týmové složky; ty osobní tarif neblokuje.
 func hasTeamFolders(_ folders: CloudFolders = .shared) -> Bool { folders.topics.contains { $0.cloudTeam == true } }
 /// Odpojení by zrušilo i týmové složky; placenému uživateli s plným úložištěm se nenabízí.
 func offersLocalOnly(_ block: SyncBlock, folders: CloudFolders = .shared) -> Bool {
  !hasTeamFolders(folders) && (block != .storageFull || folders.personalCloudAccess?.state != "paid")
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
 /// Potvrzení odpojení: Odpojit a používat lokálně / Zrušit.
 static func localOnlyConfirmation() -> NSAlert {
  let alert = NSAlert(); alert.alertStyle = .warning
  alert.messageText = L("Používat Screenshot Note jen lokálně?")
  alert.informativeText = L("Mac se odpojí od cloudu. Cloudové složky zůstanou na Macu jako lokální, nic se nesmaže. Poznámky ve frontě zůstanou uložené na Macu. Cloud můžeš kdykoli znovu připojit v Cloudové knihovně.")
  alert.addButton(withTitle: L("Odpojit a používat lokálně"))
  let cancel = alert.addButton(withTitle: L("Zrušit")); cancel.keyEquivalent = "\u{1b}"
  alert.window.level = .modalPanel
  return alert
 }
 static func planURL(_ library: CloudLibrary = .shared) -> URL? {
  library.connection.flatMap { CloudEndpoint($0.endpoint) }?.path("/settings/plan")
 }
 // Odložení platí pro účet a origin, jiný účet se stejným problémem upozornění dostane.
 private func snoozeKey(_ block: SyncBlock, _ library: CloudLibrary) -> String {
  "sync-block-snooze:" + block.rawValue + ":" + sessionFingerprint(Data(((library.connection?.endpoint ?? "") + (library.connection?.ownerID?.uuidString ?? "")).utf8))
 }
 /// Dialog jednou za den na důvod a účet; `force` z menu ho ukáže vždy.
 func present(force: Bool = false, library: CloudLibrary = .shared) {
  guard let block = current(library: library) else { return }
  let key = snoozeKey(block, library)
  if !force, let until = UserDefaults.standard.object(forKey: key) as? Date, until > Date() { return }
  NSApp.activate(ignoringOtherApps: true)
  let localOnly = offersLocalOnly(block), answer = Self.alert(block, localOnly: localOnly).runModal()
  var snooze: TimeInterval = 86400
  switch answer {
  case .alertFirstButtonReturn:
   snooze = 3600
   if block == .revoked { onReconnect?() } else if let url = Self.planURL(library) { NSWorkspace.shared.open(url) }
  case .alertSecondButtonReturn where localOnly:
   // Během přenosu odpojit nejde; chyba se ukáže hned, dialog se vrátí při dalším pokusu.
   if library.syncing || library.connecting { showError(L("Cloud právě přenáší data. Zkus odpojení za chvíli znovu.")); return }
   // Zrušení vrátí uživatele k rozhodnutí příště, bez odložení.
   guard Self.localOnlyConfirmation().runModal() == .alertFirstButtonReturn else { return }
   if library.syncing || library.connecting { showError(L("Cloud právě přenáší data. Zkus odpojení za chvíli znovu.")); return }
   if let error = onLocalOnly?() { showError(error) }
   return
  default: break
  }
  UserDefaults.standard.set(Date().addingTimeInterval(snooze), forKey: key)
 }
}
