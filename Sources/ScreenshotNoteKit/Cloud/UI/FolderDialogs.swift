import AppKit

enum FolderDialogs {
  /// May a dialog open right now? The periodic refresh limits it for everything it asks (`showModal`).
  @TaskLocal static var allowed: @MainActor @Sendable () -> Bool = { true }
  /// Local folders whose sync is being turned on; changes only on the main thread.
  nonisolated(unsafe) private(set) static var working = Set<String>()
  @MainActor static func begin(_ ids: [String]) -> Bool {
    guard working.isDisjoint(with: ids) else { return false }
    working.formUnion(ids)
    NotificationCenter.default.post(name: .folderSyncWorkChanged, object: nil)
    return true
  }
  @MainActor static func end(_ ids: [String]) {
    working.subtract(ids)
    NotificationCenter.default.post(name: .folderSyncWorkChanged, object: nil)
  }
  @MainActor static func name(_ initial: String) -> String? {
    let alert = NSAlert()
    alert.messageText = L("cloud.folderDialogs.cloudFolderName")
    alert.addButton(withTitle: L("common.continue"))
    alert.addButton(withTitle: L("common.cancel"))
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 330, height: 28))
    field.stringValue = initial
    alert.accessoryView = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    return field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  /// Where to move: personal cloud, or a team where the user is owner/admin; nil = cancelled.
  @MainActor static func library(for name: String, teams: [CloudLibraryRef], personal: Bool = true) -> CloudLibraryRef??
  {
    guard !teams.isEmpty else { return .some(nil) }
    let alert = NSAlert()
    alert.messageText = LF("cloud.folderDialogs.whereGo", name)
    alert.informativeText = L("cloud.folderDialogs.allTeamMembersSee")
    let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 330, height: 28), pullsDown: false)
    if personal { popup.addItem(withTitle: L("common.personalCloud")) }
    for team in teams { popup.addItem(withTitle: LF("common.teamNamed", team.name ?? L("common.team"))) }
    alert.accessoryView = popup
    alert.addButton(withTitle: L("common.continue"))
    alert.addButton(withTitle: L("common.cancel"))
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let index = popup.indexOfSelectedItem - (personal ? 1 : 0)
    return .some(index < 0 ? nil : teams[index])
  }
  /// The chosen cloud folder and whether it was created now.
  @MainActor static func destination(_ initial: String) async throws -> (Topic, Bool)? {
    // The answers belong to the pairing they were given in.
    let pairing = CloudLibrary.shared.connection?.id
    func samePairing() throws {
      guard CloudLibrary.shared.connection?.id == pairing else { throw CancellationError() }
    }
    await CloudFolders.shared.refresh(CloudLibrary.shared.connection)
    if let error = CloudFolders.shared.lastError { throw CloudFailure(error) }
    let teams = try await CloudFolders.shared.manageableTeams()
    let personal = CloudFolders.shared.personalCloudAllowed
    guard personal || !teams.isEmpty else {
      await showModal { planRequired() }
      return nil
    }
    guard
      let choice = teams.isEmpty
        ? .some(nil) : await showModal({ library(for: initial, teams: teams, personal: personal) })
    else { return nil }
    try samePairing()
    let owner = choice?.id ?? CloudLibrary.shared.connection?.ownerID
    var title = initial
    for _ in 0..<20 {
      if let existing = CloudFolders.shared.topics.first(where: {
        $0.cloudOwnerID == owner && $0.name.lowercased() == title.lowercased()
      }) {
        let choice = await showModal {
          ask(
            LF("cloud.folderDialogs.cloudFolderAlreadyExists", existing.name),
            L("cloud.folderDialogs.mergingAddsNotesFolder"),
            buttons: [L("cloud.folderDialogs.merge"), L("cloud.folderDialogs.rename"), L("common.skip")])
        }
        try samePairing()
        if choice == 0 {
          // Deleted on the web while the dialog was open: the name is free now.
          guard let current = CloudFolders.shared.topics.first(where: { $0.id == existing.id }) else { continue }
          return (current, false)
        }
        let taken = title
        guard choice == 1, let renamed = await showModal({ name(taken) }) else { return nil }
        try samePairing()
        title = renamed
        continue
      }
      do { return (try await CloudFolders.shared.create(title, team: choice), true) } catch let error as CloudFailure
        where error.code == .folderNameTaken
      { await CloudFolders.shared.refresh(CloudLibrary.shared.connection) }
    }
    throw CloudFailure.invalid
  }
  /// Cloud without a plan: explanation and a link to plans on the web.
  @MainActor static func planRequired() {
    let choice = ask(
      L("common.cloudRequiresActivePlan"),
      L("cloud.folderDialogs.folderStaysMacOnly"),
      buttons: [L("cloud.folderDialogs.openPlans"), L("common.close")])
    if choice == 0,
      let endpoint = CloudLibrary.shared.connection.flatMap({ CloudEndpoint($0.endpoint) })
    {
      NSWorkspace.shared.open(endpoint.path("/settings/plan"))
    }
  }
  /// Checks the plan before moving; false = moving is not worth offering.
  @MainActor static func cloudReady() async -> Bool {
    _ = try? await CloudFolders.shared.manageableTeams()
    if CloudFolders.shared.canMoveToCloud { return true }
    await showModal { planRequired() }
    return false
  }
  /// pairing limits the batch to the pairing in which the user confirmed it.
  @MainActor static func move(_ sources: [Topic], confirm: Bool = true, pairing: UUID? = nil) async {
    guard await cloudReady(), let pairing = pairing ?? CloudLibrary.shared.connection?.id else { return }
    if confirm {
      let choice = await showModal {
        ask(
          L("cloud.folderDialogs.moveLocalFoldersCloud"), L("cloud.folderDialogs.recognizedScreenshotNoteNotes"),
          buttons: [L("common.continue"), L("common.cancel")])
      }
      guard choice == 0 else { return }
    }
    let ids = sources.map(\.id)
    guard begin(ids) else { return }
    defer { end(ids) }
    // A running background move finishes first; moved folders are skipped.
    func moveFinished() async {
      for _ in 0..<600 where FolderTransfers.shared.busy { try? await Task.sleep(nanoseconds: 100_000_000) }
    }
    await moveFinished()
    func current(_ id: String) -> Topic? { Topics.local.first { $0.id == id } }
    for id in ids {
      guard let source = current(id) else { continue }
      guard CloudLibrary.shared.connection?.id == pairing else { return }
      do {
        // Before the cloud folder is created; the transfer asks again only about something new.
        var agreed: [TransferProblem] = []
        func leaveOut(_ problems: [TransferProblem]) async -> Bool {
          let new = problems.filter { !agreed.contains($0) }
          if !new.isEmpty { guard await showModal({ confirmLeftOut(source, new) }) else { return false } }
          agreed += new
          return true
        }
        guard await leaveOut(try FolderTransfers.shared.problems(source)) else { continue }
        guard CloudLibrary.shared.connection?.id == pairing else { return }
        // A waiting move keeps its cloud folder, also when the local one has another name by now.
        let waiting = FolderTransfers.shared.target(of: source)
        guard
          let (target, created) = try await waiting == nil ? destination(source.name) : waiting.map({ ($0, false) })
        else { continue }
        let different =
          try !target.folder.isEmpty
          && !Topics.sameDestination(Topics.checkedDestination(target.folder), Topics.checkedDestination(source.folder))
        if different {
          let choice = await showModal {
            ask(
              L("cloud.folderDialogs.cloudFolderAlreadyLocal"), L("cloud.folderDialogs.existingCloudDirectoryKept"),
              buttons: [L("common.continue"), L("common.skip")])
          }
          if choice != 0 { continue }
        }
        // Browser context goes to the cloud only with consent; an earlier choice for the cloud folder applies.
        if let id = target.cloudFolderID, !CloudContextPolicies.has(id) {
          let policy = await movedContextPolicy(source) { await showModal { confirmMovedContext(source) } }
          if !CloudContextPolicies.has(id) { CloudContextPolicies.set(policy, for: id) }
        }
        // A background move may have started during the dialogs; the folder may also have moved, changed or gone.
        await moveFinished()
        guard CloudLibrary.shared.connection?.id == pairing else { return }
        guard let latest = current(id) else { continue }
        await applyEdits(source, latest, to: target, created: created)
        let done = try await untilRetry(latest) {
          try await FolderTransfers.shared.move(latest, to: target, created: created, ask: leaveOut)
        }
        if done { await adoptSettings(latest, target: target) }
      } catch is CancellationError {
      } catch { await showModal { showError(error.localizedDescription) } }
    }
  }
  /// The local folder was edited while the dialogs of its move were open: a cloud folder created with its name gets the
  /// new one, and the browser context for the cloud is only narrowed; more of it needs consent.
  @MainActor static func applyEdits(
    _ source: Topic, _ latest: Topic, to target: Topic, created: Bool, folders: CloudFolders = .shared
  ) async {
    if let id = target.cloudFolderID, latest.contextPolicy != source.contextPolicy {
      let policy = CloudContextPolicies.policy(id)
      CloudContextPolicies.set(policy.narrowed(to: latest.contextPolicy ?? ContextPolicy()), for: id)
    }
    guard created, latest.name != source.name, target.name == source.name,
      var renamed = folders.topics.first(where: { $0.cloudFolderID == target.cloudFolderID }),
      renamed.name == source.name
    else { return }
    renamed.name = latest.name
    do { _ = try await folders.update(renamed) } catch { folders.notify(error.localizedDescription) }
  }
  /// Runs a move; false = `FolderTransfers.resume` finishes it. That gets no modal message (nothing is retried under one),
  /// the folder settings show the move. Errors a retry cannot fix are thrown.
  @MainActor static func untilRetry(
    _ source: Topic, folders: CloudFolders = .shared, transfers: FolderTransfers = .shared,
    _ move: () async throws -> Bool
  ) async throws -> Bool {
    do { return try await move() } catch {
      let status = (error as? CloudFailure)?.status ?? 0
      guard error is URLError || status == 429 || status >= 500, transfers.target(of: source, folders: folders) != nil
      else { throw error }
      folders.lastError = error.localizedDescription
      return false
    }
  }
  /// Items a transfer cannot upload; true = the rest goes to the cloud and they stay on this Mac.
  @MainActor static func confirmLeftOut(_ source: Topic, _ problems: [TransferProblem]) -> Bool {
    NSApp.activate(ignoringOtherApps: true)
    return leftOutAlert(source, problems).runModal() == .alertSecondButtonReturn
  }
  static func leftOutAlert(_ source: Topic, _ problems: [TransferProblem]) -> NSAlert {
    let alert = makeAlert(
      LF("cloud.folderDialogs.someItemsCannotMove", source.displayName), L("cloud.folderDialogs.leftOutItemsStay"),
      buttons: [L("common.cancel"), L("cloud.folderDialogs.moveRest")])
    // The whole list, however long.
    let scroll = NSTextView.scrollableTextView()
    scroll.frame = NSRect(x: 0, y: 0, width: 420, height: min(220, 36 * problems.count + 12))
    scroll.borderType = .bezelBorder
    if let text = scroll.documentView as? NSTextView {
      text.isEditable = false
      // Selectable text would get the focus and swallow Return.
      text.isSelectable = false
      text.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
      text.textColor = .labelColor
      text.string = problems.map { $0.path + "\n    " + $0.reason.text }.joined(separator: "\n")
    }
    alert.accessoryView = scroll
    return alert
  }
  /// Shows a message on its own, also for a move finished in the background; tests replace it.
  @MainActor static var showMessage: (String) -> Void = notifyLater
  /// After a finished move: a cloud folder the move created takes over the settings of the local one, an existing one keeps
  /// its own and the user is told what differs (ADR 0012). A failure is only reported, the notes are moved.
  @MainActor static func adoptSettings(
    _ source: Topic, target: Topic, folders: CloudFolders = .shared, transfers: FolderTransfers = .shared
  ) async {
    guard let start = transfers.start(of: source, folders: folders) else { return }
    // Only the list of folders: a waiting move goes on before the periodic refresh.
    await folders.refresh(folders.currentConnection(), folders: [])
    func current() -> Topic? { folders.topics.first { $0.cloudFolderID == target.cloudFolderID } }
    func report(_ error: Error) { folders.notify(error.localizedDescription) }
    if start.created {
      for last in [false, true] {
        guard let moved = current() else { return }
        var settings = moved
        /// Not what was changed on the web since the move created the folder.
        func take<T: Equatable>(_ key: WritableKeyPath<Topic, T>) {
          if moved[keyPath: key] == start.target[keyPath: key] { settings[keyPath: key] = source[keyPath: key] }
        }
        take(\.detail)
        take(\.combined)
        take(\.combinedFile)
        take(\.markdownTemplate)
        take(\.combinedTemplate)
        take(\.commentTemplate)
        take(\.imageTemplate)
        if settings == moved { break }
        do {
          _ = try await folders.update(settings)
          break
        } catch let error as CloudFailure where error.code == .folderConflict && !last {
          // Changed on the web just now; `update` has loaded the new values.
        } catch { report(error) }
      }
      // Renamed while the move waited; on its own, so that a taken name does not hold up the other settings.
      if var moved = current(), start.name != source.name, moved.name == start.name {
        moved.name = source.name
        do { _ = try await folders.update(moved) } catch { report(error) }
      }
      if let moved = current(), let title = source.defaultTitle, moved.defaultTitle == start.target.defaultTitle,
        title != moved.defaultTitle
      {
        do { _ = try await folders.setDefaultTitle(moved, title) } catch { report(error) }
      }
    }
    guard let moved = current() else { return }
    // Another name chosen in the dialog of the move is not a difference.
    let named = start.name != source.name || source.formerCloudFolderID == moved.cloudFolderID
    let different = settingsDifferences(source, moved, name: named)
    if !different.isEmpty {
      let message = LF("cloud.transfers.settingsKept", moved.displayName, different.joined(separator: ", "))
      folders.notify(message)
      showMessage(message)
    }
  }
  /// What of the settings is not the same, by the names for the user; a missing template is the built-in one, which the
  /// API returns in its older form.
  private static func settingsDifferences(_ local: Topic, _ cloud: Topic, name: Bool) -> [String] {
    func templates(_ topic: Topic) -> [String] {
      [
        effectiveSessionTemplate(topic.markdownTemplate ?? defaultMarkdownTemplate),
        topic.commentTemplate ?? defaultCommentTemplate, topic.imageTemplate ?? defaultImageTemplate,
        topic.combined ? topic.combinedTemplate ?? defaultCombinedTemplate : "",
      ]
    }
    let mode = local.combined != cloud.combined || local.combined && local.combinedFile != cloud.combinedFile
    return [
      (name && local.name != cloud.name, L("cloud.transfers.settingName")),
      (local.detail != cloud.detail, L("cloud.transfers.settingDescription")),
      (mode, L("cloud.transfers.settingFile")),
      (templates(local) != templates(cloud), L("cloud.transfers.settingTemplates")),
      (local.defaultTitle != cloud.defaultTitle, L("cloud.transfers.settingDefaultTitle")),
    ].filter(\.0).map(\.1)
  }
  /// The context setting for the cloud folder of a moved one, on only with consent. Without a question when the global
  /// setting collects nothing: turning it on later must not start uploads nobody agreed to.
  @MainActor static func movedContextPolicy(
    _ source: Topic, confirm: @MainActor () async -> Bool
  ) async -> ContextPolicy {
    var policy = source.contextPolicy ?? ContextPolicy()
    if policy.enabled { policy.enabled = GlobalContext.collected == nil ? false : await confirm() }
    return policy
  }
  @MainActor private static func confirmMovedContext(_ source: Topic) -> Bool {
    ask(
      L("common.uploadBrowserContextCloud"),
      LF("cloud.folderDialogs.folderAttachesBrowserContext", source.name) + " "
        + L(
          "common.eachChromeScreenshotUploads"
        ), buttons: [L("common.turnOn"), L("cloud.folderDialogs.dontUpload")]) == 0
  }
  @MainActor private static var dismissed = Set<UUID>()
  /// Cloud folders without a local directory; none while a move runs, its new cloud folder may not be in a plan yet.
  @MainActor static func unmappedFolders(_ folders: CloudFolders = .shared, transfers: FolderTransfers = .shared)
    -> [Topic]
  {
    working.isEmpty && !transfers.busy ? withoutDirectory(folders, transfers: transfers) : []
  }
  /// The same also while a move runs: for folders the user has already been asked about.
  @MainActor private static func withoutDirectory(_ folders: CloudFolders, transfers: FolderTransfers) -> [Topic] {
    let moving = transfers.targets(folders)
    // Folders waiting for reconnecting are not asked for a new directory.
    let repairing = Set(folders.repairCandidates.compactMap(\.formerCloudFolderID))
    // Folders detached on this Mac stay without a directory.
    return folders.topics.filter {
      $0.folder.isEmpty && $0.cloudFolderID != nil && !repairing.contains($0.cloudFolderID!)
        && !moving.contains($0.cloudFolderID!) && !folders.isDetached($0)
    }
  }
  /// A deferred directory choice is not offered again during this app run.
  @MainActor static func dismissMapping(_ topics: [Topic]) { dismissed.formUnion(topics.compactMap(\.cloudFolderID)) }
  /// The offer to upload local folders applies once per pairing.
  static func transferOfferKey(_ c: CloudConnection, owner: UUID) -> String {
    "folder-transfer-offer:" + sessionFingerprint(Data((c.endpoint + owner.uuidString + c.id.uuidString).utf8))
  }
  /// Default parent folder for the cloud; when set, new folders get a subfolder without asking.
  static var cloudRoot: URL? {
    get { UserDefaults.standard.string(forKey: "cloudFolderRoot").map { URL(fileURLWithPath: $0, isDirectory: true) } }
    set {
      if let newValue {
        UserDefaults.standard.set(newValue.path, forKey: "cloudFolderRoot")
      } else {
        UserDefaults.standard.removeObject(forKey: "cloudFolderRoot")
      }
    }
  }
  @MainActor private static var deferredHeld = Set<String>()
  @MainActor private static var deferredDeletes = Set<String>()
  /// Sessions deleted from disk: one prompt per folder and batch; Esc/Later asks again on the next launch.
  @MainActor static func confirmDeletes(folders: CloudFolders = .shared) async {
    var changed = false
    for (topic, records) in folders.deletePrompts {
      let batch = batchKey(records)
      func isCurrent() -> Bool {
        folders.deletePrompts.contains { $0.0.id == topic.id && batchKey($0.1) == batch }
      }
      guard !deferredDeletes.contains(batch), isCurrent() else { continue }
      let (response, suppress) = await showModal { askDeletes(topic, records) }
      // Another batch than the one in the question is asked about next time.
      guard isCurrent() else { continue }
      switch response {
      case .alertFirstButtonReturn:
        folders.resolveDeletePrompt(topic, trash: true, suppress: suppress)
        changed = true
      case .alertSecondButtonReturn:
        folders.resolveDeletePrompt(topic, trash: false, suppress: suppress)
        changed = true
      default:
        deferredDeletes.insert(batch)
        if suppress { try? folders.setConfirmLocalDeletes(topic, false) }
      }
    }
    if changed { await folders.refresh(CloudLibrary.shared.connection) }
  }
  private static func batchKey(_ records: [SessionRecord]) -> String {
    records.map(\.id).sorted().joined(separator: ",")
  }
  @MainActor private static func askDeletes(_ topic: Topic, _ records: [SessionRecord]) -> (
    NSApplication.ModalResponse, suppress: Bool
  ) {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    if records.count == 1 {
      alert.messageText = LF(
        "cloud.folderDialogs.sessionDeletedDiskMove", records[0].title)
    } else {
      alert.messageText = LF("cloud.folderDialogs.sessionsDeletedDiskFolder", topic.displayName, records.count)
      alert.informativeText =
        records.prefix(5).map { "• " + $0.title }.joined(separator: "\n") + (records.count > 5 ? "\n…" : "") + "\n\n"
        + L("cloud.folderDialogs.moveThemWebTrash")
    }
    alert.addButton(withTitle: L("cloud.folderDialogs.moveTrash"))
    alert.addButton(withTitle: L("cloud.folderDialogs.restoreDisk"))
    let later = alert.addButton(withTitle: L("common.later"))
    later.keyEquivalent = "\u{1b}"
    alert.showsSuppressionButton = true
    alert.suppressionButton?.title = L("cloud.folderDialogs.dontAskAgain")
    alert.window.level = .modalPanel
    let response = alert.runModal()
    return (response, alert.suppressionButton?.state == .on)
  }
  /// A held bulk deletion asks right away; "Later" applies to this batch until the app quits.
  @MainActor static func resolveHeld(folders: CloudFolders = .shared, manual: Bool = false) async {
    var changed = false
    for (topic, count) in folders.heldFolders {
      let batch = folders.heldBatch(topic)
      if batch.isEmpty || (!manual && deferredHeld.contains(batch)) { continue }
      let choice = await showModal {
        NSApp.activate(ignoringOtherApps: true)
        return ask(
          LF("cloud.folderDialogs.sessionsDisappearedFolderMove", topic.displayName, count),
          buttons: [
            L("cloud.folderDialogs.moveTrash"), L("cloud.folderDialogs.downloadSessionsAgain"), L("common.later"),
          ], onTop: true)
      }
      // Another batch than the one in the question is asked about next time.
      guard folders.heldBatch(topic) == batch, folders.heldFolders.contains(where: { $0.0.id == topic.id }) else {
        continue
      }
      switch choice {
      case 0:
        folders.resolveHeld(topic, trash: true)
        changed = true
      case 1:
        folders.resolveHeld(topic, trash: false)
        changed = true
      default: deferredHeld.insert(batch)
      }
    }
    if changed { await folders.refresh(CloudLibrary.shared.connection) }
  }
  /// After signing in, offers reconnecting earlier cloud folders of this account.
  @MainActor static func offerRepair(folders: CloudFolders = .shared) async {
    guard let c = CloudLibrary.shared.connection, let owner = c.ownerID else { return }
    let key = "repair-declined:" + sessionFingerprint(Data((c.endpoint + owner.uuidString).utf8))
    let declined = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    // A reconnection already under way continues without asking again.
    let candidates = folders.repairCandidates.filter {
      !declined.contains($0.id) && FolderTransfers.shared.target(of: $0, folders: folders) == nil
    }
    guard !candidates.isEmpty else { return }
    let answer = await showModal {
      FolderListDialog().run(
        title: L("cloud.folderDialogs.reconnectFoldersCloud"),
        message: L("cloud.folderDialogs.localFoldersUsedBelong"),
        folders: candidates, checkboxes: true, buttons: [L("cloud.folderDialogs.reconnect"), L("common.notNow")])
    }
    guard CloudLibrary.shared.connection?.id == c.id else { return }
    let accepted = answer.choice == 0
    var rejected = declined
    for (topic, checked) in zip(candidates, answer.checked) {
      guard accepted, checked else {
        rejected.insert(topic.id)
        continue
      }
      // Reconnected, changed or gone meanwhile; what still waits is offered next time.
      guard folders.repairCandidates.contains(topic),
        FolderTransfers.shared.target(of: topic, folders: folders) == nil
      else { continue }
      do {
        _ = try await untilRetry(topic, folders: folders) {
          try await folders.repair(topic) { problems in await showModal { confirmLeftOut(topic, problems) } }
        }
      } catch is CancellationError {
        rejected.insert(topic.id)
      } catch { await showModal { showError(error.localizedDescription) } }
    }
    UserDefaults.standard.set(Array(rejected), forKey: key)
  }
  /// Folder deleted on the web: keep as local, or move to the macOS Trash.
  @MainActor static func resolveDeleted(folders: CloudFolders = .shared) async {
    for record in folders.deletedRemotely { await showModal { resolveDeleted(record, folders: folders) } }
  }
  @MainActor private static func resolveDeleted(_ record: CloudFolderRecord, folders: CloudFolders) {
    // Restored on the web while an earlier dialog was open.
    guard folders.deletedRemotely.contains(where: { $0.id == record.id }) else { return }
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = LF(
      "cloud.folderDialogs.folderDeletedCloudKeep", record.topic.displayName)
    alert.informativeText =
      record.folder
      + (folders.hasUnknownFiles(record.folder)
        ? "\n\n"
          + L(
            "common.folderContainsOtherFiles"
          ) : "")
    alert.addButton(withTitle: L("cloud.folderDialogs.keepLocal"))
    alert.addButton(withTitle: L("common.delete"))
    alert.addButton(withTitle: L("common.later"))
    // Restoring on the web during the prompt closes the dialog.
    let observer = NotificationCenter.default.addObserver(forName: .cloudFoldersChanged, object: nil, queue: .main) {
      _ in
      MainActor.assumeIsolated {
        if !folders.deletedRemotely.contains(where: { $0.id == record.id }), NSApp.modalWindow === alert.window {
          NSApp.abortModal()
        }
      }
    }
    let response = alert.runModal()
    NotificationCenter.default.removeObserver(observer)
    guard folders.deletedRemotely.contains(where: { $0.id == record.id }) else { return }
    do {
      switch response {
      case .alertFirstButtonReturn: rememberMoved(try folders.keepDeleted(record.id))
      case .alertSecondButtonReturn: try folders.discardDeleted(record.id)
      default: break
      }
    } catch { showError(error.localizedDescription) }
  }
  /// Cloud folders without a local directory get one right after connecting.
  @MainActor static func mapUnmapped(folders: CloudFolders = .shared, transfers: FolderTransfers = .shared) async {
    let unmapped = unmappedFolders(folders, transfers: transfers)
    guard !unmapped.isEmpty else { return }
    // Parent folder set: subfolders without asking; if the directory is missing, it asks as before.
    if let root = cloudRoot, fm.fileExists(atPath: root.path) {
      // An older parent folder inside another folder is cleared and the app asks as before.
      if (try? Topics.validateParent(root, among: folders.allTopics.filter { !$0.folder.isEmpty } + Topics.local))
        == nil
      {
        cloudRoot = nil
      } else {
        do {
          try assign(unmapped, root: root, folders: folders)
          NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
          await folders.refresh(CloudLibrary.shared.connection)
          return
        } catch { await showModal { showError(error.localizedDescription) } }
      }
    }
    guard unmapped.contains(where: { !dismissed.contains($0.cloudFolderID!) }) else { return }
    let answer = await showModal {
      FolderListDialog().run(
        title: L("common.cloudFoldersNeedLocal"), message: L("common.eachCloudFolderStored"),
        folders: unmapped, checkboxes: false,
        buttons: [L("common.oneParentFolderEllipsis"), L("common.eachSeparatelyEllipsis"), L("common.later")])
    }
    // Of the folders in the question, those that still have no directory and that no move is heading to.
    let asked = Set(unmapped.map(\.id))
    func remaining() -> [Topic] {
      withoutDirectory(folders, transfers: transfers).filter { asked.contains($0.id) }
    }
    var mapped = false
    switch answer.choice {
    case 0 where !remaining().isEmpty:
      guard
        let root = await showModal({ chooseLibraryDirectory(message: L("cloud.subfoldersNamedAfterCloud")) })
      else { break }
      do {
        try assign(remaining(), root: root, folders: folders)
        mapped = true
        cloudRoot = root
      } catch { await showModal { showError(error.localizedDescription) } }
    case 1:
      for id in unmapped.map(\.id) {
        guard let topic = remaining().first(where: { $0.id == id }),
          let url = await showModal({
            chooseLibraryDirectory(message: LF("common.chooseLocalDirectoryCloud", topic.displayName))
          }), remaining().contains(where: { $0.id == id })
        else { continue }
        do {
          try folders.setFolder(topic, path: url.path)
          mapped = true
        } catch { await showModal { showError(error.localizedDescription) } }
      }
    default: break
    }
    // A cancelled choice is not offered again during this app run; a folder that appeared meanwhile is.
    dismissMapping(remaining())
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    if mapped { await folders.refresh(CloudLibrary.shared.connection) }
  }
  /// Subfolders by name; collisions get a number suffix.
  static func assign(_ topics: [Topic], root: URL, folders: CloudFolders, transfers: FolderTransfers = .shared) throws {
    // setFolder refuses it too, but here that would look like a taken directory.
    guard transfers.targets(folders).isDisjoint(with: topics.compactMap(\.cloudFolderID)) else {
      throw CloudFailure(L("cloud.transfers.folderMoveRunning"))
    }
    // The parent folder must not lie inside another folder, otherwise every subfolder would be nested.
    try Topics.validateParent(
      root, among: folders.allTopics.filter { !topics.map(\.id).contains($0.id) } + Topics.local)
    for topic in topics {
      let base = folderName(topic.name)
      var index = 1
      while true {
        let candidate = root.appendingPathComponent(index == 1 ? base : base + " \(index)", isDirectory: true)
        var directory: ObjCBool = false
        // An existing non-empty directory is not taken over, so downloads do not mix in foreign files.
        let exists = fm.fileExists(atPath: candidate.path, isDirectory: &directory)
        let blocked =
          exists
          && (!directory.boolValue
            || ((try? fm.contentsOfDirectory(atPath: candidate.path)) ?? []).contains { !$0.hasPrefix(".") })
        if !blocked, (try? folders.setFolder(topic, path: candidate.path, namedAfter: topic.name)) != nil { break }
        index += 1
        guard index <= 100 else {
          throw CloudFailure(LF("cloud.folderDialogs.notFindFreeDirectory", topic.displayName))
        }
      }
    }
  }
  @MainActor private static var deferredMissing = Set<String>()
  /// Folders whose local directory vanished: cloud ones after sync, local ones by earlier sessions.
  static func missingFolders(_ folders: CloudFolders = .shared) -> [Topic] {
    folders.missingRoots + Topics.local.filter(Topics.missingLocal)
  }
  /// Before saving a screenshot: a missing directory is not created silently.
  static func isMissing(_ topic: Topic, folders: CloudFolders = .shared) -> Bool {
    topic.cloudFolderID != nil ? folders.missingRoots.contains { $0.id == topic.id } : Topics.missingLocal(topic)
  }
  /// Prompt for folders with a vanished directory; Later applies until the next launch (the menu asks again).
  @MainActor static func resolveMissing(folders: CloudFolders = .shared, manual: Bool = false) async {
    var changed = false
    // It asks on its own only for cloud folders; local ones wait for the menu or the next screenshot.
    for topic in missingFolders(folders)
    where manual || (topic.cloudFolderID != nil && !deferredMissing.contains(topic.id)) {
      guard let current = missingFolders(folders).first(where: { $0.id == topic.id }) else { continue }
      if await showModal({ askMissing(current, folders: folders) }) != nil {
        changed = true
      } else {
        deferredMissing.insert(topic.id)
      }
    }
    if changed { await folders.refresh(CloudLibrary.shared.connection) }
  }
  static func missingAlert(_ topic: Topic, capture: Bool) -> NSAlert {
    let cloud = topic.cloudFolderID != nil
    return makeAlert(
      LF("common.localDirectoryFolderMissing", topic.displayName),
      (cloud
        ? L(
          "cloud.folderDialogs.sessionsCloudNothingDeleted"
        ) : L("cloud.folderDialogs.directoryDeletedMovedCreate")) + "\n\n"
        + (topic.folder as NSString).abbreviatingWithTildeInPath,
      buttons: [
        cloud ? L("cloud.folderDialogs.downloadAgain") : L("cloud.folderDialogs.createAgain"),
        L("cloud.folderDialogs.chooseAnotherDirectoryEllipsis"),
      ]
        + (cloud ? [L("cloud.folderDialogs.disconnectMac")] : []) + [capture ? L("common.cancel") : L("common.later")],
      escape: true,
      onTop: true)
  }
  /// One prompt: cloud Download Again / Choose Another Directory… / Disconnect on This Mac, local Create Again / Choose Another Directory…
  /// Returns the current folder after resolving, nil = Later or Cancel.
  @MainActor static func askMissing(_ topic: Topic, folders: CloudFolders = .shared, capture: Bool = false) -> Topic? {
    NSApp.activate(ignoringOtherApps: true)
    let cloud = topic.cloudFolderID != nil
    let alert = missingAlert(topic, capture: capture)
    let response = alert.runModal()
    /// The folder as it is now; the directory may have come back or changed while a dialog was open.
    func current() -> Topic? { (Topics.all + folders.allTopics).first { $0.id == topic.id } }
    func resolved() -> Bool { current().map { !isMissing($0, folders: folders) || $0.folder != topic.folder } ?? true }
    let choice = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    // The last button is Later or Cancel.
    guard alert.buttons.dropLast().indices.contains(choice) else { return nil }
    if resolved() { return current() }
    do {
      switch response {
      case .alertFirstButtonReturn:
        if cloud {
          try folders.redownload(topic)
        } else {
          try Topics.ensureVolume(topic.folder)
          try fm.createDirectory(at: topic.destination, withIntermediateDirectories: true)
        }
      case .alertSecondButtonReturn:
        guard
          let url = chooseLibraryDirectory(
            message: LF("cloud.folderDialogs.chooseLocalDirectoryFolder", topic.displayName),
            start: topic.destination.deletingLastPathComponent())
        else { return nil }
        if resolved() { return current() }
        if cloud { try folders.relocate(topic, path: url.path) } else { try Topics.relocateLocal(topic, to: url) }
      case .alertThirdButtonReturn where cloud: try folders.detach(topic)
      default: return nil
      }
    } catch {
      showError(error.localizedDescription)
      return nil
    }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    return current() ?? topic
  }
  /// Content of the "Stop syncing on this Mac" confirmation; buttons in dialog order.
  struct StopSyncPrompt {
    let title: String
    let info: String
    let buttons: [String]
    let deleteOption: String?
    let warning: Bool
    // Index of the "Send changes first" button, if the dialog has it.
    var sendFirst: Int? { buttons.count == 3 ? 1 : nil }
  }
  static func stopSyncPrompt(_ topic: Topic, pending: Int, online: Bool) -> StopSyncPrompt {
    let team = topic.cloudTeam == true
    var info = [
      team
        ? L(
          "cloud.folderDialogs.detachedCopyStaysMac"
        )
        : L(
          "cloud.folderDialogs.localFilesStayFolder"
        )
    ]
    if pending > 0 {
      info.append(
        LF("cloud.folderDialogs.unsentChangesStayOnMac", pending))
    }
    if !online { info.append(L("cloud.folderDialogs.macOfflineOnlyFolder")) }
    // Delete from the cloud only for a personal folder and only online; off by default.
    return StopSyncPrompt(
      title: team
        ? LF("cloud.folderDialogs.stopSyncingTeamFolder", topic.displayName)
        : LF("cloud.folderDialogs.stopSyncingFolderMac", topic.displayName),
      info: info.joined(separator: "\n\n"),
      buttons: [L("cloud.folderDialogs.stopSyncing")]
        + (pending > 0 && online ? [L("cloud.folderDialogs.sendChangesFirst")] : []) + [
          L("common.cancel")
        ],
      deleteOption: !team && online ? L("cloud.folderDialogs.deleteCloud30Days") : nil, warning: pending > 0)
  }
  static func stopSyncAlert(_ topic: Topic, pending: Int, online: Bool) -> NSAlert {
    let prompt = stopSyncPrompt(topic, pending: pending, online: online)
    let alert = NSAlert()
    alert.alertStyle = prompt.warning ? .warning : .informational
    alert.icon = NSImage(systemSymbolName: "icloud.slash", accessibilityDescription: nil)?.withSymbolConfiguration(
      NSImage.SymbolConfiguration(pointSize: 48, weight: .regular).applying(
        .init(hierarchicalColor: prompt.warning ? .systemOrange : AppPalette.accent)))
    alert.messageText = prompt.title
    alert.informativeText = prompt.info
    for title in prompt.buttons { alert.addButton(withTitle: title) }
    alert.buttons.last?.keyEquivalent = "\u{1b}"
    if let option = prompt.deleteOption {
      alert.showsSuppressionButton = true
      alert.suppressionButton?.title = option
      alert.suppressionButton?.state = .off
    }
    alert.window.level = .modalPanel
    return alert
  }
  /// Stops syncing a cloud folder on this Mac; returns the local folder, nil = cancelled.
  /// `ask` returns the button index and the state of the delete-from-cloud option (tests without windows).
  @MainActor static func stopSync(
    _ topic: Topic, folders: CloudFolders = .shared, library: CloudLibrary = .shared,
    transfers: FolderTransfers = .shared, ask: ((StopSyncPrompt) -> (Int, Bool))? = nil
  ) async -> Topic? {
    guard let id = topic.cloudFolderID else { return nil }
    let online =
      library.connection?.ownerID != nil && !library.needsRepair && library.connection?.endpoint == topic.cloudOrigin
    var trash = false
    while true {
      let sessions = folders.sessionIDs(topic)
      let pending =
        library.folderQueue(folder: id, sessions: sessions).count + library.folderRemovals(sessions: sessions).count
      let prompt = stopSyncPrompt(topic, pending: pending, online: online)
      let (choice, checked): (Int, Bool)
      if let ask {
        (choice, checked) = ask(prompt)
      } else {
        NSApp.activate(ignoringOtherApps: true)
        let alert = stopSyncAlert(topic, pending: pending, online: online)
        choice = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        checked = alert.suppressionButton?.state == .on
      }
      if choice == prompt.sendFirst {
        // Send first: the queue and download run and the dialog shows again with the current count.
        await library.sync()
        await folders.refresh(library.connection)
        continue
      }
      guard choice == 0 else { return nil }
      trash = checked && prompt.deleteOption != nil
      break
    }
    // A running upload, download or folder move finishes first.
    for _ in 0..<300 where library.syncing || folders.syncing || transfers.busy {
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    guard !library.syncing, !folders.syncing, !transfers.busy else {
      showError(L("cloud.folderDialogs.syncProgressTryAgain"))
      return nil
    }
    // From here on without waiting: the queue no longer changes underneath.
    let sessions = folders.sessionIDs(topic)
    let items = library.folderQueue(folder: id, sessions: sessions)
    let removals = library.folderRemovals(sessions: sessions)
    let local: Topic?
    do { local = try folders.stopSync(topic) } catch {
      showError(error.localizedDescription)
      return nil
    }
    transfers.dropPlans(target: id)
    // Unsent changes stay on the Mac: a text edit in the local file, new screenshots as a separate session.
    var failed: [String] = []
    for item in items {
      if item.kind == .edit, let fields = library.editFields(item), let local,
        folders.keepLocalEdit(item.sessionID, fields, base: try? Topics.checkedDestination(local.folder))
      {
        try? library.discardParked(item, permanently: true)
        continue
      }
      // A failed save is parked (Parked…); the queue does not send it.
      guard let local, !local.folder.isEmpty,
        (try? library.saveParkedLocally(item, to: local.destination, onlyAdded: item.kind == .addition)) != nil
      else {
        failed.append(item.title)
        try? library.parkStopped(item)
        continue
      }
    }
    library.dropRemovals(removals)
    if !failed.isEmpty {
      showError(
        LF(
          "cloud.folderDialogs.unsentChangesSetAside",
          failed.joined(separator: ", ")))
    }
    if trash, let local {
      do { try await folders.trashStopped(local) } catch {
        showError(
          L("cloud.folderDialogs.cloudDeleteFailed") + " "
            + error.localizedDescription)
      }
    }
    return local ?? Topics.all.first
  }
  /// Turns sync back on for the local copy of an earlier cloud folder; sessions are matched by ID.
  /// `confirm` replaces the first question (tests without windows).
  @MainActor static func resumeSync(
    _ local: Topic, folders: CloudFolders = .shared, library: CloudLibrary = .shared,
    transfers: FolderTransfers = .shared, confirm: (() -> Bool)? = nil
  ) async -> Bool {
    guard folders.isStopped(local) else {
      if local.detachedCopy == true { showError(L("cloud.folderDialogs.teamFolderNoLonger")) }
      return false
    }
    let confirmed =
      confirm?()
      ?? (ask(
        local.detachedCopy == true
          ? LF("cloud.folderDialogs.syncFolderTeamAgain", local.name, local.formerCloudOwnerName ?? L("common.team"))
          : LF("cloud.folderDialogs.syncFolderCloudAgain", local.name),
        L("cloud.folderDialogs.sessionsNotCloudUploaded"), buttons: [L("common.sync"), L("common.cancel")],
        escape: true) == 0)
    guard confirmed, begin([local.id]) else { return false }
    defer { end([local.id]) }
    do {
      try folders.resumeStopped(local)
      _ = try await untilRetry(local, folders: folders, transfers: transfers) {
        try await folders.repair(
          local, library: library, transfers: transfers,
          ask: { problems in await showModal { confirmLeftOut(local, problems) } })
      }
    } catch {
      folders.restopStopped(local)
      if error is CancellationError { return false }
      showError(error.localizedDescription)
      return false
    }
    return true
  }
  /// Cloud folder without a local directory: saving stops until a directory is chosen.
  @MainActor static func askUnmapped(_ topic: Topic, folders: CloudFolders = .shared) -> Topic? {
    NSApp.activate(ignoringOtherApps: true)
    let choice = ask(
      LF("cloud.folderDialogs.folderNoLocalDirectory", topic.displayName),
      L("cloud.folderDialogs.chooseFolderMacFirst"), buttons: [L("cloud.chooseFolderEllipsis"), L("common.cancel")])
    guard choice == 0 else { return nil }
    guard let url = chooseLibraryDirectory(message: LF("common.chooseLocalDirectoryCloud", topic.displayName))
    else { return nil }
    do { try folders.setFolder(topic, path: url.path) } catch {
      showError(error.localizedDescription)
      return nil
    }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    return Topics.all.first { $0.id == topic.id } ?? folders.allTopics.first { $0.id == topic.id }
  }
  /// Parked and orphaned items of the cloud queue: Try Again, Save Locally, Discard.
  @MainActor static func resolveParked(library: CloudLibrary = .shared) {
    for item in library.parkedItems {
      NSApp.activate(ignoringOtherApps: true)
      let title =
        item.stranded
        ? LF("cloud.folderDialogs.sessionWaitingQueueAnother", item.title)
        : item.kind == .removal
          ? LF("cloud.folderDialogs.pageContextNotRemoved", item.title)
          : LF("cloud.folderDialogs.sessionNotUploadedCloud", item.title)
      var info: [String] = []
      switch item.kind {
      case .upload: info.append(L("cloud.folderDialogs.newSessionScreenshots"))
      case .addition: info.append(L("cloud.folderDialogs.additionalScreenshotsExistingSession"))
      case .edit: info.append(L("cloud.folderDialogs.textEditSession"))
      case .removal: info.append(L("cloud.folderDialogs.removalPageContextHar"))
      }
      if let reason = item.reason { info.append(reason) }
      if item.stranded { info.append(L("cloud.folderDialogs.uploadOnceSameAccount")) }
      var buttons: [String] = []
      var actions: [String] = []
      if item.retryable {
        buttons.append(L("cloud.folderDialogs.tryAgain"))
        actions.append("retry")
      }
      if item.kind != .removal {
        buttons.append(L("cloud.folderDialogs.saveLocallyEllipsis"))
        actions.append("save")
      }
      buttons += [L("cloud.folderDialogs.discardEllipsis"), L("common.later")]
      actions += ["discard", "later"]
      let choice = ask(title, info.joined(separator: "\n\n"), buttons: buttons, escape: true, onTop: true)
      guard actions.indices.contains(choice), actions[choice] != "later" else { break }
      do {
        switch actions[choice] {
        case "retry":
          try library.retryParked(item)
          Task { @MainActor in await library.sync() }
        case "save":
          guard
            let url = chooseDirectory(
              prompt: L("cloud.folderDialogs.saveHere"),
              message: L("cloud.folderDialogs.chooseLocalFolderSession"),
              start: Topics.local.first(where: \.savesLocally)?.destination)
          else { continue }
          NSWorkspace.shared.activateFileViewerSelecting([try library.saveParkedLocally(item, to: url)])
        default:
          let confirm = NSAlert()
          confirm.messageText =
            item.kind == .removal
            ? LF("cloud.folderDialogs.discardContextRemovalSession", item.title)
            : LF("cloud.folderDialogs.discardSession", item.title)
          confirm.informativeText =
            item.kind == .removal
            ? L("cloud.folderDialogs.attachmentsNotRemovedStay")
            : L("cloud.folderDialogs.itemMovedMacosTrash")
          confirm.addButton(withTitle: L("common.discard")).hasDestructiveAction = true
          confirm.addButton(withTitle: L("common.cancel"))
          if confirm.runModal() == .alertFirstButtonReturn {
            try library.discardParked(item, permanently: item.kind == .removal)
          }
        }
      } catch { showError(error.localizedDescription) }
    }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
  }
  static func folderName(_ name: String) -> String {
    let forbidden = CharacterSet(charactersIn: "/:\\").union(.controlCharacters)
    let clean = String(String.UnicodeScalarView(name.unicodeScalars.map { forbidden.contains($0) ? "_" : $0 }))
      .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
    return clean.isEmpty ? "Cloud" : String(clean.prefix(100))
  }
}
