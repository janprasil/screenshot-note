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
    case .revoked:
      return L(
        "Mac byl odebrán z připojených zařízení na webu nebo mu vypršelo připojení. Poznámky ve frontě se nahrají po novém připojení. Nové poznámky do té doby ukládej do lokální složky."
      )
    case .trialEnded:
      return L(
        "Poznámky do osobních cloudových složek čekají ve frontě na tomto Macu a nahrají se po přechodu na placený plán. Data v cloudu zůstávají. Nebo používej Screenshot Note zdarma jen lokálně."
      )
    case .subscriptionEnded:
      return L(
        "Platba neproběhla nebo bylo předplatné zrušeno. Poznámky do osobních cloudových složek čekají ve frontě na tomto Macu a nahrají se po obnovení předplatného. Data v cloudu zůstávají."
      )
    case .noPlan:
      return L(
        "Poznámky do osobních cloudových složek čekají ve frontě na tomto Macu. Nahrají se, až spustíš zkušební období nebo vybereš plán. Bez cloudu funguje Screenshot Note zdarma."
      )
    case .storageFull:
      return L(
        "Relace se do zbývajícího místa v cloudu nevejde. Poznámky čekají ve frontě na tomto Macu a nahrají se, až uvolníš místo nebo zvýšíš tarif."
      )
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
  /// Jak dialog skončil; určuje, za jak dlouho se smí ukázat znovu.
  enum Outcome { case primary, later, localOnlyDone, localOnlyCancelled, busy, localOnlyFailed }
  private var planDeniedAt: Date?, storageFullAt: Date?, failedOwner: UUID?
  private let defaults: UserDefaults, now: () -> Date
  var onReconnect: (() -> Void)?
  /// Odpojí Mac; vrací chybu, když se odpojení nepovedlo.
  var onLocalOnly: (() -> String?)?
  init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
    self.defaults = defaults
    self.now = now
  }
  // Osobní knihovna po chybě tarifu čeká 15 minut; chyba platí, dokud další pokus neproběhne.
  private func recent(_ date: Date?) -> Bool { date.map { now().timeIntervalSince($0) < 1200 } ?? false }

  /// Jen osobní knihovna; týmová chyba má vlastní hlášku se jménem složky.
  func record(_ failure: CloudFailure, library: CloudLibrary = .shared) {
    record(failure, owner: library.connection?.ownerID)
  }
  func record(_ failure: CloudFailure, owner: UUID?) {
    guard !failure.team, let owner else { return }
    if owner != failedOwner {
      clear()
      failedOwner = owner
    }
    if failure.status == 402 { planDeniedAt = now() } else if failure.isQuota { storageFullAt = now() }
  }
  func clear() {
    planDeniedAt = nil
    storageFullAt = nil
  }
  /// /me spuštěné až po chybě: povolené nahrávání ruší zamítnutí tarifem; starší odpověď ne.
  func accessUpdated(_ access: CloudAccess?, requestedAt: Date) {
    if access?.upload_allowed == true, let denied = planDeniedAt, requestedAt > denied { planDeniedAt = nil }
  }
  func current(library: CloudLibrary = .shared, folders: CloudFolders = .shared) -> SyncBlock? {
    block(
      owner: library.connection?.ownerID, needsRepair: library.needsRepair, access: folders.personalCloudAccess,
      personal: folders.topics.contains { $0.cloudTeam != true })
  }
  /// Rozhodnutí bez závislosti na knihovně a složkách (testy).
  func block(owner: UUID?, needsRepair: Bool, access: CloudAccess?, personal: Bool) -> SyncBlock? {
    guard let owner else { return nil }
    if needsRepair { return .revoked }
    let failed = owner == failedOwner
    // Čerstvá 402 platí, dokud ji nezruší novější /me nebo úspěšná fronta.
    let denied = failed && recent(planDeniedAt)
    // Proaktivně jen s osobní cloudovou složkou; čistě týmového uživatele osobní tarif neruší.
    if let access, !access.upload_allowed, let plan = SyncBlock.fromPlan(access.state), personal || denied {
      return plan
    }
    if denied { return .noPlan }
    if failed && recent(storageFullAt) { return .storageFull }
    return nil
  }
  /// Má uživatel i týmové složky; ty osobní tarif neblokuje.
  func hasTeamFolders(_ folders: CloudFolders = .shared) -> Bool { folders.topics.contains { $0.cloudTeam == true } }
  /// Odpojení by zrušilo i týmové složky; placenému uživateli s plným úložištěm se nenabízí.
  func offersLocalOnly(_ block: SyncBlock, folders: CloudFolders = .shared) -> Bool {
    Self.offersLocalOnly(block, teams: hasTeamFolders(folders), plan: folders.personalCloudAccess?.state)
  }
  static func offersLocalOnly(_ block: SyncBlock, teams: Bool, plan: String?) -> Bool {
    !teams && (block != .storageFull || plan != "paid")
  }
  static func alert(_ block: SyncBlock, localOnly: Bool) -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.icon = NSImage(systemSymbolName: "exclamationmark.icloud.fill", accessibilityDescription: nil)?
      .withSymbolConfiguration(
        NSImage.SymbolConfiguration(pointSize: 48, weight: .regular).applying(.init(hierarchicalColor: .systemOrange)))
    alert.messageText = block.title
    alert.informativeText = block.message
    alert.addButton(withTitle: block.primary)
    if localOnly { alert.addButton(withTitle: L("Používat jen lokálně")) }
    let later = alert.addButton(withTitle: L("Později"))
    later.keyEquivalent = "\u{1b}"
    alert.window.level = .modalPanel
    return alert
  }
  /// Potvrzení odpojení: Odpojit a používat lokálně / Zrušit.
  static func localOnlyConfirmation() -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = L("Používat Screenshot Note jen lokálně?")
    alert.informativeText = L(
      "Mac se odpojí od cloudu. Cloudové složky zůstanou na Macu jako lokální, nic se nesmaže. Poznámky ve frontě zůstanou uložené na Macu. Cloud můžeš kdykoli znovu připojit v Cloudové knihovně."
    )
    alert.addButton(withTitle: L("Odpojit a používat lokálně"))
    let cancel = alert.addButton(withTitle: L("Zrušit"))
    cancel.keyEquivalent = "\u{1b}"
    alert.window.level = .modalPanel
    return alert
  }
  static func planURL(_ library: CloudLibrary = .shared) -> URL? {
    library.connection.flatMap { CloudEndpoint($0.endpoint) }?.path("/settings/plan")
  }
  // Odložení platí pro účet a origin, jiný účet se stejným problémem upozornění dostane.
  func snoozeKey(_ block: SyncBlock, endpoint: String?, owner: UUID?) -> String {
    "sync-block-snooze:" + block.rawValue + ":"
      + sessionFingerprint(Data(((endpoint ?? "") + (owner?.uuidString ?? "")).utf8))
  }
  /// Kontrola běží každých 5 s, proto každé zavření dialogu bez odpojení odkládá.
  static func snooze(after outcome: Outcome) -> TimeInterval? {
    switch outcome {
    case .primary, .localOnlyFailed: return 3600
    case .later, .localOnlyCancelled: return 86400
    case .busy: return 300
    case .localOnlyDone: return nil
    }
  }
  func isSnoozed(_ block: SyncBlock, endpoint: String?, owner: UUID?) -> Bool {
    (defaults.object(forKey: snoozeKey(block, endpoint: endpoint, owner: owner)) as? Date).map { $0 > now() } ?? false
  }
  func finish(_ block: SyncBlock, endpoint: String?, owner: UUID?, outcome: Outcome) {
    guard let interval = Self.snooze(after: outcome) else { return }
    defaults.set(now().addingTimeInterval(interval), forKey: snoozeKey(block, endpoint: endpoint, owner: owner))
  }
  /// Dialog jednou za den na důvod a účet; `force` z menu ho ukáže vždy.
  func present(force: Bool = false, library: CloudLibrary = .shared) {
    guard let block = current(library: library) else { return }
    let endpoint = library.connection?.endpoint
    let owner = library.connection?.ownerID
    if !force && isSnoozed(block, endpoint: endpoint, owner: owner) { return }
    NSApp.activate(ignoringOtherApps: true)
    let localOnly = offersLocalOnly(block)
    let answer = Self.alert(block, localOnly: localOnly).runModal()
    let outcome: Outcome
    switch answer {
    case .alertFirstButtonReturn:
      outcome = .primary
      if block == .revoked { onReconnect?() } else if let url = Self.planURL(library) { NSWorkspace.shared.open(url) }
    case .alertSecondButtonReturn where localOnly:
      let busy = L("Cloud právě přenáší data. Zkus odpojení za chvíli znovu.")
      if library.syncing || library.connecting {
        showError(busy)
        outcome = .busy
      } else if Self.localOnlyConfirmation().runModal() != .alertFirstButtonReturn {
        outcome = .localOnlyCancelled
      } else if library.syncing || library.connecting {
        showError(busy)
        outcome = .busy
      } else if let error = onLocalOnly?() {
        showError(error)
        outcome = .localOnlyFailed
      } else {
        outcome = .localOnlyDone
      }
    default: outcome = .later
    }
    finish(block, endpoint: endpoint, owner: owner, outcome: outcome)
  }
}
