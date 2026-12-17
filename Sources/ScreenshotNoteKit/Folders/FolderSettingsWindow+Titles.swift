import AppKit

extension TopicSettings {
  /// Forgets the loaded AI limits; the next time the folder is shown loads them again.
  func resetAITitleSettings() {
    aiTitleRequested.removeAll()
    aiTitleSettings.removeAll()
  }
  /// Default title dialog; nil = cancelled, .some(nil) = use the parent value.
  func promptDefaultTitle(_ message: String, current: String?, inherited: String) -> String?? {
    let alert = NSAlert()
    alert.messageText = message
    alert.informativeText = LF("folders.settings.titles.usedWhenSessionNo", inherited)
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
    field.stringValue = current ?? ""
    field.placeholderString = inherited
    alert.accessoryView = field
    alert.addButton(withTitle: L("common.save"))
    alert.addButton(withTitle: L("common.cancel"))
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    if value.isEmpty { return .some(nil) }
    guard validDefaultTitle(value) else {
      showError(L("folders.settings.titles.defaultTitle1100Characters"))
      return nil
    }
    return .some(value)
  }
  @objc func editGlobalDefaultTitle() {
    guard
      let chosen = promptDefaultTitle(
        L("folders.settings.titles.globalDefaultTitle"), current: DefaultTitle.global, inherited: builtInSessionTitle)
    else { return }
    DefaultTitle.global = chosen
    // With a cloud account the value is sent to the server at the next sync.
    MainActor.assumeIsolated { CloudFolders.shared.markDefaultTitlePending() }
    refreshCloud()
    updateContext()
    showStatus(L("folders.settings.titles.defaultTitleSaved"))
  }
  @objc func editTopicDefaultTitle() {
    let current = list.first { $0.id == editingID }
    guard
      let chosen = promptDefaultTitle(
        L("folders.settings.titles.folderDefaultTitle"), current: defaultTitleValue,
        inherited: DefaultTitle.global ?? builtInSessionTitle)
    else { return }
    guard let current, current.cloudFolderID != nil else {
      defaultTitleValue = chosen
      updateContext()
      showStatus(L("folders.settings.titles.defaultTitleSavedConfiguration"))
      return
    }
    defaultTitleButton.isEnabled = false
    Task { @MainActor in
      // The result belongs only to the folder that is still selected.
      do {
        try await CloudFolders.shared.setDefaultTitle(current, chosen)
        self.list = Topics.all
        if self.editingID == current.id {
          self.defaultTitleValue = chosen
          self.updateContext()
          self.showStatus(L("folders.settings.titles.defaultTitleSaved"))
        }
      } catch {
        if self.editingID == current.id { self.updateContext() }
        showError(error.localizedDescription)
      }
    }
  }
  @objc func toggleAITitle() {
    guard let topic = list.first(where: { $0.id == editingID }), topic.cloudFolderID != nil else { return }
    let enable = aiTitleToggle.state == .on
    if enable, !confirmAITitle() {
      aiTitleToggle.state = .off
      return
    }
    pendingAITitle = (topic.id, enable)
    updateContext()
    Task { @MainActor in
      defer {
        if pendingAITitle?.id == topic.id { pendingAITitle = nil }
        updateContext()
      }
      // The result belongs to the folder that started the request; another selected folder is only redrawn.
      do {
        let setting = try await CloudFolders.shared.aiTitle(topic, enable: enable)
        aiTitleSettings[topic.id] = setting
        aiTitleRequested.insert(topic.id)
        list = Topics.all
        guard editingID == topic.id else {
          updateContext()
          return
        }
        showStatus(
          setting.enabled
            ? L("folders.settings.titles.aiTitles") + " " + Self.aiTitleQuota(setting)
            : L("folders.settings.titles.aiTitlesOff")
        )
      } catch { if editingID == topic.id { showError(error.localizedDescription) } }
      updateContext()
    }
  }
  /// Loads the folder's AI settings; an error other than an unsupported server allows another attempt.
  func loadAITitle(_ topic: Topic) {
    Task { @MainActor in
      do {
        let read = try await CloudFolders.shared.aiTitle(topic)
        aiTitleSettings[topic.id] = read
        aiTitleRequested.insert(topic.id)
      } catch let failure as CloudFailure where failure.status == 404 { return } catch {
        aiTitleRequested.remove(topic.id)
        return
      }
      list = Topics.all
      updateContext()
    }
  }
  /// AI title toggle: turning on only with a plan, library limit and AI available globally; when on it can always be turned off.
  static func aiTitleToggleEnabled(
    managed: Bool, pending: Bool, planned: Bool, on: Bool, setting: CloudFolders.AITitleSetting?
  ) -> Bool {
    let canEnable = planned && setting?.includedInPlan != false && setting?.available != false
    return managed && !pending && (canEnable || on)
  }
  /// Remaining AI titles of the library; for a team shared by all members, with the reset date.
  static func aiTitleQuota(_ setting: CloudFolders.AITitleSetting) -> String {
    if setting.available == false { return L("common.aiSessionTitlesArent") }
    guard setting.includedInPlan else {
      return setting.plan
        ? L("folders.settings.titles.planDoesntIncludeAi") : L("folders.settings.aiTitlesNeedActive")
    }
    let left =
      setting.shared
      ? LF("folders.settings.titles.teamAiTitlesLeft", setting.left, setting.libraryLimit)
      : LF("folders.settings.titles.aiTitlesLeftMonth", setting.left, setting.libraryLimit)
    guard let reset = setting.resetDate else { return left }
    // The limit resets at midnight UTC, so the date is shown in UTC.
    let format = DateFormatter()
    format.locale = Locale(identifier: AppLanguage.current)
    format.timeZone = TimeZone(identifier: "UTC")
    format.dateStyle = .medium
    format.timeStyle = .none
    return left + " " + LF("folders.settings.titles.limitResets", format.string(from: reset))
  }
  /// Before turning on AI titles: what is sent, to whom, that it is processed in the EU and that it can be turned off; changing the text = new `aiTitleNotice` version.
  func confirmAITitle() -> Bool {
    ask(
      L("folders.settings.titles.suggestSessionTitlesAi"),
      L(
        "folders.settings.titles.eachNewSessionWithout"
      ), buttons: [L("common.turnOn"), L("common.cancel")]) == 0
  }
}
