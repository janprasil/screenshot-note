import AppKit

/// Link from the web "Capture into session": `<scheme>://capture?session=<uuid>` opens the saved session's window to add to it.
/// Any page can trigger the link: it does not save, upload or switch accounts; it only opens the window as if the user picked the session.
enum CaptureLink {
  /// Scheme by build environment (Info.plist); staging and local builds have their own.
  static var scheme: String? {
    let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
    return (types?.first?["CFBundleURLSchemes"] as? [String])?.first?.lowercased()
  }

  /// Session ID from the link; anything else (another scheme, another path, extra parameters) is nil.
  static func session(from url: URL, scheme: String?) -> UUID? {
    guard let scheme, url.scheme?.lowercased() == scheme, url.host?.lowercased() == "capture",
      url.path.isEmpty || url.path == "/",
      url.user == nil, url.password == nil, url.fragment == nil,
      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, items.count == 1,
      items[0].name == "session", let value = items[0].value, value.count == 36
    else { return nil }
    return UUID(uuidString: value)
  }

  /// `pending`: the link that launched the app; AppKit can deliver it before startup finishes (cloud, draft recovery).
  /// Read and changed only on the main thread (the app delegate and its dispatch to main).
  nonisolated(unsafe) static var ready = false
  nonisolated(unsafe) static var pending: String?
  /// Sessions whose folder is being looked up on the server; a second click on the same link does not wait for another request.
  nonisolated(unsafe) static var lookups = Set<String>()
}

extension AppDelegate {
  func application(_ application: NSApplication, open urls: [URL]) {
    // Several links at once (double click) open only the first valid one.
    guard let id = urls.lazy.compactMap({ CaptureLink.session(from: $0, scheme: CaptureLink.scheme) }).first else {
      return
    }
    // Waits until startup ends; applicationDidFinishLaunching opens it.
    guard CaptureLink.ready else {
      CaptureLink.pending = id.uuidString.lowercased()
      return
    }
    openLinkedSession(id.uuidString.lowercased())
  }

  /// Called at the end of applicationDidFinishLaunching: from now on links open right away, and the pending one opens.
  func captureLinksReady() {
    CaptureLink.ready = true
    guard let id = CaptureLink.pending else { return }
    CaptureLink.pending = nil
    DispatchQueue.main.async { [weak self] in self?.openLinkedSession(id) }
  }

  /// Saved session with this ID in a cloud folder that can be saved to without a dialog. The link comes from the web, so
  /// a local copy (e.g. after sync was turned off) is not a target; cloud folders are not converted while reading either.
  private func linkedSession(_ id: String) -> (topic: Topic, session: PreviousSession)? {
    let topics = Topics.all.filter {
      $0.cloudFolderID != nil && $0.savesLocally && !Topics.hasNoLocalDirectory($0) && !FolderDialogs.isMissing($0)
    }
    // Index first: only the folder holding the session is read (and converted to the new format if needed), not all of them.
    let file = SessionIndex.shared.all.first { $0.id.lowercased() == id }.map {
      URL(fileURLWithPath: $0.file).standardizedFileURL.path
    }
    let likely =
      file.map { path in
        topics.filter { path.hasPrefix(URL(fileURLWithPath: $0.folder).standardizedFileURL.path + "/") }
      } ?? []
    // The index may point to an old folder (moved in Finder); then the others are searched too.
    for topic in likely + topics.filter({ topic in !likely.contains { $0.id == topic.id } }) {
      if let found = ((try? previousSessions(for: topic)) ?? []).first(where: { $0.target.session?.lowercased() == id })
      {
        return (topic, found)
      }
    }
    return nil
  }

  /// lookedUp: the session's folder was already looked up on the server (sync or temporary copy); a session not found then only reports an error.
  func openLinkedSession(_ id: String, attempt: Int = 0, lookedUp: Bool = false) {
    // While capturing (also before a delayed screenshot) nothing is shown; a window or prompt would end up in the screenshot. Try again later.
    // Likewise wait for a modal dialog to close (e.g. a cloud delete confirmation); a second dialog would pop up over it.
    if isBusy || !dialogsAllowed {
      // After five minutes the attempt is dropped silently; a message would take focus from the capture or dialog in progress.
      if attempt < 300 {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
          self?.openLinkedSession(id, attempt: attempt + 1, lookedUp: lookedUp)
        }
      }
      return
    }
    NSApp.activate(ignoringOtherApps: true)
    // An open window of that session is just shown; another session's unfinished window is not changed.
    if let composer {
      if composer.draft.previous?.session?.lowercased() == id {
        composer.reveal()
      } else {
        showError(L("app.link.saveCloseOpenNote"))
      }
      return
    }
    guard let found = linkedSession(id) else {
      if lookedUp { showError(Self.linkMissing) } else { openUnsyncedSession(id) }
      return
    }
    // In a team folder only the author or an admin may add to another member's session.
    if found.topic.cloudFolderID != nil,
      !(UUID(uuidString: id).map { CloudFolders.shared.mayChange($0, topic: found.topic) } ?? false)
    {
      showError(L("app.link.cantAddScreenshotsSession"))
      return
    }
    guard !parkedDraftBlocksLink() else { return }
    let root = fm.temporaryDirectory.appendingPathComponent("ScreenshotNote-" + UUID().uuidString)
    do {
      try fm.createDirectory(at: root, withIntermediateDirectories: true)
      let draft = try workingDraft(from: found.session, topic: found.topic, root: root)
      session = root
      present(draft, root: root)
      composer?.reveal()
    } catch {
      try? fm.removeItem(at: root)
      session = nil
      showError(error.localizedDescription)
    }
  }

  static var linkMissing: String {
    L("app.link.sessionNotMacCheck")
  }

  /// An unfinished draft takes precedence; the link only reads it, never changes it or resolves its target (opening from the menu does that).
  /// An unreadable draft is not treated as empty: the link could let it be overwritten.
  func parkedDraftBlocksLink() -> Bool {
    let parked: Draft
    do { parked = try readDraft(draftRoot) } catch {
      showError(error.localizedDescription)
      return true
    }
    if !parked.images.isEmpty || !parked.comment.isEmpty || !(parked.title ?? "").isEmpty {
      showError(L("app.link.sessionProgressSaveDiscard"))
      return true
    }
    return false
  }

  /// Session from a link that is not on this Mac: looks up its folder on the server and offers to sync it, or opens only this session
  /// in a temporary folder (screenshots from the server, saving goes to the cloud via the queue, the folder is deleted when the window closes).
  func openUnsyncedSession(_ id: String) {
    guard let uuid = UUID(uuidString: id), CloudLibrary.shared.connection != nil else {
      showError(Self.linkMissing)
      return
    }
    guard !CaptureLink.lookups.contains(id) else { return }
    CaptureLink.lookups.insert(id)
    Task { @MainActor [weak self] in
      defer { CaptureLink.lookups.remove(id) }
      guard let self else { return }
      let folder: LinkedFolder
      do { folder = try await CloudFolders.shared.linkedFolder(of: uuid) } catch {
        showError(Self.linkMissing)
        return
      }
      // Capturing may have started or another window opened during the lookup; the prompt would pop up over it.
      // lookedUp:false: after the capture or dialog ends the offer shows again (lookups no longer holds the ID, the defer runs first).
      guard !isBusy, dialogsAllowed, composer == nil else {
        DispatchQueue.main.async { [weak self] in self?.openLinkedSession(id) }
        return
      }
      switch folder {
      case .unknown: showError(Self.linkMissing)
      case .synced(let topic):
        // The folder is downloading and the session has not arrived yet: only this folder is downloaded, then try again.
        if let folderID = topic.cloudFolderID { await syncLinkedFolder(id, folder: folderID) }
        openLinkedSession(id, lookedUp: true)
      case .stopped(_, let local, let title):
        NSApp.activate(ignoringOtherApps: true)
        let choice = ask(
          LF(
            "app.link.sessionFolderNotSynced",
            title.isEmpty ? L("common.untitled") : title, local.displayName),
          L(
            "app.link.turnSyncingSessionOpens"
          ), buttons: [L("app.link.syncAgainEllipsis"), L("common.cancel")], escape: true)
        guard choice == 0, await FolderDialogs.resumeSync(local) else { return }
        openLinkedSession(id, lookedUp: true)
      case .unmapped(let topic, let title):
        NSApp.activate(ignoringOtherApps: true)
        let choice = ask(
          LF(
            "app.link.sessionFolderWhichMac", title.isEmpty ? L("common.untitled") : title,
            topic.displayName),
          L(
            "app.link.syncingDownloadsFolderDirectory"
          ), buttons: [L("app.link.syncFolderEllipsis"), L("app.link.openOnlySession"), L("common.cancel")],
          escape: true)
        switch choice {
        case 0:
          guard let mapped = mapLinkedFolder(topic), let folderID = mapped.cloudFolderID else { return }
          await syncLinkedFolder(id, folder: folderID)
          openLinkedSession(id, lookedUp: true)
        case 1: await openTemporarySession(uuid, topic: topic)
        default: return
        }
      }
    }
  }

  /// Downloads the folder from a link. A running pass only remembers the request and returns right away; we wait for it to end
  /// (including the deferred pass for this folder), at most 40 s for each of three attempts.
  @MainActor func syncLinkedFolder(_ id: String, folder: UUID) async {
    let store = CloudFolders.shared
    for _ in 0..<3 {
      await store.refresh(CloudLibrary.shared.connection, folders: [folder])
      var waited = 0
      while store.syncing && waited < 80 {
        try? await Task.sleep(nanoseconds: 500_000_000)
        waited += 1
      }
      if linkedSession(id) != nil { return }
    }
  }

  /// Directory for a cloud folder: a subfolder in the configured parent folder, otherwise a picker. nil = cancelled or error.
  @MainActor func mapLinkedFolder(_ topic: Topic) -> Topic? {
    do {
      if let root = FolderDialogs.cloudRoot, fm.fileExists(atPath: root.path) {
        try FolderDialogs.assign([topic], root: root, folders: .shared)
      } else {
        guard
          let url = chooseLibraryDirectory(message: LF("common.chooseLocalDirectoryCloud", topic.displayName))
        else { return nil }
        try CloudFolders.shared.setFolder(topic, path: url.path)
      }
    } catch {
      showError(error.localizedDescription)
      return nil
    }
    NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
    return CloudFolders.shared.allTopics.first { $0.id == topic.id }
  }

  /// Only this session in a temporary folder; the window is the same as for a saved session (add screenshots, edit text).
  @MainActor func openTemporarySession(_ id: UUID, topic: Topic) async {
    let root = fm.temporaryDirectory.appendingPathComponent("ScreenshotNote-" + UUID().uuidString)
    do {
      try fm.createDirectory(at: root, withIntermediateDirectories: true)
      let draft = try await CloudFolders.shared.temporaryCopy(id, topic: topic, root: root)
      guard draft.remote?.mayChange == true else {
        try? fm.removeItem(at: root)
        showError(L("app.link.cantAddScreenshotsSession"))
        return
      }
      // A window or draft opened in the meantime takes precedence, as for a downloaded session.
      guard composer == nil, !isBusy else {
        try? fm.removeItem(at: root)
        showError(L("app.link.saveCloseOpenNote"))
        return
      }
      guard !parkedDraftBlocksLink() else {
        try? fm.removeItem(at: root)
        return
      }
      NSApp.activate(ignoringOtherApps: true)
      session = root
      present(draft, root: root)
      composer?.reveal()
    } catch {
      try? fm.removeItem(at: root)
      session = nil
      showError(error.localizedDescription)
    }
  }
}
