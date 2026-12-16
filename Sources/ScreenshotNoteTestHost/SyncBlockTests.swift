import AppKit

@testable import ScreenshotNoteKit

/// Pozastavená synchronizace: důvody, žádná falešná upozornění, zrušení po obnově a odložení na účet.
@MainActor func syncBlockTests() throws {
  var clock = Date(timeIntervalSince1970: 1_800_000_000)
  let suite = "sn-sync-block-" + UUID().uuidString
  let defaults = UserDefaults(suiteName: suite)!
  defer { defaults.removePersistentDomain(forName: suite) }
  let notice = SyncBlockNotice(defaults: defaults, now: { clock })
  let owner = UUID()
  let other = UUID()
  func access(_ state: String, _ allowed: Bool) -> CloudAccess { CloudAccess(state: state, upload_allowed: allowed) }
  func block(_ access: CloudAccess?, personal: Bool = true, owner id: UUID? = owner, repair: Bool = false) -> SyncBlock?
  { notice.block(owner: id, needsRepair: repair, access: access, personal: personal) }
  func failure(_ status: Int, _ code: String? = nil, team: Bool = false) -> CloudFailure {
    var f = CloudFailure("x", status: status, code: code.map(CloudErrorCode.init))
    f.team = team
    return f
  }

  // Bez připojeného účtu nic, odvolaný Mac vždy (i jen s týmovými složkami).
  assert(block(access("trial_expired", false), owner: nil) == nil)
  assert(block(nil, personal: false, repair: true) == .revoked && block(access("paid", true), repair: true) == .revoked)

  // Falešná upozornění: vypnutý nebo neznámý billing, povolené nahrávání, aktivní tarif, týmový tarif zdarma.
  assert(block(nil) == nil && block(access("trial_expired", true)) == nil && block(access("not_started", true)) == nil)
  assert(
    block(access("paid", true)) == nil && block(access("trial", true)) == nil
      && block(access("team_free", false)) == nil && block(access("paid", false)) == nil)
  // Čistě týmový uživatel: osobní tarif proaktivně neruší.
  assert(
    block(access("trial_expired", false), personal: false) == nil
      && block(access("subscription_ended", false), personal: false) == nil)

  // Proaktivně podle stavu tarifu z /me.
  assert(
    block(access("trial_expired", false)) == .trialEnded
      && block(access("subscription_ended", false)) == .subscriptionEnded
      && block(access("not_started", false)) == .noPlan)
  print(
    "PASS: sync paused reasons follow /me upload_allowed and plan state; billing off, active plans and team-only users get no notice"
  )

  // Týmová chyba se do osobního upozornění nepočítá.
  notice.record(failure(402, team: true), owner: owner)
  notice.record(failure(413, "billing_storage_limit", team: true), owner: owner)
  assert(block(nil) == nil && block(nil, personal: false) == nil)
  // 413 resource_limit není kvóta účtu.
  notice.record(failure(413, "resource_limit"), owner: owner)
  assert(block(nil) == nil)

  // Osobní 402: platí i bez osobní složky a bez známého stavu; se stavem ukáže přesný důvod.
  notice.record(failure(402), owner: owner)
  assert(
    block(nil) == .noPlan && block(nil, personal: false) == .noPlan
      && block(access("trial_expired", false), personal: false) == .trialEnded)
  // Starší /me (spuštěné před chybou) 402 nezruší, ani když uložený stav tvrdí, že nahrávání jde.
  notice.accessUpdated(access("paid", true), requestedAt: clock.addingTimeInterval(-5))
  assert(block(nil) == .noPlan && block(access("paid", true)) == .noPlan)
  // Jiný účet chybu nevidí.
  assert(block(nil, owner: other) == nil)
  // Novější /me s povoleným nahráváním ji zruší; zakázané nahrávání ne.
  clock = clock.addingTimeInterval(10)
  notice.accessUpdated(access("trial_expired", false), requestedAt: clock)
  assert(block(nil) == .noPlan)
  notice.accessUpdated(access("paid", true), requestedAt: clock)
  assert(block(access("paid", true)) == nil)
  // Bez nové odpovědi chyba vyprší po dalším pokusu fronty (20 min).
  notice.record(failure(402), owner: owner)
  clock = clock.addingTimeInterval(1199)
  assert(block(nil) == .noPlan)
  clock = clock.addingTimeInterval(2)
  assert(block(nil) == nil)
  // Úspěšná fronta ruší 402 i nedostatek místa hned.
  notice.record(failure(402), owner: owner)
  notice.clear()
  assert(block(nil) == nil)
  notice.record(failure(413, "billing_storage_limit"), owner: owner)
  assert(block(nil) == .storageFull && block(nil, personal: false) == .storageFull)
  notice.clear()
  assert(block(nil) == nil)
  // Přepnutí účtu: chyba nového účtu smaže stav předchozího.
  notice.record(failure(413, "billing_storage_limit"), owner: owner)
  notice.record(failure(402), owner: other)
  assert(block(nil, owner: owner) == nil && block(nil, owner: other) == .noPlan)
  notice.clear()
  print(
    "PASS: 402/413 notices are personal only, survive an older /me, clear on a newer allowed /me, a drained queue, expiry or account switch"
  )

  // Používat jen lokálně: ne s týmovými složkami, ne placenému s plným úložištěm.
  assert(
    SyncBlockNotice.offersLocalOnly(.trialEnded, teams: false, plan: "trial_expired")
      && !SyncBlockNotice.offersLocalOnly(.trialEnded, teams: true, plan: "trial_expired"))
  assert(
    !SyncBlockNotice.offersLocalOnly(.storageFull, teams: false, plan: "paid")
      && SyncBlockNotice.offersLocalOnly(.storageFull, teams: false, plan: "trial")
      && SyncBlockNotice.offersLocalOnly(.revoked, teams: false, plan: nil))

  // Odložení: kontrola běží každých 5 s, každé zavření bez odpojení musí odložit; platí pro účet a origin.
  let origin = "https://screenshotnote.com"
  assert(!notice.isSnoozed(.trialEnded, endpoint: origin, owner: owner))
  notice.finish(.trialEnded, endpoint: origin, owner: owner, outcome: .later)
  assert(
    notice.isSnoozed(.trialEnded, endpoint: origin, owner: owner)
      && !notice.isSnoozed(.trialEnded, endpoint: origin, owner: other)
      && !notice.isSnoozed(.trialEnded, endpoint: "https://staging.invalid", owner: owner)
      && !notice.isSnoozed(.storageFull, endpoint: origin, owner: owner))
  clock = clock.addingTimeInterval(86399)
  assert(notice.isSnoozed(.trialEnded, endpoint: origin, owner: owner))
  clock = clock.addingTimeInterval(2)
  assert(!notice.isSnoozed(.trialEnded, endpoint: origin, owner: owner))
  for (outcome, interval) in [
    (SyncBlockNotice.Outcome.primary, 3600.0), (.later, 86400), (.localOnlyCancelled, 86400), (.busy, 300),
    (.localOnlyFailed, 3600),
  ] {
    assert(SyncBlockNotice.snooze(after: outcome) == interval)
    notice.finish(.noPlan, endpoint: origin, owner: owner, outcome: outcome)
    clock = clock.addingTimeInterval(interval - 1)
    assert(notice.isSnoozed(.noPlan, endpoint: origin, owner: owner))
    clock = clock.addingTimeInterval(2)
    assert(!notice.isSnoozed(.noPlan, endpoint: origin, owner: owner))
  }
  notice.finish(.revoked, endpoint: origin, owner: owner, outcome: .localOnlyDone)
  assert(!notice.isSnoozed(.revoked, endpoint: origin, owner: owner))

  // Texty: každý důvod má titulek, zprávu, tlačítko a krátký důvod v obou jazycích; tarif odkazuje na stránku plánu.
  for language in ["cs", "en"] {
    AppLanguage.override = language
    for reason in SyncBlock.allCases {
      assert(![reason.title, reason.message, reason.primary, reason.reason].contains { $0.isEmpty })
    }
    // Anglický text se liší od českého klíče (překlad existuje).
    if language == "en" {
      assert(
        SyncBlock.allCases.allSatisfy {
          $0.title != "" && $0.title.rangeOfCharacter(from: CharacterSet(charactersIn: "áčďéěíňóřšťúůýž")) == nil
        })
    }
  }
  AppLanguage.override = nil
  let vault = CloudMemoryVault()
  vault.value = cloudFixtureConnection()
  let library = CloudLibrary(
    queue: fm.temporaryDirectory.appendingPathComponent("sn-sync-block-" + UUID().uuidString), vault: vault,
    endpoint: CloudEndpoint(vault.value!.endpoint)!)
  assert(SyncBlockNotice.planURL(library)?.absoluteString == "https://fixture.invalid/settings/plan")
  // Odebraný Mac: server vrací 403 device_forbidden, appka hned ověří stav zařízení (nejvýš jednou za 5 min).
  assert(
    failure(403, "device_forbidden").isDeviceForbidden && !failure(403, "role_forbidden").isDeviceForbidden
      && !failure(401).isDeviceForbidden)
  var libraryClock = clock
  let verifying = CloudLibrary(
    queue: fm.temporaryDirectory.appendingPathComponent("sn-sync-verify-" + UUID().uuidString), vault: vault,
    endpoint: CloudEndpoint(vault.value!.endpoint)!, now: { libraryClock })
  let token = vault.value!.token
  assert(
    !verifying.verifySoon(token: "sn_device_v1_" + String(repeating: "b", count: 43))
      && verifying.verifySoon(token: token) && !verifying.verifySoon(token: token))
  libraryClock = libraryClock.addingTimeInterval(301)
  assert(verifying.verifySoon(token: token))
  verifying.markRevoked(token: token)
  libraryClock = libraryClock.addingTimeInterval(301)
  assert(!verifying.verifySoon(token: token) && verifying.needsRepair)
  print(
    "PASS: local-only offer rules, per-account snooze for every dialog outcome (no 5 s re-pop), copy for all reasons and the plan link"
  )
}
