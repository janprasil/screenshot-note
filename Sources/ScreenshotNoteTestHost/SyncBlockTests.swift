import AppKit

@testable import ScreenshotNoteKit

/// Paused sync: reasons, no false notices, clearing after recovery and snoozing per account.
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

  // Without a connected account nothing; a revoked Mac always (even with only team folders).
  assert(block(access("trial_expired", false), owner: nil) == nil)
  assert(block(nil, personal: false, repair: true) == .revoked && block(access("paid", true), repair: true) == .revoked)

  // False notices: billing off or unknown, uploads allowed, an active plan, a free team plan.
  assert(block(nil) == nil && block(access("trial_expired", true)) == nil && block(access("not_started", true)) == nil)
  assert(
    block(access("paid", true)) == nil && block(access("trial", true)) == nil
      && block(access("team_free", false)) == nil && block(access("paid", false)) == nil)
  // A team-only user: the personal plan does not block proactively.
  assert(
    block(access("trial_expired", false), personal: false) == nil
      && block(access("subscription_ended", false), personal: false) == nil)

  // Proactively by the plan state from /me.
  assert(
    block(access("trial_expired", false)) == .trialEnded
      && block(access("subscription_ended", false)) == .subscriptionEnded
      && block(access("not_started", false)) == .noPlan)
  print(
    "PASS: sync paused reasons follow /me upload_allowed and plan state; billing off, active plans and team-only users get no notice"
  )

  // A team error does not count toward the personal notice.
  notice.record(failure(402, team: true), owner: owner)
  notice.record(failure(413, "billing_storage_limit", team: true), owner: owner)
  assert(block(nil) == nil && block(nil, personal: false) == nil)
  // 413 resource_limit is not the account quota.
  notice.record(failure(413, "resource_limit"), owner: owner)
  assert(block(nil) == nil)

  // A personal 402: applies even without a personal folder and without a known state; with the state it shows the exact reason.
  notice.record(failure(402), owner: owner)
  assert(
    block(nil) == .noPlan && block(nil, personal: false) == .noPlan
      && block(access("trial_expired", false), personal: false) == .trialEnded)
  // An older /me (started before the error) does not clear the 402, even when the saved state claims uploads work.
  notice.accessUpdated(access("paid", true), requestedAt: clock.addingTimeInterval(-5))
  assert(block(nil) == .noPlan && block(access("paid", true)) == .noPlan)
  // Another account does not see the error.
  assert(block(nil, owner: other) == nil)
  // A newer /me with uploads allowed clears it; uploads not allowed do not.
  clock = clock.addingTimeInterval(10)
  notice.accessUpdated(access("trial_expired", false), requestedAt: clock)
  assert(block(nil) == .noPlan)
  notice.accessUpdated(access("paid", true), requestedAt: clock)
  assert(block(access("paid", true)) == nil)
  // Without a new response the error expires after the next queue attempt (20 min).
  notice.record(failure(402), owner: owner)
  clock = clock.addingTimeInterval(1199)
  assert(block(nil) == .noPlan)
  clock = clock.addingTimeInterval(2)
  assert(block(nil) == nil)
  // A successful queue clears a 402 and a lack of space right away.
  notice.record(failure(402), owner: owner)
  notice.clear()
  assert(block(nil) == nil)
  notice.record(failure(413, "billing_storage_limit"), owner: owner)
  assert(block(nil) == .storageFull && block(nil, personal: false) == .storageFull)
  notice.clear()
  assert(block(nil) == nil)
  // Switching accounts: the new account's error clears the previous one's state.
  notice.record(failure(413, "billing_storage_limit"), owner: owner)
  notice.record(failure(402), owner: other)
  assert(block(nil, owner: owner) == nil && block(nil, owner: other) == .noPlan)
  notice.clear()
  print(
    "PASS: 402/413 notices are personal only, survive an older /me, clear on a newer allowed /me, a drained queue, expiry or account switch"
  )

  // Use only locally: not with team folders, not for a paying user with full storage.
  assert(
    SyncBlockNotice.offersLocalOnly(.trialEnded, teams: false, plan: "trial_expired")
      && !SyncBlockNotice.offersLocalOnly(.trialEnded, teams: true, plan: "trial_expired"))
  assert(
    !SyncBlockNotice.offersLocalOnly(.storageFull, teams: false, plan: "paid")
      && SyncBlockNotice.offersLocalOnly(.storageFull, teams: false, plan: "trial")
      && SyncBlockNotice.offersLocalOnly(.revoked, teams: false, plan: nil))

  // Snoozing: the check runs every 5 s, every close without disconnecting must snooze; it applies per account and origin.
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

  // Texts: every reason has a title, a message, a button and a short reason in both languages; the plan one links to the plan page.
  for language in ["cs", "en"] {
    AppLanguage.override = language
    for reason in SyncBlock.allCases {
      assert(![reason.title, reason.message, reason.primary, reason.reason].contains { $0.isEmpty })
    }
    // The English text differs from the Czech key (a translation exists).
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
  // A removed Mac: the server returns 403 device_forbidden, the app verifies the device state right away (at most once per 5 min).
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
