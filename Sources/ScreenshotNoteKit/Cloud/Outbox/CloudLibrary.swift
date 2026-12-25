import AppKit
import CryptoKit
import ImageIO
import Security

struct CloudJob: Codable {
  /// 2 = the job holds originals of videos. An app before ADR 0009 would upload the note and delete them with the job; it
  /// leaves an unknown version alone and counts it among the unreadable items.
  let schemaVersion: Int
  let endpoint: String
  let ownerID: UUID
  let sessionID: UUID
  var manifest: CloudManifest
  var manifestDigest: String?
  // Texts of the downloaded session as the base of the three-way merge when adding images.
  var base: CloudLibrary.CloudEdit.Fields? = nil
  // Context attachments of the new screenshots with hashes; uploaded after the session commit.
  var attachments: [CloudAttachment]? = nil
  // Indexes of videos whose cloud version is still computed from `local/` (ADR 0009).
  var pendingVideos: [Int]? = nil
  // Set for a job with originals of videos; until they are placed they are in `local/`.
  var originals: Original? = nil
  // Indexes of videos the web did not take (length, size, encoding): sent once it publishes its limits (ADR 0009).
  var heldVideos: [Int]? = nil
  // Attachments already in the cloud; their files stay until the job ends, so that Save Locally returns everything.
  var sent: [CloudAttachment]? = nil
  /// Indexes in `pendingVideos` that only change the annotations of a video already in the cloud; the value says whether
  /// it had some before.
  var layerEdits: [Int: Bool]? = nil
  // The session was seen in the session index; only then does its absence there end the marker.
  var indexed: Bool? = nil
  /// Selectors and names in the captions (`captionPageData`), taken out when the folder stops allowing them.
  var pageData: [String]? = nil
  /// Set before the captions are sent with `pageData`: the web may have them although no answer came.
  var pageDataSent: Bool? = nil
}
struct RemoteSession: Decodable {
  struct Image: Decodable {
    let index: Int
    let path: String
  }
  let id: UUID
  let title: String
  let comment: String
  let captions: [String]
  let images: [Image]
  let revision: FlexibleString?
}

final class CloudLibrary {
  static let shared = CloudLibrary()
  let endpoint: CloudEndpoint
  let queue: URL
  let vault: CloudCredentialStore
  let now: () -> Date
  var connection: CloudConnection?
  private(set) var syncing = false
  var connecting = false
  var retryAt = Date.distantPast
  // Share Retry-After applies only to the account and origin it came for.
  var shareRetry: (account: String, until: Date)?
  var nextPoll = Date.distantPast
  var lastError: String?
  // Plan errors (402, 413 billing_storage_limit) are reported right after saving, not only in the cloud window.
  var onQuotaFailure: ((CloudFailure) -> Void)?
  // The queue passed without an error; the plan or storage warning goes away.
  var onDrained: (() -> Void)?
  // A personal job was uploaded and the personal library is not waiting; the personal warning goes away even with a blocked team.
  var onPersonalRecovered: (() -> Void)?
  // 403 device_forbidden while uploading; the app schedules a device state check.
  var onDeviceForbidden: ((String) -> Void)?
  // Fresh plan state from /me on every queue pass.
  var onAccess: ((UUID, CloudAccess?, Date) -> Void)?
  /// A manual Upload Now does not wait for the back-off after a plan or storage error.
  func retryNow() {
    retryAt = .distantPast
    cooldowns.removeAll()
  }
  /// Library of a job by folder owner; plan and capacity apply to each separately.
  enum Library: Hashable {
    case personal
    case team(UUID)
    case unknown(UUID)
    case edit(UUID)
  }
  // Back-off after a plan or storage error per library; applies only to the account that got it.
  var cooldowns: [Library: Date] = [:]
  private var cooldownAccount: UUID?
  /// Some team (or unknown) library waits after a plan or storage error.
  var teamBlocked: Bool {
    activeCooldowns.contains {
      if case .team = $0.key { return true }
      if case .unknown = $0.key { return true }
      return false
    }
  }
  // Another account's back-offs do not apply, not even for display before the next pass.
  private var activeCooldowns: [Library: Date] {
    cooldownAccount == connection?.ownerID ? cooldowns.filter { $0.value > now() } : [:]
  }
  /// Until when the library waits after a plan or storage error.
  func cooldown(_ library: Library) -> Date? { activeCooldowns[library] }
  // Only a library that still has a waiting job or edit is blocked.
  private var anyLibraryBlocked: Bool {
    let active = activeCooldowns
    guard !active.isEmpty else { return false }
    return jobs().contains { active[library($0.1)] != nil } || edits().contains { active[.edit($0.1.sessionID)] != nil }
  }
  var didChange: (() -> Void)?

  let recycle: (URL) throws -> Void
  init(
    queue: URL = draftRoot.deletingLastPathComponent().appendingPathComponent("Cloud Outbox", isDirectory: true),
    vault: CloudCredentialStore? = nil, endpoint: CloudEndpoint = CloudBuild.endpoint,
    now: @escaping () -> Date = Date.init,
    recycle: @escaping (URL) throws -> Void = { try fm.trashItem(at: $0, resultingItemURL: nil) }
  ) {
    self.queue = queue
    self.endpoint = endpoint
    self.vault = vault ?? CloudKeychain(endpoint: endpoint)
    self.now = now
    self.recycle = recycle
    do {
      if let saved = try self.vault.load() {
        guard CloudEndpoint(saved.endpoint) == endpoint, CloudConnection.validToken(saved.token),
          Self.browserURL(saved) != nil
        else { throw CloudFailure.invalid }
        connection = saved
      }
    } catch { lastError = L("cloud.library.savedConnectionNotLoaded") }
  }
  var lastForcedVerify: Date?
  // Videos sent in the background, and cloud versions computed; a paused encoder must not hold up the others.
  var videoTask: Task<Void, Never>?
  var encodeTask: Task<Void, Never>?
  /// What the web takes, from the last /me; nil = not read yet.
  private(set) var webVideo: CloudVideoLimits?
  private var webVideoRead = Date.distantPast
  func readWeb(_ me: CloudOwner) {
    webVideo = me.video?.limits ?? .old
    webVideoRead = now()
  }
  /// The queue pass has just read it.
  var webVideoIsFresh: Bool { webVideo != nil && abs(now().timeIntervalSince(webVideoRead)) < 60 }
  /// The original of an image of a downloaded session, for a video an old web did not take.
  var savedVideo: (UUID, String) -> SavedVideo? = { CloudFolders.shared.savedVideo($0, image: $1) }
  /// Videos refused in this run whose job still waits for its other videos before it goes to Parked.
  var refusedVideos: [String: String] = [:]
  /// Videos the web knows will come; asked again after a relaunch, the web only confirms a mark it has.
  var announcedVideos = Set<String>()
  var videoWait: @Sendable (TimeInterval) async throws -> Void = {
    try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
  }
  var encodingPause: @Sendable () -> EncodingPause? = { backgroundEncodingPause() }
  /// Why a video that still needs its cloud version waits; nil = none waits.
  var videoWaitReason: EncodingPause? { encodeTask == nil ? nil : encodingPause() }
  /// The cloud does not take the video of this item; the session goes with its poster. `reason` nil: the limits of an old web.
  var onVideoStaysLocal: (_ index: Int, _ title: String, _ reason: String?) -> Void = { index, title, reason in
    CloudFolders.shared.notify(reason ?? LF("cloud.uploads.videoStaysLocal", index, title))
  }
  var pendingCount: Int {
    jobs().count + edits().count + tagEdits().count + removals().count
      + videoJobs().filter { belongs($0.1.endpoint, $0.1.ownerID) && $0.1.pendingVideos?.isEmpty == false }.count
  }
  /// Originals waiting for the directory of their folder (download, missing volume, failed copy).
  var waitingOriginals: Int {
    videoJobs().filter { $0.1.originals == .keep && belongs($0.1.endpoint, $0.1.ownerID) }.count
  }
  var legacyPendingCount: Int {
    entries().filter { readJob($0) == nil }.count + videoEntries().filter { readJob($0, strict: false) == nil }.count
  }
  func readJob(_ directory: URL, strict: Bool = true) -> CloudJob? {
    guard let handle = try? FileHandle(forReadingFrom: directory.appendingPathComponent("job.json")) else { return nil }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: 167_772_161), data.count <= 167_772_160,
      let job = try? JSONDecoder().decode(CloudJob.self, from: data), (1...2).contains(job.schemaVersion),
      job.manifest.valid,
      job.manifestDigest == nil || job.manifestDigest!.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
      !strict || directory.lastPathComponent == job.sessionID.uuidString.lowercased()
    else { return nil }
    return job
  }
  func entries() -> [URL] {
    ((try? fm.contentsOfDirectory(at: queue, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
  }
  func jobs() -> [(URL, CloudJob)] {
    guard let c = connection, let owner = c.ownerID else { return [] }
    return entries().compactMap { directory in
      guard let job = readJob(directory), job.endpoint == c.endpoint, job.ownerID == owner,
        directory.lastPathComponent == job.sessionID.uuidString.lowercased()
      else { return nil }
      return (directory, job)
    }
  }
  /// An addition to a session not yet confirmed by the server.
  func hasPending(_ id: UUID) -> Bool {
    jobs().contains { $0.1.sessionID == id } || edits().contains { $0.1.sessionID == id }
  }
  /// The server rejected tags; the session file stays local.
  var onTagsRejected: ((UUID, TagChange) -> Void)?
  /// Parking failed: the item stays in the queue with a back-off and the message says so.
  static func unparkedReason(_ title: String, _ error: Error) -> String {
    LF(
      "cloud.library.changeSessionNotUploaded", title,
      (error as? CloudFailure)?.message ?? error.localizedDescription)
  }
  /// Sessions whose edit is being sent (PATCH or loading for a merge).
  var editsInFlight = Set<UUID>()
  var onEditConflict: ((UUID, CloudEdit.Fields) -> Void)?
  func pendingExtension(_ id: UUID) -> Bool {
    jobs().contains { $0.1.sessionID == id && $0.1.manifest.base_images != nil }
  }
  /// Folder name and kind for messages; defaults to the cloud folder catalog.
  var folderInfo: (UUID) -> (name: String, team: Bool, owner: UUID)? = { CloudFolders.shared.folderInfo($0) }
  private func teamFolder(_ job: CloudJob) -> String? {
    job.manifest.folder_id.flatMap { folderInfo($0) }.flatMap { $0.team ? $0.name : nil }
  }
  /// Reason for parking an upload job (Parked…).
  private func uploadParkReason(_ cause: OutboxParkCause, _ job: CloudJob) -> String {
    switch cause {
    case .folderRequired: return L("cloud.library.sessionWithoutCloudFolder")
    case .folderTrashed:
      return L(
        "cloud.library.cloudFolderWebTrash"
      )
    case .sessionTrashed:
      return L(
        "cloud.library.sessionWebTrashRestore")
    case .roleForbidden:
      return LF(
        "cloud.library.roleDoesntAllowUploading",
        teamFolder(job) ?? job.manifest.configuration)
    case .teamUnavailable:
      return LF(
        "cloud.library.cloudFolderIsntAvailable",
        teamFolder(job) ?? "")
    case .conflict:
      return job.manifest.base_images == nil
        ? L("cloud.library.sessionAlreadyExistsCloud")
        : L("cloud.library.sessionCantExtendedCloud")
    case .cannotExtend, .notFound, .rejected:
      return L("cloud.library.sessionCantExtendedCloud")
    }
  }
  // Without a folder record the owner is unknown; the job must not fall into the personal library.
  private func library(_ job: CloudJob) -> Library {
    guard let folder = job.manifest.folder_id, let info = folderInfo(folder) else {
      return .unknown(job.manifest.folder_id ?? job.sessionID)
    }
    return info.team ? .team(info.owner) : .personal
  }
  // Failure count of each job and its back-off; one bad job does not block the others.
  private struct Failure: Codable {
    var count = 0
    var permanent = 0
    var timeouts = 0
    var next: Double = 0
    var message = ""
  }
  private var failuresFile: URL { queue.appendingPathComponent(".failures.json") }
  private func failures() -> [String: Failure] {
    (try? Data(contentsOf: failuresFile)).flatMap { try? JSONDecoder().decode([String: Failure].self, from: $0) } ?? [:]
  }
  /// Unsaved failure counters mean retries without back-off; the failure is logged.
  private func saveFailures(_ value: [String: Failure]) {
    if value.isEmpty {
      bestEffort("outbox failure counters removal") {
        if fm.fileExists(atPath: failuresFile.path) { try fm.removeItem(at: failuresFile) }
      }
      return
    }
    bestEffort("outbox failure counters write") {
      try fm.createDirectory(at: queue, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try JSONEncoder().encode(value).write(to: failuresFile, options: .atomic)
    }
  }
  func clearFailure(_ key: String) {
    var all = failures()
    if all.removeValue(forKey: key) != nil { saveFailures(all) }
  }
  /// Deleting attachments backs off per queue file (session and account); parking or dropping an item clears the session's back-offs in all accounts.
  func clearRemovalFailures(_ session: String) {
    var all = failures()
    let keys = all.keys.filter { $0 == "removal:" + session || $0.hasPrefix("removal:" + session + "-") }
    guard !keys.isEmpty else { return }
    for key in keys { all.removeValue(forKey: key) }
    saveFailures(all)
  }
  func removalKey(_ file: URL) -> String { "removal:" + file.deletingPathExtension().lastPathComponent }
  func deferred(_ key: String) -> Bool { (failures()[key]?.next ?? 0) > now().timeIntervalSince1970 }
  /// Number of failed attempts of a session job (for display and tests).
  func failureCount(_ id: UUID) -> Int {
    let lower = id.uuidString.lowercased()
    return (failures()["job:" + lower]?.count ?? 0) + (failures()["edit:" + lower]?.count ?? 0)
  }
  func failureCount(key: String) -> Int { failures()[key]?.count ?? 0 }
  enum FailureKind { case permanent, timeout, transient, stop }
  static func classify(_ error: Error) -> FailureKind {
    if let failure = error as? CloudFailure {
      // Access, plan, full storage and rate limit stop the job; plan and storage then block sync only for its library.
      if [401, 403, 429].contains(failure.status) || failure.isQuota { return .stop }
      if [400, 413, 415].contains(failure.status) || failure.invalidResponse { return .permanent }
      return .transient
    }
    if let failure = error as? URLError {
      if failure.code == .timedOut { return .timeout }
      // Only a lost connection stops the whole queue; other network errors are job errors.
      let offline: [URLError.Code] = [
        .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
        .internationalRoamingOff, .dataNotAllowed,
      ]
      return offline.contains(failure.code) ? .stop : .transient
    }
    return .transient
  }
  /// A rejected item that could not be parked stays in the queue with a back-off (regardless of error kind and attempt count),
  /// so it does not come back on every sync.
  func holdUnparked(_ error: Error, key: String) {
    var all = failures()
    var entry = all[key] ?? Failure()
    entry.count += 1
    entry.message = (error as? CloudFailure)?.message ?? error.localizedDescription
    entry.next =
      now().timeIntervalSince1970
      + max((error as? CloudFailure)?.retryAfter ?? 0, min(3600, 30 * pow(2, Double(min(entry.count, 8) - 1))))
    all[key] = entry
    saveFailures(all)
  }
  /// Records a job error with a back-off; returns whether to stop the queue and whether to park the job.
  func noteFailure(_ error: Error, key: String) -> (stop: Bool, park: Bool) {
    let kind = Self.classify(error)
    if kind == .stop { return (true, false) }
    var all = failures()
    var entry = all[key] ?? Failure()
    entry.count += 1
    if kind == .permanent { entry.permanent += 1 }
    if kind == .timeout { entry.timeouts += 1 }
    entry.message = (error as? CloudFailure)?.message ?? error.localizedDescription
    let backoff = min(3600, 30 * pow(2, Double(min(entry.count, 8) - 1)))
    entry.next = now().timeIntervalSince1970 + max((error as? CloudFailure)?.retryAfter ?? 0, backoff)
    // A too-large request (413 outside the quota) will not succeed on retry; park it right away.
    let park = entry.permanent >= 3 || entry.timeouts >= 5 || (error as? CloudFailure)?.status == 413
    if park { all.removeValue(forKey: key) } else { all[key] = entry }
    saveFailures(all)
    return (false, park)
  }
  var drainFailure: String?
  // Plan or storage message from this pass; does not stop the queue like lastError.
  var passQuota: String?
  // A request during a running pass is repeated right after it; the caller waits for it to finish.
  private var syncAgain = false
  private var syncWaiters: [CheckedContinuation<Void, Never>] = []
  // Cloud folders changed by uploads; downloaded after saving. An edit or deletion = all folders.
  var uploadedFolders = Set<UUID>(), changedAll = false
  /// nil = download all folders.
  func takeChangedFolders() -> Set<UUID>? {
    defer {
      uploadedFolders = []
      changedAll = false
    }
    return changedAll ? nil : uploadedFolders
  }
  @MainActor func sync() async {
    if syncing {
      syncAgain = true
      await withCheckedContinuation { syncWaiters.append($0) }
      return
    }
    // Repeats only while work remains; the pass may have uploaded new jobs itself.
    repeat {
      syncAgain = false
      await syncPass()
    } while syncAgain && pendingCount > 0
    sendPendingVideos()
    // Waiting callers continue only after the last pass, so they do not download sessions before the AI title.
    let waiting = syncWaiters
    syncWaiters = []
    for waiter in waiting { waiter.resume() }
  }
  @MainActor private func syncPass() async {
    guard !syncing, !connecting, now() >= retryAt, !needsRepair, let c = connection, let owner = c.ownerID,
      let endpoint = CloudEndpoint(c.endpoint)
    else { return }
    if cooldownAccount != owner {
      cooldowns.removeAll()
      cooldownAccount = owner
    }
    // All waiting jobs belong to libraries with a back-off: the pass would upload nothing.
    let waiting = jobs()
    let waitingEdits = edits()
    if !(waiting.isEmpty && waitingEdits.isEmpty), removals().isEmpty,
      tagEdits().allSatisfy({ cooldown(.edit($0.1.sessionID)) != nil }),
      waiting.allSatisfy({ cooldown(library($0.1)) != nil }),
      waitingEdits.allSatisfy({ cooldown(.edit($0.1.sessionID)) != nil })
    {
      return
    }
    syncing = true
    lastError = nil
    drainFailure = nil
    passQuota = nil
    didChange?()
    defer {
      syncing = false
      didChange?()
    }
    // Plan reports come only after the pass, so a modal dialog does not hold up other libraries.
    var reports: [CloudFailure] = []
    var personalUploaded = false
    var personalBlocked = false
    defer {
      if personalUploaded && !personalBlocked && cooldown(.personal) == nil { onPersonalRecovered?() }
      for report in reports { onQuotaFailure?(report) }
    }
    // Waiting for AI titles runs alongside other jobs; the pass ends only after them, even after an error.
    var titles: [Task<Void, Never>] = []
    do {
      let requestedAt = Date()
      let me = try await CloudTransport.shared.request(endpoint, "/api/v1/me", token: c.token)
      let current = try APIEnvelope<CloudOwner>.decode(me)
      guard current.id == owner else { throw CloudFailure.invalid }
      readWeb(current)
      onAccess?(owner, current.cloud, requestedAt)
      var rebased: [UUID: Int] = [:]
      var tried = Set<String>()
      // The queue is reread after each job; a failed, parked or blocked job is skipped in this pass.
      while let (directory, original) = jobs().first(where: {
        !tried.contains($0.0.lastPathComponent) && !deferred("job:" + $0.0.lastPathComponent)
          && cooldown(library($0.1)) == nil
      }) {
        let key = "job:" + directory.lastPathComponent
        // A folder this Mac stopped syncing: nothing is sent, the item stays parked.
        if stopped(original.manifest.folder_id, original.sessionID) {
          parkJobOrHold(directory, original, reason: Self.stoppedFailure.message, report: false)
          continue
        }
        // The server would reject an older job without a folder, so it is parked.
        if original.manifest.folder_id == nil && original.manifest.base_images == nil {
          parkJobOrHold(
            directory, original, reason: L("cloud.library.sessionWithoutCloudFolder"))
          continue
        }
        do {
          if let title = try await upload(directory, original, endpoint: endpoint, connection: c, owner: owner) {
            titles.append(title)
          }
          // A job that could not be parked (rejected video) stayed in the queue with its back-off.
          if !fm.fileExists(atPath: directory.path) {
            clearFailure(key)
            if library(original) == .personal { personalUploaded = true }
          }
        } catch {
          let addition = original.manifest.base_images != nil
          switch OutboxPolicy.disposition(
            for: error, operation: .upload(addition: addition, team: teamFolder(original) != nil))
          {
          case .rebase where rebased[original.sessionID, default: 0] < 3:
            // The session changed elsewhere meanwhile: texts are merged and new screenshots move after the others.
            rebased[original.sessionID, default: 0] += 1
            do { try await rebase(directory, original, endpoint: endpoint, token: c.token) } catch {
              tried.insert(directory.lastPathComponent)
              // An error loading the session for the merge goes through the same table (a verified 404 of an addition parks).
              if case .park(let cause) = OutboxPolicy.disposition(
                for: error, operation: .upload(addition: addition, team: teamFolder(original) != nil))
              {
                parkJobOrHold(directory, original, reason: uploadParkReason(cause, original))
              } else if try jobFailed(error, key: key, directory: directory, job: original) {
                throw error
              }
            }
          case .toFolderRoot where original.manifest.subfolder_id != nil && original.manifestDigest == nil:
            // The subfolder disappeared meanwhile: the session is uploaded to the folder root.
            var job = original
            job.manifest.subfolder_id = nil
            do {
              try JSONEncoder().encode(job).write(to: directory.appendingPathComponent("job.json"), options: .atomic)
            } catch {
              tried.insert(directory.lastPathComponent)
              if try jobFailed(error, key: key, directory: directory, job: original) { throw error }
            }
          case .park(let cause):
            // A job that cannot be sent is parked aside (Parked…) so it does not block the queue.
            parkJobOrHold(directory, original, reason: uploadParkReason(cause, original))
          case .cooldown:
            // Plan or capacity stops only the job's library; other libraries go on in the same pass.
            let failure = CloudFailure.of(error)
            let owner = library(original)
            cooldowns[owner] = now().addingTimeInterval(max(900, failure.retryAfter) + Double.random(in: 0...2))
            var reported = failure
            switch owner {
            case .personal: break
            // Plan and capacity of a team folder belong to the team; the message names it.
            case .team:
              reported = failure.withMessage(
                LF("cloud.library.teamFolder", teamFolder(original) ?? "", failure.message))
              reported.team = true
            // An unknown owner is not reported in a dialog; it stays only in the window state.
            case .unknown, .edit: reported.team = true
            }
            if passQuota == nil || owner == .personal { passQuota = reported.message }
            if owner == .personal { personalBlocked = true }
            if case .unknown = owner {} else { reports.append(reported) }
            tried.insert(directory.lastPathComponent)
          default:
            tried.insert(directory.lastPathComponent)
            if try jobFailed(error, key: key, directory: directory, job: original) { throw error }
          }
        }
      }
      for task in titles { await task.value }
      titles = []
      // An edit or deletion can change any folder; full download even on partial success.
      if !edits().isEmpty || !removals().isEmpty { changedAll = true }
      if !tagEdits().isEmpty { changedAll = true }
      try await sendTags(endpoint: endpoint, token: c.token)
      try await sendEdits(endpoint: endpoint, token: c.token)
      try await sendRemovals(endpoint: endpoint, connection: c)
      if let parked = lastError { throw CloudFailure(parked) }
      if let failure = drainFailure {
        // Failed jobs each wait for their back-off; the next pass starts at the nearest one.
        lastError = failure
        let soonest = failures().values.map(\.next).min() ?? 0
        retryAt = max(now().addingTimeInterval(5), Date(timeIntervalSince1970: soonest))
      }
      if anyLibraryBlocked {
        lastError = passQuota ?? lastError ?? L("cloud.library.uploadsOneLibrariesWaiting")
      } else if drainFailure == nil {
        onDrained?()
      }
    } catch {
      for task in titles { await task.value }
      if (error as? CloudFailure)?.status == 401 {
        markRevoked(token: c.token)
        return
      }
      if (error as? CloudFailure)?.isDeviceForbidden == true { onDeviceForbidden?(c.token) }
      lastError =
        (error as? CloudFailure)?.message ?? L("cloud.transferFailedLocalQueue")
      // Plan or storage outside a job (edits, deletions) stops the whole queue for longer.
      let quota = (error as? CloudFailure)?.isQuota ?? false
      if quota, let failure = error as? CloudFailure { reports.append(failure) }
      let delay = max(quota ? 900 : 5, (error as? CloudFailure)?.retryAfter ?? 15)
      retryAt = now().addingTimeInterval(delay + Double.random(in: 0...2))
    }
  }
  static var aiTitleWait: UInt64 = 15_000_000_000
  /// Folder or session whose sync this Mac ended; set by AppDelegate.
  var isStopped: ((UUID?, UUID) -> Bool)?
  func stopped(_ folder: UUID?, _ session: UUID) -> Bool { isStopped?(folder, session) ?? false }
  static var stoppedFailure: CloudFailure {
    var failure = CloudFailure(
      L(
        "cloud.library.folderNoLongerSyncs"
      ))
    failure.local = .folderStopped
    return failure
  }
}
