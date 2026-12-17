import AppKit

/// Share link dialog: one session link, public or team, like on the web.
@MainActor final class ShareDialog: ModalDialog {
  private var root: NSView!
  private let content = NSView()
  private var id = UUID()
  private var name = ""
  private var team = false
  private var state: ShareState?
  private var audience = ShareAudience.public
  private var loading = true
  private var busy = false
  private var confirming = false
  private var copied = false
  private var message: String?

  func run(id: UUID, title: String, team: Bool) {
    self.id = id
    name = title.isEmpty ? L("common.untitledSession") : title
    self.team = team
    makeWindow(width: 540, height: 360)
    root = installDesignRoot(window, headerHeight: 76, showClose: false)
    let heading = designLabel(
      L("session.share.shareLink"), NSRect(x: 28, y: 304, width: 484, height: 32), size: 21, weight: .semibold)
    heading.autoresizingMask = [.minYMargin]
    root.addSubview(heading)
    content.frame = NSRect(x: 0, y: 0, width: 540, height: 284)
    root.addSubview(content)
    render()
    presentScreenshotPanel(window)
    // The Task runs inside the modal loop below.
    if !isExportingDesign {
      Task { @MainActor [weak self] in
        guard let self else { return }
        do {
          let current = try await CloudLibrary.shared.shareState(id)
          self.state = current
          self.audience = current?.audience ?? .public
        } catch { self.message = error.localizedDescription }
        self.loading = false
        self.render()
      }
    }
    _ = runModal(export: "share-dialog")
  }

  /// The content is redrawn after every state change, then the window fits the content height.
  private func render() {
    layout()
    fit()
  }

  /// Window height by content: the buttons at the bottom stay 20 points below the lowest element.
  private func fit() {
    let bottomBar: CGFloat = 60
    let gap: CGFloat = 20
    let full: CGFloat = 360
    let lowest = content.subviews.filter { $0.frame.minY >= bottomBar }.map(\.frame.minY).min() ?? bottomBar
    let slack = max(0, lowest - bottomBar - gap)
    for view in content.subviews where view.frame.minY < bottomBar { view.frame.origin.y += slack }
    guard let window else { return }
    var frame = window.frame
    let height = full - slack
    frame.origin.y += frame.height - height
    frame.size.height = height
    window.setFrame(frame, display: true)
    content.frame.origin.y = -slack
  }

  private func layout() {
    content.subviews.forEach { $0.removeFromSuperview() }
    var top: CGFloat = 268
    if team {
      for (index, value) in [ShareAudience.public, .team].enumerated() {
        let label = value == .team ? L("session.share.teamMembersOnly") : L("session.share.anyoneLink")
        let option = styledButton(
          label + (state?.audience == value ? " · " + L("session.share.active") : ""),
          symbol: audience == value ? "largecircle.fill.circle" : "circle",
          role: audience == value ? .selected : .quiet,
          frame: NSRect(x: 28 + CGFloat(index) * 246, y: top - 38, width: 238, height: 38), target: self,
          action: #selector(choose(_:)))
        option.tag = index
        option.isEnabled = !busy && !loading
        option.setAccessibilityLabel(label)
        content.addSubview(option)
      }
      top -= 54
    }
    let info =
      audience == .team
      ? LF("session.share.signedMembersTeamView", name)
      : LF("session.share.anyoneLinkViewText", name)
    let text = designLabel(
      info, NSRect(x: 28, y: top - 44, width: 484, height: 44), size: 12, color: AppPalette.secondary)
    text.maximumNumberOfLines = 3
    text.lineBreakMode = .byWordWrapping
    content.addSubview(text)
    top -= 60
    if let message {
      let error = designLabel(message, NSRect(x: 28, y: top - 36, width: 484, height: 36), size: 12, color: .systemRed)
      error.maximumNumberOfLines = 2
      content.addSubview(error)
      top -= 44
    }
    let close = styledButton(
      L("common.close"), role: .quiet, frame: NSRect(x: 28, y: 22, width: 100, height: 34), target: self,
      action: #selector(cancel))
    close.keyEquivalent = "\u{1b}"
    content.addSubview(close)
    if loading {
      content.addSubview(
        designLabel(
          L("session.share.loadingLinkEllipsis"), NSRect(x: 28, y: top - 24, width: 484, height: 20), size: 12,
          color: AppPalette.secondary
        ))
      return
    }
    if let state, state.audience == audience {
      // The chosen audience's active link: address, copying and revoking.
      let field = NSTextField(labelWithString: state.url.absoluteString)
      field.isSelectable = true
      field.lineBreakMode = .byTruncatingMiddle
      field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
      field.setAccessibilityLabel(audience == .team ? L("session.share.teamLink") : L("session.share.publicLink"))
      inputShell(field, frame: NSRect(x: 28, y: top - 38, width: 314, height: 38), in: content)
      // The label has its natural line height; vertically centered in the field.
      let line = ceil(field.intrinsicContentSize.height)
      field.frame = NSRect(x: 12, y: floor((38 - line) / 2), width: 314 - 24, height: line)
      let copy = styledButton(
        copied ? L("session.share.linkCopied") : L("session.share.copyLink"), symbol: copied ? "checkmark" : "link",
        role: copied ? .success : .primary,
        frame: NSRect(x: 352, y: top - 38, width: 160, height: 38), target: self, action: #selector(copyLink))
      copy.keyEquivalent = "\r"
      content.addSubview(copy)
      top -= 54
      let note = designLabel(
        audience == .team
          ? L("session.share.peopleWhoNotSigned")
          : L("session.share.revokingStopsLinkRight"),
        NSRect(x: 28, y: top - 32, width: 484, height: 32), size: 11, color: AppPalette.secondary)
      note.maximumNumberOfLines = 2
      content.addSubview(note)
      if !state.revocable {
        content.addSubview(
          designLabel(
            L("session.share.onlyAuthorCanRevokeLink"),
            NSRect(x: 140, y: 28, width: 372, height: 20), size: 11, color: AppPalette.secondary))
        return
      }
      if confirming {
        content.addSubview(
          styledButton(
            L("common.undo"), role: .quiet, frame: NSRect(x: 252, y: 22, width: 90, height: 34), target: self,
            action: #selector(back)))
        let revoke = styledButton(
          busy ? L("session.share.revokingEllipsis") : L("session.share.revokeLink"), role: .primary,
          frame: NSRect(x: 352, y: 22, width: 160, height: 34),
          target: self, action: #selector(revoke))
        revoke.isEnabled = !busy
        content.addSubview(revoke)
      } else {
        content.addSubview(
          styledButton(
            L("session.share.revokeLinkEllipsis"), role: .secondary,
            frame: NSRect(x: 352, y: 22, width: 160, height: 34), target: self,
            action: #selector(askRevoke)))
      }
      return
    }
    if let state {
      // An audience other than the active link's: swapped in one transaction.
      let warn = designLabel(
        LF(
          "session.share.currentLinkStopsWorking",
          state.audience == .team ? L("session.share.team") : L("session.share.public")),
        NSRect(x: 28, y: top - 20, width: 484, height: 20), size: 12)
      content.addSubview(warn)
      if !state.revocable {
        content.addSubview(
          designLabel(
            L("session.share.onlyAuthorCanChangeLink"),
            NSRect(x: 28, y: top - 44, width: 484, height: 20), size: 11, color: AppPalette.secondary))
        return
      }
    }
    let title =
      state != nil
      ? (audience == .team ? L("session.share.switchTeamLink") : L("session.share.switchPublicLink"))
      : (audience == .team ? L("session.share.createTeamLink") : L("session.share.createPublicLink"))
    let create = styledButton(
      busy ? L("session.share.workingEllipsis") : title, role: .primary,
      frame: NSRect(x: 292, y: 22, width: 220, height: 34), target: self,
      action: #selector(create))
    create.isEnabled = !busy
    create.keyEquivalent = "\r"
    content.addSubview(create)
  }

  @objc private func choose(_ sender: NSButton) {
    audience = sender.tag == 1 ? .team : .public
    confirming = false
    copied = false
    message = nil
    render()
  }
  @objc private func back() {
    confirming = false
    render()
  }
  @objc private func askRevoke() {
    confirming = true
    message = nil
    render()
  }
  @objc private func copyLink() {
    guard let url = state?.url else { return }
    copyShareLink(url)
    copied = true
    render()
    NSAccessibility.post(
      element: window as Any, notification: .announcementRequested,
      userInfo: [.announcement: L("session.share.linkCopied"), .priority: NSAccessibilityPriorityLevel.medium.rawValue])
  }
  @objc private func create() {
    let replace = state != nil
    let wanted = audience
    perform { [id] in
      let url = try await CloudLibrary.shared.createShare(id, audience: wanted, replace: replace)
      return ShareState(audience: wanted, url: url, revocable: true)
    }
  }
  @objc private func revoke() {
    perform { [id] in
      try await CloudLibrary.shared.revokeShares(id)
      return nil
    }
  }
  private func perform(_ work: @escaping @MainActor () async throws -> ShareState?) {
    guard !busy else { return }
    busy = true
    message = nil
    copied = false
    render()
    Task { @MainActor [weak self] in
      do {
        let next = try await work()
        self?.state = next
        self?.confirming = false
      } catch { self?.message = error.localizedDescription }
      self?.busy = false
      self?.render()
    }
  }
}
