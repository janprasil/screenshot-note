import AppKit

/// Why notes are not uploaded to the cloud.
enum SyncBlock: String, CaseIterable {
  case revoked, trialEnded, subscriptionEnded, noPlan, storageFull

  /// Personal plan state from /me; an active or unknown state blocks nothing.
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
    case .revoked: return L("cloud.syncBlock.macDisconnectedCloud")
    case .trialEnded: return L("cloud.syncBlock.trialEnded")
    case .subscriptionEnded: return L("cloud.syncBlock.subscriptionEnded")
    case .noPlan: return L("cloud.syncBlock.uploadingNeedsActivePlan")
    case .storageFull: return L("cloud.syncBlock.notEnoughCloudStorage")
    }
  }
  var message: String {
    switch self {
    case .revoked:
      return L(
        "cloud.syncBlock.macRemovedConnectedDevices"
      )
    case .trialEnded:
      return L(
        "cloud.syncBlock.notesQueuedUntilPaidPlan"
      )
    case .subscriptionEnded:
      return L(
        "cloud.syncBlock.paymentFailedSubscriptionCanceled"
      )
    case .noPlan:
      return L(
        "cloud.syncBlock.notesQueuedUntilTrialOrPlan"
      )
    case .storageFull:
      return L(
        "cloud.syncBlock.sessionDoesntFitRemaining"
      )
    }
  }
  /// Short reason for the menu and the cloud window.
  var reason: String {
    switch self {
    case .revoked: return L("cloud.syncBlock.macDisconnected")
    case .trialEnded: return L("cloud.syncBlock.trialEndedInline")
    case .subscriptionEnded: return L("cloud.syncBlock.subscriptionEndedInline")
    case .noPlan: return L("cloud.syncBlock.noPlan")
    case .storageFull: return L("cloud.syncBlock.lowCloudStorage")
    }
  }
  var primary: String {
    switch self {
    case .revoked: return L("common.reconnect")
    case .trialEnded: return L("cloud.syncBlock.upgradePaidPlan")
    case .subscriptionEnded: return L("cloud.syncBlock.openBilling")
    case .noPlan: return L("cloud.syncBlock.choosePlan")
    case .storageFull: return L("cloud.syncBlock.upgradePlan")
    }
  }
}

/// Notice of paused sync: menu, cloud window and a one-time dialog.
/// Called only from the main thread (library callbacks switch to main).
final class SyncBlockNotice {
  static let shared = SyncBlockNotice()
  /// How the dialog ended; decides how soon it may show again.
  enum Outcome { case primary, later, localOnlyDone, localOnlyCancelled, busy, localOnlyFailed }
  private var planDeniedAt: Date?, storageFullAt: Date?, failedOwner: UUID?
  private let defaults: UserDefaults, now: () -> Date
  var onReconnect: (() -> Void)?
  /// Disconnects the Mac; returns an error when disconnecting failed.
  var onLocalOnly: (() -> String?)?
  init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
    self.defaults = defaults
    self.now = now
  }
  // The personal library waits 15 minutes after a plan error; the error applies until the next attempt runs.
  private func recent(_ date: Date?) -> Bool { date.map { now().timeIntervalSince($0) < 1200 } ?? false }

  /// Personal library only; a team error has its own message with the folder name.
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
  /// /me started only after the error: allowed upload clears the plan denial; an older response does not.
  func accessUpdated(_ access: CloudAccess?, requestedAt: Date) {
    if access?.upload_allowed == true, let denied = planDeniedAt, requestedAt > denied { planDeniedAt = nil }
  }
  func current(library: CloudLibrary = .shared, folders: CloudFolders = .shared) -> SyncBlock? {
    block(
      owner: library.connection?.ownerID, needsRepair: library.needsRepair, access: folders.personalCloudAccess,
      personal: folders.topics.contains { $0.cloudTeam != true })
  }
  /// Decision without depending on the library and folders (tests).
  func block(owner: UUID?, needsRepair: Bool, access: CloudAccess?, personal: Bool) -> SyncBlock? {
    guard let owner else { return nil }
    if needsRepair { return .revoked }
    let failed = owner == failedOwner
    // A fresh 402 applies until a newer /me or a successful queue clears it.
    let denied = failed && recent(planDeniedAt)
    // Proactively only with a personal cloud folder; the personal plan does not bother a team-only user.
    if let access, !access.upload_allowed, let plan = SyncBlock.fromPlan(access.state), personal || denied {
      return plan
    }
    if denied { return .noPlan }
    if failed && recent(storageFullAt) { return .storageFull }
    return nil
  }
  /// The user also has team folders; the personal plan does not block those.
  func hasTeamFolders(_ folders: CloudFolders = .shared) -> Bool { folders.topics.contains { $0.cloudTeam == true } }
  /// Disconnecting would also drop team folders; not offered to a paying user with full storage.
  func offersLocalOnly(_ block: SyncBlock, folders: CloudFolders = .shared) -> Bool {
    Self.offersLocalOnly(block, teams: hasTeamFolders(folders), plan: folders.personalCloudAccess?.state)
  }
  static func offersLocalOnly(_ block: SyncBlock, teams: Bool, plan: String?) -> Bool {
    !teams && (block != .storageFull || plan != "paid")
  }
  static func alert(_ block: SyncBlock, localOnly: Bool) -> NSAlert {
    let alert = makeAlert(
      block.title, block.message,
      buttons: [block.primary] + (localOnly ? [L("cloud.syncBlock.useLocallyOnly")] : []) + [L("common.later")],
      escape: true,
      onTop: true)
    alert.icon = NSImage(systemSymbolName: "exclamationmark.icloud.fill", accessibilityDescription: nil)?
      .withSymbolConfiguration(
        NSImage.SymbolConfiguration(pointSize: 48, weight: .regular).applying(.init(hierarchicalColor: .systemOrange)))
    return alert
  }
  /// Disconnect confirmation: Disconnect and Use Locally / Cancel.
  static func localOnlyConfirmation() -> NSAlert {
    makeAlert(
      L("cloud.syncBlock.useScreenshotNoteLocally"),
      L(
        "cloud.syncBlock.macDisconnectCloudCloud"
      ), buttons: [L("cloud.syncBlock.disconnectUseLocally"), L("common.cancel")], escape: true, onTop: true)
  }
  static func planURL(_ library: CloudLibrary = .shared) -> URL? {
    library.connection.flatMap { CloudEndpoint($0.endpoint) }?.path("/settings/plan")
  }
  // Snoozing applies to the account and origin; another account with the same problem still gets the notice.
  func snoozeKey(_ block: SyncBlock, endpoint: String?, owner: UUID?) -> String {
    "sync-block-snooze:" + block.rawValue + ":"
      + sessionFingerprint(Data(((endpoint ?? "") + (owner?.uuidString ?? "")).utf8))
  }
  /// The check runs every 5 s, so every dialog close without disconnecting snoozes.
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
  /// Dialog once a day per reason and account; `force` from the menu always shows it.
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
      let busy = L("cloud.syncBlock.cloudTransferringDataRight")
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
