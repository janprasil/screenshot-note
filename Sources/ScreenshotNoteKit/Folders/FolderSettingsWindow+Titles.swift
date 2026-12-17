import AppKit

extension TopicSettings {
  /// Zapomene načtené AI limity; další zobrazení složky je načte znovu.
  func resetAITitleSettings() {
    aiTitleRequested.removeAll()
    aiTitleSettings.removeAll()
  }
  /// Dialog výchozího názvu; nil = zrušeno, .some(nil) = převzít nadřazenou hodnotu.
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
    // S cloudovým účtem se hodnota pošle na server při další synchronizaci.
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
      // Výsledek patří jen ke složce, která je pořád vybraná.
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
      // Výsledek patří složce, která požadavek spustila; jiná vybraná složka se jen překreslí.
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
  /// Načte AI nastavení složky; chyba kromě nepodporovaného serveru dovolí další pokus.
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
  /// Přepínač AI názvů: zapnout jen s tarifem, limitem knihovny a globálně dostupným AI; zapnutý jde vždy vypnout.
  static func aiTitleToggleEnabled(
    managed: Bool, pending: Bool, planned: Bool, on: Bool, setting: CloudFolders.AITitleSetting?
  ) -> Bool {
    let canEnable = planned && setting?.includedInPlan != false && setting?.available != false
    return managed && !pending && (canEnable || on)
  }
  /// Zbývající AI názvy knihovny; u týmu sdílené všemi členy, s datem obnovení.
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
    // Limit se obnovuje o půlnoci UTC, datum se proto ukazuje v UTC.
    let format = DateFormatter()
    format.locale = Locale(identifier: AppLanguage.current)
    format.timeZone = TimeZone(identifier: "UTC")
    format.dateStyle = .medium
    format.timeStyle = .none
    return left + " " + LF("folders.settings.titles.limitResets", format.string(from: reset))
  }
  /// Před zapnutím AI názvu: co se posílá, komu, že se zpracuje v EU a že jde vypnout; změna textu = nová verze `aiTitleNotice`.
  func confirmAITitle() -> Bool {
    ask(
      L("folders.settings.titles.suggestSessionTitlesAi"),
      L(
        "folders.settings.titles.eachNewSessionWithout"
      ), buttons: [L("common.turnOn"), L("common.cancel")]) == 0
  }
}
