import AppKit
import ScreenshotNoteLink

var previewAppearance: NSAppearance.Name = .aqua
var previewOutput = URL(fileURLWithPath: "/tmp/Screenshot-Note-Design", isDirectory: true)
func exportDesignWindow(_ window: NSWindow, name: String) {
  window.appearance = NSAppearance(named: previewAppearance)
  if let editor = window.firstResponder as? NSTextView { editor.setSelectedRange(NSRange(location: 0, length: 0)) }
  window.makeFirstResponder(nil)
  guard let view = window.contentView else { return }
  view.layoutSubtreeIfNeeded()
  view.displayIfNeeded()
  guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
  view.cacheDisplay(in: view.bounds, to: rep)
  let mode = previewAppearance == .darkAqua ? "dark" : "light"
  let language = AppLanguage.current
  if let data = rep.representation(using: .png, properties: [:]) {
    try? data.write(to: previewOutput.appendingPathComponent(name + "-" + language + "-" + mode + ".png"))
    if language == "cs" { try? data.write(to: previewOutput.appendingPathComponent(name + "-" + mode + ".png")) }
  }
}
func previewScreenshot(alternate: Bool = false) -> NSImage {
  let image = NSImage(size: NSSize(width: 1100, height: 680))
  image.lockFocus()
  NSColor.white.setFill()
  NSRect(x: 0, y: 0, width: 1100, height: 680).fill()
  NSColor(srgbRed: 0.96, green: 0.96, blue: 0.98, alpha: 1).setFill()
  NSRect(x: 0, y: 620, width: 1100, height: 60).fill()
  NSRect(x: 0, y: 0, width: 216, height: 620).fill()
  for (i, color) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
    color.setFill()
    NSBezierPath(ovalIn: NSRect(x: 24 + CGFloat(i) * 22, y: 643, width: 12, height: 12)).fill()
  }
  func write(
    _ value: String, _ rect: NSRect, _ size: CGFloat = 16, _ weight: NSFont.Weight = .regular,
    _ color: NSColor = .darkGray
  ) {
    (value as NSString).draw(
      in: rect, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color])
  }
  write(L("ui.preview.studioProduct"), NSRect(x: 240, y: 639, width: 700, height: 24), 15, .medium)
  write("WORKSPACE", NSRect(x: 24, y: 565, width: 170, height: 20), 11, .semibold, .gray)
  for (i, text) in [
    L("ui.preview.overview"), L("ui.preview.projects"), L("ui.preview.feedback"), L("ui.preview.documents"),
  ].enumerated() {
    let y = CGFloat(515 - i * 46)
    if i == 2 {
      NSColor(srgbRed: 0.9, green: 0.88, blue: 0.98, alpha: 1).setFill()
      NSBezierPath(roundedRect: NSRect(x: 14, y: y - 7, width: 187, height: 36), xRadius: 8, yRadius: 8).fill()
    }
    write(text, NSRect(x: 28, y: y, width: 180, height: 25), 15, i == 2 ? .semibold : .regular)
  }
  write(
    alternate ? L("ui.preview.requestDetails") : L("ui.preview.checkoutFeedback"),
    NSRect(x: 264, y: 535, width: 800, height: 48),
    32, .semibold, .black)
  write(L("ui.preview.webAppFeedback"), NSRect(x: 264, y: 590, width: 760, height: 20), 13, .regular, .gray)
  write(
    alternate ? L("ui.preview.simplifyFinalCheckoutStep") : L("ui.preview.notesTodaysProductReview"),
    NSRect(x: 264, y: 493, width: 760, height: 28), 17)
  for (i, pair) in [
    (L("ui.preview.clearerConfirmation"), L("ui.preview.keepPriceDeliveryMethod")),
    (L("ui.preview.paymentMethod"), L("ui.preview.highlightCurrentlySelectedOption")),
    (L("ui.preview.completingCheckout"), L("ui.preview.addShortExplanationWhat")),
  ].enumerated() {
    let y = CGFloat(392 - i * 106)
    NSColor(white: 0.91, alpha: 1).setFill()
    NSRect(x: 264, y: y - 20, width: 770, height: 1).fill()
    write(String(format: "%02d", i + 1), NSRect(x: 264, y: y + 18, width: 38, height: 22), 14, .medium, .gray)
    write(pair.0, NSRect(x: 318, y: y + 20, width: 670, height: 28), 19, .semibold, .black)
    write(pair.1, NSRect(x: 318, y: y - 7, width: 670, height: 24), 15)
  }
  NSColor(srgbRed: 0.41, green: 0.32, blue: 0.85, alpha: 1).setFill()
  NSBezierPath(roundedRect: NSRect(x: 820, y: 52, width: 214, height: 46), xRadius: 9, yRadius: 9).fill()
  write(L("ui.preview.saveChanges"), NSRect(x: 855, y: 61, width: 160, height: 26), 17, .semibold, .white)
  image.unlockFocus()
  return image
}
func exportDesignPreviews(to directory: URL) throws {
  previewOutput = directory
  try fm.createDirectory(at: directory, withIntermediateDirectories: true)
  let root = fm.temporaryDirectory.appendingPathComponent("Screenshot-Note-Design-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  for language in ["cs", "en"] {
    AppLanguage.override = language
    for i in 0..<2 {
      let image = previewScreenshot(alternate: i == 1)
      let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
      try rep.representation(using: .png, properties: [:])!.write(
        to: root.appendingPathComponent("sample-\(language)-\(i).png"))
    }
    let demo = Topic(
      id: "demo", name: L("ui.preview.productNotes"), detail: L("ui.preview.interfaceFeedbackImprovementIdeas"),
      folder: root.appendingPathComponent("notes").path, combined: false,
      combinedFile: language == "en" ? "Notes.md" : "Poznamky.md")
    let second = Topic(
      id: "demo2", name: L("ui.preview.inspiration"), detail: L("ui.preview.ideasVisualReferences"),
      folder: root.appendingPathComponent("inspiration").path, combined: true, combinedFile: "Inspirace.md")
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
      previewAppearance = appearance
      NSApp.appearance = NSAppearance(named: appearance)
      let composer = Composer(
        draft: Draft(
          images: ["sample-\(language)-0.png", "sample-\(language)-1.png"],
          comment: L("ui.preview.highlightSelectedPaymentMethod"), title: L("ui.preview.checkoutReview"),
          topic: demo,
          imageNotes: ["sample-\(language)-0.png": L("ui.preview.highlightSelectedPaymentMethod")]),
        root: root)
      composer.show()
      exportDesignWindow(composer.window, name: "capture")
      if let thumbnail = composer.buttons.first as? ScreenshotThumbnailButton {
        thumbnail.setHovered(true)
        exportDesignWindow(composer.window, name: "capture-hover")
        thumbnail.setHovered(false)
      }
      // Suggestions of existing sessions under the title field.
      composer.titleField.stringValue = L("ui.preview.checkout")
      composer.titleSuggestions.show(
        [
          (L("ui.preview.checkoutReview"), "Produkt · Relace.md"),
          (L("ui.preview.checkoutSignUp"), "Produkt › Onboarding · Relace.md"),
        ], below: composer.titleField, query: L("ui.preview.checkout"))
      composer.titleSuggestions.move(1)
      if let panel = composer.titleSuggestions.window { exportDesignWindow(panel, name: "capture-suggestions") }
      composer.titleSuggestions.hide()
      composer.titleField.stringValue = L("ui.preview.checkoutReview")
      // Subfolder of the new session next to the folder, and the new subfolder dialog.
      var tree = demo
      tree.id = "preview-subfolders"
      tree.cloudFolderID = UUID()
      tree.cloudOwnerID = UUID()
      tree.cloudOrigin = "https://screenshotnote.com"
      tree.name = L("ui.preview.userResearch")
      let interviews = UUID()
      tree.subfolders = [
        CloudSubfolder(id: interviews, parent: nil, name: L("ui.preview.interviews"), revision: "1"),
        CloudSubfolder(id: UUID(), parent: interviews, name: L("ui.preview.may"), revision: "1"),
        CloudSubfolder(id: UUID(), parent: nil, name: L("ui.preview.testing"), revision: "1"),
      ]
      var nestedDraft = composer.draft
      nestedDraft.topic = tree
      nestedDraft.subfolder = tree.subfolders![1].id.uuidString.lowercased()
      let withSubfolder = Composer(draft: nestedDraft, root: root)
      withSubfolder.show()
      exportDesignWindow(withSubfolder.window, name: "capture-subfolder")
      let created = withSubfolder.subfolderAlert(tree).0
      created.window.appearance = NSAppearance(named: appearance)
      created.layout()
      created.window.orderFront(nil)
      created.window.displayIfNeeded()
      exportDesignWindow(created.window, name: "subfolder-new")
      created.window.orderOut(nil)
      withSubfolder.subfolderCheck = nil
      withSubfolder.window.orderOut(nil)
      let imageNote = ImageNoteEditor()
      _ = imageNote.run(
        L("ui.preview.simplifyFinalCheckoutStep"), image: root.appendingPathComponent("sample-\(language)-0.png"))
      let chooser = SessionChoiceDialog()
      chooser.offersNewFolder = true
      _ = chooser.run(
        title: L("common.chooseConfiguration"),
        choices: [
          SessionChoice(title: demo.name, detail: demo.detail),
          SessionChoice(title: second.name, detail: second.detail),
        ])
      let sessions = SessionChoiceDialog()
      _ = sessions.run(
        title: L("common.chooseSession"),
        choices: [
          SessionChoice(title: L("common.newSession"), detail: L("common.createNewNote")),
          SessionChoice(
            title: L("ui.preview.checkoutReview"), detail: L("ui.preview.highlightSelectedPaymentMethod"),
            images: [
              root.appendingPathComponent("sample-\(language)-0.png"),
              root.appendingPathComponent("sample-\(language)-1.png"),
            ]),
        ])
      let cloudVault = CloudMemoryVault()
      let pairingID = UUID()
      cloudVault.value = CloudConnection(
        endpoint: "https://screenshotnote.com", token: "sn_device_v1_" + String(repeating: "a", count: 43),
        id: pairingID,
        comparisonCode: "AB12CD34",
        verificationURI: "https://screenshotnote.com/pair-device/" + pairingID.uuidString.lowercased(),
        expiresAt: "2099-01-01T00:00:00Z")
      let cloud = CloudSettings(
        library: CloudLibrary(
          queue: root.appendingPathComponent("preview-cloud"), vault: cloudVault,
          endpoint: CloudEndpoint("https://screenshotnote.com")!))
      cloud.show()
      exportDesignWindow(cloud.window!, name: "cloud-pairing")
      // Connected state: status icon in the margin, text and note on the same edge.
      let connectedVault = CloudMemoryVault()
      var connected = cloudVault.value!
      connected.ownerID = UUID()
      connected.email = "ukazka@example.com"
      connectedVault.value = connected
      let linked = CloudSettings(
        library: CloudLibrary(
          queue: root.appendingPathComponent("preview-cloud-connected"), vault: connectedVault,
          endpoint: CloudEndpoint("https://screenshotnote.com")!))
      linked.show()
      exportDesignWindow(linked.window!, name: "cloud-connected")
      // Paused sync: the cloud window with an ended trial and a dialog for each reason.
      let paused = CloudSettings(
        library: CloudLibrary(
          queue: root.appendingPathComponent("preview-cloud-paused"), vault: connectedVault,
          endpoint: CloudEndpoint("https://screenshotnote.com")!))
      paused.syncBlock = { .trialEnded }
      paused.show()
      exportDesignWindow(paused.window!, name: "cloud-sync-paused")
      paused.window?.orderOut(nil)
      for block in SyncBlock.allCases {
        let alert = SyncBlockNotice.alert(block, localOnly: block != .storageFull)
        alert.window.appearance = NSAppearance(named: appearance)
        alert.layout()
        alert.window.orderFront(nil)
        alert.window.displayIfNeeded()
        exportDesignWindow(alert.window, name: "sync-paused-\(block.rawValue)")
        alert.window.orderOut(nil)
      }
      let confirm = SyncBlockNotice.localOnlyConfirmation()
      confirm.window.appearance = NSAppearance(named: appearance)
      confirm.layout()
      confirm.window.orderFront(nil)
      confirm.window.displayIfNeeded()
      exportDesignWindow(confirm.window, name: "sync-paused-local-only")
      confirm.window.orderOut(nil)
      // Folder sync dialogs: the same width for the checkbox list and the plain list.
      MainActor.assumeIsolated {
        _ = FolderListDialog().run(
          title: L("common.syncLocalFoldersCloud"),
          message: L(
            "common.selectedFoldersUploadedCloud"
          ), folders: [demo, second], checkboxes: true, buttons: [L("common.sync"), L("common.notNow")])
      }
      var research = demo
      research.id = "preview-research"
      research.name = L("ui.preview.userResearch")
      research.cloudFolderID = UUID()
      var shared = demo
      shared.id = "preview-shared"
      shared.name = L("ui.preview.sharedMaterials")
      shared.cloudFolderID = UUID()
      shared.cloudTeam = true
      shared.cloudOwnerName = "Studio"
      MainActor.assumeIsolated {
        _ = FolderListDialog().run(
          title: L("common.cloudFoldersNeedLocal"),
          message: L("common.eachCloudFolderStored"),
          folders: [research, shared], checkboxes: false,
          buttons: [L("common.oneParentFolderEllipsis"), L("common.eachSeparatelyEllipsis"), L("common.later")])
      }
      let hotkeys = Hotkeys()
      let settings = SettingsController(hotkeys: hotkeys)
      settings.show()
      exportDesignWindow(settings.window, name: "settings")
      // iPhone pairing: QR, code, result and denied Local Network.
      let previewHost = LinkHost(store: MemoryLinkDeviceStore(macID: UUID()), macName: "MacBook Pro", advertise: false)
      let request = LinkPairingRequest(phoneID: UUID(), phoneName: "iPhone 15 Pro", code: "482 913")
      let now = Date()
      let devices = [
        LinkDeviceStatus(
          id: UUID(), name: "iPhone 15 Pro", pairedAt: now, lastSeen: now, connected: true, outdated: nil),
        LinkDeviceStatus(
          id: UUID(), name: "Testovací iPhone SE", pairedAt: now.addingTimeInterval(-9 * 86400),
          lastSeen: now.addingTimeInterval(-6 * 86400), connected: false, outdated: nil),
        LinkDeviceStatus(
          id: UUID(), name: "iPhone 12 mini", pairedAt: now.addingTimeInterval(-30 * 86400), lastSeen: nil,
          connected: false, outdated: .phoneApp),
      ]
      for (name, state, denied, list) in [
        ("list", LinkPairingState.idle, false, devices),
        ("invite", LinkPairingState.invite(PairingInvite(macID: UUID(), macName: "MacBook Pro")), false, devices),
        ("confirm", .confirm(request), false, devices), ("paired", .paired(name: "iPhone 15 Pro"), false, devices),
        ("expired", .ended(.expired), false, []),
        ("network-denied", .invite(PairingInvite(macID: UUID(), macName: "MacBook Pro")), true, []),
      ] {
        let pairing = LinkPairingWindow(host: previewHost)
        pairing.show(preview: (state, denied, list))
        if let w = pairing.window {
          exportDesignWindow(w, name: "iphone-pairing-\(name)")
          w.orderOut(nil)
        }
      }
      // First-launch guide: all steps and waiting for pairing.
      let guide = Onboarding(
        hotkeys: hotkeys,
        library: CloudLibrary(
          queue: root.appendingPathComponent("preview-onboarding"), vault: CloudMemoryVault(),
          endpoint: CloudEndpoint("https://screenshotnote.com")!))
      for step in Onboarding.Step.allCases {
        guide.show(at: step)
        exportDesignWindow(guide.window!, name: "onboarding-\(step)")
      }
      guide.window?.orderOut(nil)
      let pairingGuide = Onboarding(
        hotkeys: hotkeys,
        library: CloudLibrary(
          queue: root.appendingPathComponent("preview-onboarding-pairing"), vault: cloudVault,
          endpoint: CloudEndpoint("https://screenshotnote.com")!))
      pairingGuide.show(at: .cloud)
      exportDesignWindow(pairingGuide.window!, name: "onboarding-cloud-pairing")
      pairingGuide.window?.orderOut(nil)
      var signed = cloudVault.value!
      signed.ownerID = UUID()
      var cloudTopic = demo
      cloudTopic.cloudFolderID = UUID()
      cloudTopic.cloudOwnerID = signed.ownerID
      cloudTopic.cloudOrigin = "https://screenshotnote.com"
      cloudTopic.id = "preview-cloud"
      cloudTopic.name = L("ui.preview.userResearch")
      cloudTopic.detail = L("ui.preview.interviewsUserTesting")
      cloudTopic.folder = "/Users/example/Pictures/Cloud Notes"
      cloudTopic.combined = true
      cloudTopic.combinedFile = language == "en" ? "Research.md" : "Vyzkum.md"
      cloudTopic.subfolders = tree.subfolders
      var cloudSeparate = cloudTopic
      cloudSeparate.id = "preview-cloud-2"
      cloudSeparate.cloudFolderID = UUID()
      cloudSeparate.name = L("ui.preview.sharedMaterials")
      cloudSeparate.detail = ""
      cloudSeparate.combined = false
      cloudSeparate.folder = "/Users/example/Pictures/Shared"
      // Choosing what to sync after pairing: local folders and the cloud folders directory in the same window.
      let setup = CloudSettings(
        library: CloudLibrary(
          queue: root.appendingPathComponent("preview-cloud-setup"), vault: connectedVault,
          endpoint: CloudEndpoint("https://screenshotnote.com")!))
      setup.show()
      var unmappedFirst = cloudTopic
      var unmappedSecond = cloudSeparate
      unmappedFirst.folder = ""
      unmappedSecond.folder = ""
      var localFirst = demo
      var localSecond = second
      localFirst.folder = "/Users/example/Pictures/Screenshot Note/" + demo.name
      localSecond.folder = "/Users/example/Pictures/Screenshot Note/" + second.name
      setup.presentSyncSetup(local: [localFirst, localSecond], unmapped: [unmappedFirst, unmappedSecond])
      exportDesignWindow(setup.window!, name: "cloud-sync-setup")
      setup.presentSyncSetup(local: [localFirst, localSecond], unmapped: [])
      exportDesignWindow(setup.window!, name: "cloud-sync-setup-local")
      setup.presentSyncSetup(local: [], unmapped: [unmappedFirst, unmappedSecond])
      exportDesignWindow(setup.window!, name: "cloud-sync-setup-mapping")
      setup.window?.orderOut(nil)
      let topics = TopicSettings(connection: { signed })
      topics.previewDefaultID = demo.id
      topics.list = [demo, second, cloudTopic, cloudSeparate]
      topics.show()
      topics.folder.stringValue =
        language == "en" ? "~/Pictures/Screenshot Note/Product" : "~/Pictures/Screenshot Note/Produkt"
      exportDesignWindow(topics.window, name: "configurations")
      topics.editingID = cloudTopic.id
      topics.reloadFolders()
      exportDesignWindow(topics.window, name: "cloud-folders")
      topics.editingID = second.id
      topics.reloadFolders()
      topics.beginNameEdit()
      exportDesignWindow(topics.window, name: "folder-rename")
      topics.addTopic()
      exportDesignWindow(topics.window, name: "folder-new")
      // Older nested folder: warning in the list and under the form.
      var nested = second
      nested.id = "preview-nested"
      nested.name = L("ui.preview.archive")
      nested.folder = demo.folder + "/Archiv"
      topics.list = [demo, second, nested, cloudTopic]
      topics.editingID = nested.id
      topics.reloadFolders()
      exportDesignWindow(topics.window, name: "folder-nested")
      // Missing folder directory: cloud and local variant of the prompt.
      // Stop syncing: cloud folder settings, a detached team copy and confirmation variants.
      topics.list = [demo, cloudTopic, cloudSeparate]
      topics.editingID = cloudSeparate.id
      topics.reloadFolders()
      exportDesignWindow(topics.window, name: "stop-sync-settings")
      var copy = demo
      copy.id = "preview-copy"
      copy.name = L("ui.preview.sharedMaterials")
      copy.detail = ""
      copy.folder = "/Users/example/Pictures/Shared"
      copy.formerCloudFolderID = UUID()
      copy.formerCloudOwnerID = UUID()
      copy.formerCloudOwnerName = "Studio"
      copy.detachedCopy = true
      topics.list = [demo, cloudTopic, copy]
      topics.editingID = copy.id
      topics.reloadFolders()
      exportDesignWindow(topics.window, name: "stop-sync-detached-copy")
      var teamTopic = cloudSeparate
      teamTopic.cloudTeam = true
      teamTopic.cloudOwnerName = "Studio"
      teamTopic.cloudRole = "member"
      for (topic, pending, online, name) in [
        (cloudSeparate, 0, true, "stop-sync-personal"), (cloudSeparate, 2, true, "stop-sync-personal-pending"),
        (cloudSeparate, 2, false, "stop-sync-personal-offline"), (teamTopic, 0, true, "stop-sync-team"),
        (teamTopic, 3, true, "stop-sync-team-pending"),
      ] {
        let alert = FolderDialogs.stopSyncAlert(topic, pending: pending, online: online)
        alert.window.appearance = NSAppearance(named: appearance)
        alert.layout()
        alert.window.orderFront(nil)
        alert.window.displayIfNeeded()
        exportDesignWindow(alert.window, name: name)
        alert.window.orderOut(nil)
      }
      for (topic, name) in [(cloudTopic, "missing-cloud-folder"), (demo, "missing-local-folder")] {
        let alert = FolderDialogs.missingAlert(topic, capture: false)
        alert.window.appearance = NSAppearance(named: appearance)
        alert.layout()
        alert.window.orderFront(nil)
        alert.window.displayIfNeeded()
        exportDesignWindow(alert.window, name: name)
        alert.window.orderOut(nil)
      }
      _ = MarkdownEditor().run(
        title: L("common.markdownTemplate"),
        tabs: [
          (L("common.sessionTemplate"), defaultMarkdownTemplate, sessionTemplateHint),
          (L("common.fileTemplate"), defaultCombinedTemplate, fileTemplateHint),
        ], apply: L("common.applyTemplate"))
      let fileTab = MarkdownEditor()
      _ = fileTab.run(
        title: L("common.markdownTemplate"),
        tabs: [
          (L("common.sessionTemplate"), defaultMarkdownTemplate, sessionTemplateHint),
          (L("common.fileTemplate"), defaultCombinedTemplate, fileTemplateHint),
        ], apply: L("common.applyTemplate"), present: false)
      presentScreenshotPanel(fileTab.window)
      fileTab.select(1)
      exportDesignWindow(fileTab.window, name: "template-file-tab")
      fileTab.window.orderOut(nil)
      let shortcuts = ShortcutSettings(hotkeys: hotkeys)
      shortcuts.show()
      // Recording setup bar without display overlays.
      let recordingSetup = RecordingSetup { _ in }
      recordingSetup.refresh()
      exportDesignWindow(recordingSetup.bar, name: "recording-bar")
      AboutController.shared.window = nil
      AboutController.shared.show()
      exportDesignWindow(AboutController.shared.window!, name: "about")
      let markdown = MarkdownEditor()
      _ = markdown.run(
        language == "en"
          ? "# Checkout notes\n\nToday’s review highlighted **two important changes**.\n\n- Highlight the selected payment method\n- Shorten the confirmation step\n\n## What to keep\n\nClear pricing and delivery information.\n\n> Make the last step easier to understand."
          : "# Poznámky k objednávce\n\nZ dnešního průchodu vyplývají **dvě důležité úpravy**.\n\n- Zvýraznit vybranou platební metodu\n- Zkrátit potvrzovací krok\n\n## Co zachovat\n\nPřehlednou cenu a jasné informace o doručení.\n\n> Cílem je méně rozhodování v posledním kroku."
      )
      let editor = AnnotationEditor()
      _ = editor.run(url: root.appendingPathComponent("sample-\(language)-0.png"))
      editor.canvas.marks = [
        Mark(
          tool: .text, points: [NSPoint(x: 300, y: 300)], color: .systemRed, width: 4, text: L("common.screenshotNote"),
          bold: true, italic: false, underline: false, fontSize: 32)
      ]
      editor.canvas.tool = .text
      editor.canvas.choose(0)
      editor.canvas.startText(0)
      editor.sync()
      exportDesignWindow(editor.window, name: "annotation-text")
      editor.canvas.finishText()
      editor.canvas.marks[0].rotation = .pi / 9
      editor.canvas.choose(0)
      exportDesignWindow(editor.window, name: "annotation-transform")
      // Comment panel: overview with the list and editing a shape's comment.
      let commented = AnnotationEditor()
      _ = commented.run(
        url: root.appendingPathComponent("sample-\(language)-0.png"), caption: L("common.screenshotNote"), note: true)
      var box = Mark(
        tool: .rectangle, points: [NSPoint(x: 120, y: 160), NSPoint(x: 520, y: 360)], color: .systemRed, width: 4,
        text: "", bold: false, italic: false, underline: false, fontSize: 28)
      box.comment = language == "en" ? "Wrong alignment of the button" : "Špatné zarovnání tlačítka"
      box.number = 1
      var arrow = Mark(
        tool: .arrow, points: [NSPoint(x: 700, y: 200), NSPoint(x: 900, y: 420)], color: .systemBlue, width: 4,
        text: "", bold: false, italic: false, underline: false, fontSize: 28)
      arrow.comment = language == "en" ? "Click here" : "Sem klikni"
      arrow.number = 2
      commented.canvas.marks = [box, arrow]
      commented.canvas.changed?()
      commented.canvas.choose(nil)
      exportDesignWindow(commented.window, name: "annotation-comments")
      commented.canvas.choose(0)
      commented.canvas.startElementNote(0)
      exportDesignWindow(commented.window, name: "annotation-comment-edit")
      commented.canvas.dropElementField()
      commented.window.orderOut(nil)
      _ = AnnotationCloseDialog().run()
      let sample = root.appendingPathComponent("sample-\(language)-0.png")
      let size = CGSize(width: 1280, height: 800)
      let marks = try drawnLayer(size) {
        $0.setStrokeColor(NSColor.systemRed.cgColor)
        $0.setLineWidth(6)
        $0.stroke(CGRect(x: 200, y: 260, width: 420, height: 220))
      }
      AnnotatedVideoDialog().run(
        poster: sample, layer: VideoLayer(overlay: marks),
        info: VideoInfo(durationMs: 12000, width: 1280, height: 800, frames: []))
      composer.collapseCompact()
      exportDesignWindow(composer.window, name: "compact")
    }
  }
  AppLanguage.override = nil
  NSApp.appearance = nil
  print("Design previews: " + directory.path)
}
