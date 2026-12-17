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
    alert.informativeText = LF("Použije se, když relace nemá název. Nech prázdné pro „%@“.", inherited)
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
    field.stringValue = current ?? ""
    field.placeholderString = inherited
    alert.accessoryView = field
    alert.addButton(withTitle: L("Uložit"))
    alert.addButton(withTitle: L("Zrušit"))
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    if value.isEmpty { return .some(nil) }
    guard validDefaultTitle(value) else {
      showError(L("Výchozí název může mít 1–100 znaků na jednom řádku."))
      return nil
    }
    return .some(value)
  }
  @objc func editGlobalDefaultTitle() {
    guard
      let chosen = promptDefaultTitle(
        L("Globální výchozí název"), current: DefaultTitle.global, inherited: builtInSessionTitle)
    else { return }
    DefaultTitle.global = chosen
    // S cloudovým účtem se hodnota pošle na server při další synchronizaci.
    MainActor.assumeIsolated { CloudFolders.shared.markDefaultTitlePending() }
    refreshCloud()
    updateContext()
    showStatus(L("Výchozí název byl uložen."))
  }
  @objc func editTopicDefaultTitle() {
    let current = list.first { $0.id == editingID }
    guard
      let chosen = promptDefaultTitle(
        L("Výchozí název složky"), current: defaultTitleValue, inherited: DefaultTitle.global ?? builtInSessionTitle)
    else { return }
    guard let current, current.cloudFolderID != nil else {
      defaultTitleValue = chosen
      updateContext()
      showStatus(L("Výchozí název se uloží s konfigurací."))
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
          self.showStatus(L("Výchozí název byl uložen."))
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
          setting.enabled ? L("AI názvy jsou zapnuté.") + " " + Self.aiTitleQuota(setting) : L("AI názvy jsou vypnuté.")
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
    if setting.available == false { return L("AI názvy relací zatím nejsou dostupné.") }
    guard setting.includedInPlan else {
      return setting.plan
        ? L("Tarif AI názvy nezahrnuje.") : L("AI názvy potřebují aktivní cloudový tarif nebo zkušební období.")
    }
    let left =
      setting.shared
      ? LF("Týmu tento měsíc zbývá %ld z %ld AI názvů, sdílí je všichni členové.", setting.left, setting.libraryLimit)
      : LF("Tento měsíc zbývá %ld z %ld AI názvů.", setting.left, setting.libraryLimit)
    guard let reset = setting.resetDate else { return left }
    // Limit se obnovuje o půlnoci UTC, datum se proto ukazuje v UTC.
    let format = DateFormatter()
    format.locale = Locale(identifier: AppLanguage.current)
    format.timeZone = TimeZone(identifier: "UTC")
    format.dateStyle = .medium
    format.timeStyle = .none
    return left + " " + LF("Limit se obnoví %@.", format.string(from: reset))
  }
  /// Před zapnutím AI názvu: co se posílá, komu, že se zpracuje v EU a že jde vypnout; změna textu = nová verze `aiTitleNotice`.
  func confirmAITitle() -> Bool {
    ask(
      L("Navrhovat názvy relací pomocí AI?"),
      L(
        "U nové relace bez názvu pošleme komentář, popisky snímků, titulky a adresy stránek (bez parametrů, celkem nejvýš 1 800 znaků) a nejvýš 3 zmenšené náhledy společnosti Google Cloud EMEA Limited. Google provozuje model Gemini, který navrhne název, a data zpracovává v EU jako náš zpracovatel. K trénování se nepoužívají. Konzole, requesty ani HAR se neposílají. Snímky a adresy mohou obsahovat údaje jiných osob; zapni to, jen když je k tomuto účelu smíš předat. Funkce je jen pro osoby od 18 let: zapnutím potvrzuješ, že ti je alespoň 18 a že složku nepoužívá nikdo mladší. Platí pro celou složku a jde kdykoli vypnout."
      ), buttons: [L("Zapnout"), L("Zrušit")]) == 0
  }
}
