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
    contextButton.isEnabled = contextPolicy.enabled && (editingManaged || cloud)
    contextCaption.stringValue =
      contextPolicy.enabled
      ? (cloud
        ? LF("folders.settings.context.uploadedCloud", contextPolicySummary(contextPolicy))
        : contextPolicySummary(contextPolicy))
      : L("folders.settings.context.browserScreenshotsSavedWithout")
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
      + L("folders.settings.context.recordingsCollected")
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
  /// Dialog showing what is attached and what is hidden; the extension always hides locked items.
  @objc func editContext() {
    let policy = contextPolicy
    let width: CGFloat = 420
    let view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 394))
    func box(_ title: String, _ on: Bool, _ y: CGFloat, indent: CGFloat = 0, locked: Bool = false) -> NSButton {
      let button = NSButton(checkboxWithTitle: title, target: nil, action: nil)
      button.state = on ? .on : .off
      button.frame = NSRect(x: indent, y: y, width: width - indent - 24, height: 20)
      button.isEnabled = !locked
      view.addSubview(button)
      if locked {
        let lock = NSImageView(frame: NSRect(x: width - 18, y: y + 2, width: 16, height: 16))
        lock.image = NSImage(
          systemSymbolName: "lock.fill", accessibilityDescription: L("folders.settings.context.always"))
        lock.contentTintColor = AppPalette.secondary
        lock.toolTip = L("folders.settings.context.extensionAlwaysHides")
        view.addSubview(lock)
      }
      return button
    }
    func field(_ title: String, _ values: [String], _ y: CGFloat, placeholder: String) -> NSTextField {
      view.addSubview(designLabel(title, NSRect(x: 0, y: y + 26, width: width, height: 18), size: 12, weight: .medium))
      let input = NSTextField(string: values.joined(separator: ", "))
      input.placeholderString = placeholder
      input.frame = NSRect(x: 0, y: y, width: width, height: 24)
      view.addSubview(input)
      return input
    }
    let console = box(L("folders.settings.context.consolePageErrors"), policy.includeConsole, 372)
    let network = box(L("folders.settings.context.networkRequestsResponses"), policy.includeNetwork, 348)
    let bodies = box(L("folders.settings.context.requestResponseBodies"), policy.includeBodies, 324, indent: 20)
    bodies.toolTip = L("folders.settings.context.onlyWhenBodyRecording")
    let elements = box(L("folders.settings.context.pageElementMap"), policy.includeElements, 300)
    let texts = box(L("folders.settings.context.includingElementText"), policy.includeElementText, 276, indent: 20)
    let app = box(L("folders.settings.context.appAndSystem"), policy.includeApp, 252)
    let imageText = box(L("folders.settings.context.textFromImage"), policy.includeImageText, 228)
    let steps = box(L("folders.settings.context.recordingSteps"), policy.includeSteps, 204)
    steps.toolTip = L("folders.settings.context.recordingStepsHelp")
    _ = box(L("folders.settings.context.hideCookieValues"), true, 172, locked: true)
    _ = box(L("folders.settings.context.hideAuthorizationHeadersTokens"), true, 148, locked: true)
    let headers = field(
      L("folders.settings.context.additionalHeadersHide"), policy.redactHeaders, 76,
      placeholder: "X-Tenant-Id, X-Customer")
    let params = field(
      L("folders.settings.context.additionalSensitiveQueryParameters"), policy.redactQueryParams, 8,
      placeholder: "email, phone")
    let link = ContextDependency(network: network, bodies: bodies, elements: elements, texts: texts)
    link.update()
    for button in [network, elements] {
      button.target = link
      button.action = #selector(ContextDependency.update)
    }
    let alert = NSAlert()
    alert.messageText = L("common.context")
    alert.informativeText =
      L("folders.settings.context.recordingsCollected") + "\n\n"
      + L("folders.settings.context.defaultSensitiveHeadersParameters")
    alert.accessoryView = view
    alert.addButton(withTitle: L("folders.settings.apply"))
    alert.addButton(withTitle: L("common.cancel"))
    if alert.runModal() == .alertFirstButtonReturn {
      contextPolicy.includeConsole = console.state == .on
      contextPolicy.includeNetwork = network.state == .on
      contextPolicy.includeBodies = bodies.state == .on
      contextPolicy.includeElements = elements.state == .on
      contextPolicy.includeElementText = texts.state == .on
      contextPolicy.includeApp = app.state == .on
      contextPolicy.includeImageText = imageText.state == .on
      contextPolicy.includeSteps = steps.state == .on
      contextPolicy.redactHeaders = ContextPolicy.names([headers.stringValue])
      contextPolicy.redactQueryParams = ContextPolicy.names([params.stringValue])
      applyCloudContext()
      updateContext()
    }
    withExtendedLifetime(link) {}
    window.makeKeyAndOrderFront(nil)
  }
}

/// Bodies depend on network, texts on the element map.
final class ContextDependency: NSObject {
  let network: NSButton, bodies: NSButton, elements: NSButton, texts: NSButton
  init(network: NSButton, bodies: NSButton, elements: NSButton, texts: NSButton) {
    self.network = network
    self.bodies = bodies
    self.elements = elements
    self.texts = texts
  }
  @objc func update() {
    bodies.isEnabled = network.state == .on
    texts.isEnabled = elements.state == .on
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
