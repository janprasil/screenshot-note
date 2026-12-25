import AppKit

extension TopicSettings {
  /// Cloud folders have context off by default; turning it on uploads attachments to the cloud.
  func updateContext() {
    guard let contextButton else { return }
    let cloud = editingCloud
    // Rows go down from the Saving sessions heading; the hidden mode choice and file leave no gap.
    let combined = mode.indexOfSelectedItem == 1
    let popupShown = !(mode.superview?.isHidden ?? true)
    var y: CGFloat = 298
    if popupShown {
      mode.superview?.frame.origin.y = 256
      y = 256
    }
    if combined {
      fileLabel.frame.origin.y = y - 28
      file.superview?.frame.origin.y = y - 70
      y -= 70
    }
    // Options stacked, buttons in a row just above the bottom line.
    contextToggle.frame.origin.y = y - 30
    contextCaption.frame.origin.y = y - 48
    for button in [templateButton, contextButton, defaultTitleButton] { button?.frame.origin.y = 74 }
    askBeforeDelete.frame.origin.y = y - 74
    let aiY = y - 74
    contextToggle.state = contextPolicy.enabled ? .on : .off
    contextToggle.isEnabled = editingManaged || cloud
    // Only what is on in the global setting too.
    let effective = contextPolicy.limited(by: GlobalContext.policy)
    contextButton.isEnabled = effective.enabled && (editingManaged || cloud)
    contextCaption.stringValue =
      effective.enabled
      ? (cloud
        ? LF("folders.settings.context.uploadedCloud", contextPolicySummary(effective))
        : contextPolicySummary(effective))
      : L(
        contextPolicy.enabled
          ? "folders.settings.context.offInSettings" : "folders.settings.context.browserScreenshotsSavedWithout")
    // An older server does not know the setting (nil); the toggle is then hidden.
    let current = list.first { $0.id == editingID }
    // A local folder shows the toggle dimmed with a help icon; a cloud folder hides it only for an old server.
    let localAI = !cloud
    aiTitleToggle.isHidden = localAI ? false : current?.aiTitle == nil
    aiTitleToggle.frame.origin.y = aiY
    if !aiTitleToggle.isHidden { askBeforeDelete.frame.origin.y = aiY - 24 }
    aiTitleToggle.frame.size.width = localAI ? aiTitleToggle.intrinsicContentSize.width : 380
    aiTitleInfo.isHidden = !localAI
    aiTitleInfo.frame = NSRect(x: aiTitleToggle.frame.maxX + 4, y: aiY + 3, width: 16, height: 16)
    let pending = pendingAITitle.flatMap { $0.id == editingID ? $0.value : nil }
    // AI titles in a personal folder need a plan; the team pays for a team folder.
    let setting = current.flatMap { aiTitleSettings[$0.id] }
    let planned = current?.cloudTeam == true || CloudFolders.shared.personalCloudAllowed
    aiTitleToggle.state = (pending ?? (current?.aiTitle == true)) ? .on : .off
    aiTitleToggle.isEnabled = Self.aiTitleToggleEnabled(
      managed: editingManaged, pending: pending != nil, planned: planned, on: current?.aiTitle == true, setting: setting
    )
    if localAI {
      aiTitleToggle.state = .off
      aiTitleToggle.isEnabled = false
    }
    if cloud, let current, !aiTitleRequested.contains(current.id), !isExportingDesign {
      aiTitleRequested.insert(current.id)
      loadAITitle(current)
    }
    if let defaultTitleButton {
      defaultTitleButton.isEnabled = !cloud || editingManaged
      // The value may not fit the button; the tooltip shows it.
      defaultTitleButton.title = L("folders.settings.defaultTitleEllipsis")
      defaultTitleButton.toolTip =
        LF("folders.settings.context.defaultTitle", defaultTitleValue ?? DefaultTitle.global ?? builtInSessionTitle)
        + "\n"
        + (cloud && !editingManaged
          ? L("folders.settings.context.teamOwnerAdminChanges")
          : L("folders.settings.context.usedWhenSessionNo"))
    }
    aiTitleToggle.toolTip =
      localAI
      ? L("folders.settings.aiTitlesWorkOnly")
      : !planned
        ? L("folders.settings.aiTitlesNeedActive")
        : (editingManaged
          ? L("folders.settings.context.suggestsTitleAiNew")
          : L("folders.settings.context.aiTitlesSetTeam")) + (setting.map { "\n" + Self.aiTitleQuota($0) } ?? "")
    contextToggle.toolTip =
      L(
        cloud
          ? "folders.settings.context.consoleRequestsElementMapUploaded"
          : "folders.settings.context.consoleRequestsElementMapChrome") + "\n"
      + L("folders.settings.context.collectedFirst")
  }
  @objc func toggleContext() {
    if contextToggle.state == .on, editingCloud, !confirmCloudContext() {
      contextToggle.state = .off
      return
    }
    contextPolicy.enabled = contextToggle.state == .on
    applyCloudContext()
    updateContext()
  }
  /// The context of a cloud folder is a local setting of the Mac; it applies right away, like AI titles.
  private func applyCloudContext() {
    if let folder = list.first(where: { $0.id == editingID })?.cloudFolderID {
      CloudContextPolicies.set(contextPolicy, for: folder)
    }
  }
  /// Warning before uploading context to the cloud; every member of the folder reads the data.
  func confirmCloudContext() -> Bool {
    ask(
      L("common.uploadBrowserContextCloud"),
      L(
        "common.eachChromeScreenshotUploads"
      ), buttons: [L("common.turnOn"), L("common.cancel")]) == 0
  }
  /// What of the collected context the folder takes; what is collected and hidden is in Settings (`editGlobalContext`).
  @objc func editContext() {
    let rows = ContextPartsView(contextPolicy, offered: GlobalContext.policy)
    let alert = makeAlert(
      L("common.context"), L("folders.settings.context.collectedFirst"),
      buttons: [L("folders.settings.apply"), L("common.cancel")])
    alert.accessoryView = rows
    if alert.runModal() == .alertFirstButtonReturn {
      rows.apply(to: &contextPolicy)
      applyCloudContext()
      updateContext()
    }
    window.makeKeyAndOrderFront(nil)
  }
  /// The global setting may have changed the folders; other unsaved changes in the form stay.
  @objc func globalContextChanged() {
    list = Topics.all
    let clean = !hasUnsavedChanges
    if let saved = list.first(where: { $0.id == editingID }) {
      contextPolicy =
        saved.cloudFolderID.map { CloudContextPolicies.policy($0) } ?? saved.contextPolicy ?? ContextPolicy()
    }
    if clean { markLoaded() }
    updateContext()
  }
}

/// Switches of the context parts, the same for the global setting and for a folder; a part missing in `offered` has no row.
final class ContextPartsView: NSView {
  private(set) var boxes: [(part: WritableKeyPath<ContextPolicy, Bool>, button: NSButton)] = []
  init(_ policy: ContextPolicy, offered: ContextPolicy? = nil, width: CGFloat = 420) {
    // In the order of `ContextPolicy.parts`.
    let titles = [
      L("folders.settings.context.consolePageErrors"), L("folders.settings.context.networkRequestsResponses"),
      L("folders.settings.context.requestResponseBodies"), L("folders.settings.context.pageElementMap"),
      L("folders.settings.context.includingElementText"), L("folders.settings.context.appAndSystem"),
      L("folders.settings.context.textFromImage"), L("folders.settings.context.recordingSteps"),
    ]
    let rows = zip(ContextPolicy.parts, titles).filter { offered?[keyPath: $0.0] ?? true }
    super.init(frame: NSRect(x: 0, y: 0, width: width, height: CGFloat(rows.count) * 24))
    for (index, (part, title)) in rows.enumerated() {
      let button = NSButton(checkboxWithTitle: title, target: self, action: #selector(update))
      button.state = policy[keyPath: part] ? .on : .off
      let indent: CGFloat = part == \.includeBodies || part == \.includeElementText ? 20 : 0
      button.frame = NSRect(
        x: indent, y: frame.height - 22 - CGFloat(index) * 24, width: width - indent - 24, height: 20)
      if part == \.includeBodies { button.toolTip = L("folders.settings.context.onlyWhenBodyRecording") }
      if part == \.includeSteps { button.toolTip = L("folders.settings.context.recordingStepsHelp") }
      addSubview(button)
      boxes.append((part, button))
    }
    update()
  }
  required init?(coder: NSCoder) { fatalError() }
  /// Bodies depend on network, texts on the element map.
  @objc private func update() {
    func button(_ part: WritableKeyPath<ContextPolicy, Bool>) -> NSButton? { boxes.first { $0.part == part }?.button }
    button(\.includeBodies)?.isEnabled = button(\.includeNetwork)?.state == .on
    button(\.includeElementText)?.isEnabled = button(\.includeElements)?.state == .on
  }
  func apply(to policy: inout ContextPolicy) {
    for (part, button) in boxes { policy[keyPath: part] = button.state == .on }
  }
}
/// Short policy description under the toggle.
func contextPolicySummary(_ policy: ContextPolicy) -> String {
  let parts = [
    policy.includeConsole ? L("common.console") : nil,
    policy.includeNetwork
      ? (policy.includeBodies ? L("folders.settings.context.networkBodies") : L("folders.settings.context.network"))
      : nil,
    policy.includeElements
      ? (policy.includeElementText
        ? L("folders.settings.context.elementsText") : L("folders.settings.context.elementsWithoutText")) : nil,
    policy.includeApp ? L("folders.settings.context.app") : nil,
    policy.includeImageText ? L("folders.settings.context.imageText") : nil,
    policy.includeSteps ? L("folders.settings.context.steps") : nil,
  ].compactMap { $0 }
  let what =
    parts.isEmpty
    ? L("folders.settings.context.pageAddressOnly")
    : parts.joined(separator: ", ").prefix(1).uppercased() + parts.joined(separator: ", ").dropFirst()
  return what + " · " + L("folders.settings.context.cookiesTokensAlwaysHidden")
}
