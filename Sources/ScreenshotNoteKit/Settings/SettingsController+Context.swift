import AppKit

extension SettingsController {
  /// The global context setting: what is collected, and the names hidden in all of it.
  @objc func editGlobalContext() {
    let form = GlobalContextForm(GlobalContext.policy)
    while true {
      let alert = makeAlert(
        L("common.context"),
        L("settings.context.whatIsCollected") + "\n\n"
          + L("folders.settings.context.defaultSensitiveHeadersParameters"),
        buttons: [L("folders.settings.apply"), L("common.cancel"), L("settings.context.applyEverywhere")])
      alert.accessoryView = form.view
      let choice = alert.runModal()
      guard choice != .alertSecondButtonReturn else { return }
      let everywhere = choice == .alertThirdButtonReturn
      let setting = form.policy
      // Cancel goes back to the dialog; nothing has been saved yet.
      if everywhere, !confirmEverywhere(setting) { continue }
      do { try GlobalContext.save(setting, everywhere: everywhere) } catch { showError(error.localizedDescription) }
      if !setting.fitsExtension { showError(L("settings.context.tooManyNames")) }
      return
    }
  }
  private func confirmEverywhere(_ setting: ContextPolicy) -> Bool {
    ask(
      L("settings.context.applyEverywhereTitle"), everywhereInfo(GlobalContext.newUploads(setting)),
      buttons: [L("folders.settings.apply"), L("common.cancel")]) == 0
  }
}
func everywhereInfo(_ uploads: [(folder: Topic, policy: ContextPolicy)]) -> String {
  if uploads.isEmpty { return L("settings.context.applyEverywhereNoUploads") }
  let lines = uploads.map { "• " + $0.folder.displayName + ": " + contextPolicySummary($0.policy) }
  return L("settings.context.applyEverywhereUploads") + "\n\n" + lines.joined(separator: "\n")
}

/// Content of the global context dialog.
final class GlobalContextForm {
  let view: NSView
  private let current: ContextPolicy
  let parts: ContextPartsView
  let headers = NSTextField(string: ""), params = NSTextField(string: "")
  var policy: ContextPolicy {
    var policy = current
    parts.apply(to: &policy)
    // Not cut to the limit of the extension: the user is told and nothing is captured with a name left out.
    policy.redactHeaders = ContextPolicy.names([headers.stringValue], limit: .max)
    policy.redactQueryParams = ContextPolicy.names([params.stringValue], limit: .max)
    return policy.normalized
  }
  init(_ policy: ContextPolicy) {
    let width: CGFloat = 420
    current = policy
    parts = ContextPartsView(policy, width: width)
    let warning: CGFloat = policy.fitsExtension ? 0 : 64
    let view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 394 + warning))
    self.view = view
    parts.frame.origin.y = 202
    view.addSubview(parts)
    func locked(_ title: String, _ y: CGFloat) {
      let button = NSButton(checkboxWithTitle: title, target: nil, action: nil)
      button.state = .on
      button.frame = NSRect(x: 0, y: y, width: width - 24, height: 20)
      button.isEnabled = false
      view.addSubview(button)
      let lock = NSImageView(frame: NSRect(x: width - 18, y: y + 2, width: 16, height: 16))
      lock.image = NSImage(
        systemSymbolName: "lock.fill", accessibilityDescription: L("folders.settings.context.always"))
      lock.contentTintColor = AppPalette.secondary
      lock.toolTip = L("folders.settings.context.extensionAlwaysHides")
      view.addSubview(lock)
    }
    locked(L("folders.settings.context.hideCookieValues"), 172)
    locked(L("folders.settings.context.hideAuthorizationHeadersTokens"), 148)
    func field(_ input: NSTextField, _ title: String, _ values: [String], _ y: CGFloat, placeholder: String) {
      view.addSubview(designLabel(title, NSRect(x: 0, y: y + 26, width: width, height: 18), size: 12, weight: .medium))
      input.stringValue = values.joined(separator: ", ")
      input.placeholderString = placeholder
      input.frame = NSRect(x: 0, y: y, width: width, height: 24)
      input.setAccessibilityLabel(title)
      view.addSubview(input)
    }
    field(
      headers, L("folders.settings.context.additionalHeadersHide"), policy.redactHeaders, 76,
      placeholder: "X-Tenant-Id, X-Customer")
    field(
      params, L("folders.settings.context.additionalSensitiveQueryParameters"), policy.redactQueryParams, 8,
      placeholder: "email, phone")
    if warning > 0 {
      let label = NSTextField(wrappingLabelWithString: L("settings.context.tooManyNames"))
      label.font = .systemFont(ofSize: 12)
      label.textColor = .systemOrange
      label.frame = NSRect(x: 0, y: 398, width: width, height: warning - 4)
      view.addSubview(label)
    }
  }
}
