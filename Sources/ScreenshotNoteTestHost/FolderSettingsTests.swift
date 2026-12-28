import AppKit

@testable import ScreenshotNoteKit

/// Issue #273: the open Settings window and folder settings changed on the web or on another Mac.
@MainActor private func folderSettingsScenario() async throws {
  let root = fm.temporaryDirectory.appendingPathComponent("sn-folder-settings-" + UUID().uuidString)
  let notes = root.appendingPathComponent("notes")
  try fm.createDirectory(at: notes, withIntermediateDirectories: true)
  let c = cloudFixtureConnection()
  let id = UUID()
  var remote: [String: Any] = [
    "id": id.uuidString, "name": "Notes", "revision": "1", "description": "First", "combined": false,
    "combined_file": "All.md", "comment_template": NSNull(), "image_template": NSNull(),
  ]
  var sent = 0
  func change(_ values: [String: Any]) {
    remote.merge(values) { $1 }
    remote["revision"] = String(Int(remote["revision"] as! String)! + 1)
  }
  let store = CloudFolders(
    file: root.appendingPathComponent("folders.json"), connection: { c }, localTopics: { [] },
    request: { _, path, _, _ in
      if path == "/api/v1/me" { return try cloudFixtureMe(c.ownerID!) }
      guard path == "/api/v1/folders" else { throw CloudFailure("404", status: 404, code: .notFound) }
      return try JSONSerialization.data(withJSONObject: ["data": [remote]])
    },
    send: { _, _, _, _, body in
      let value = try JSONSerialization.jsonObject(with: body) as! [String: Any]
      guard value["revision"] as? String == remote["revision"] as? String else {
        throw CloudFailure("changed", status: 409, code: .folderConflict)
      }
      sent += 1
      change(value.filter { $0.key != "revision" })
      return try JSONSerialization.data(withJSONObject: ["data": remote])
    }, pending: { _ in false })
  let shared = CloudFolders.shared
  CloudFolders.shared = store
  let settings = TopicSettings(connection: { c })
  defer {
    NotificationCenter.default.removeObserver(settings)
    settings.window?.orderOut(nil)
    CloudFolders.shared = shared
    try? fm.removeItem(at: root)
  }
  // Only the list of folders, no notes.
  func refresh() async { await store.refresh(c, folders: []) }
  await refresh()
  try store.setFolder(store.topics[0], path: notes.path)
  settings.editingID = store.topics[0].id
  settings.show(present: false)
  settings.window.orderFront(nil)
  assert(settings.detail.stringValue == "First" && !settings.hasUnsavedChanges)

  // Nothing edited: the form shows the new values.
  change(["description": "Web"])
  await refresh()
  assert(settings.detail.stringValue == "Web" && !settings.hasUnsavedChanges, settings.detail.stringValue)

  // A change that is not in the form does not make a conflict.
  settings.detail.stringValue = "Mine"
  change([:])
  await refresh()
  assert(settings.detail.stringValue == "Mine", "the edit in progress is gone")
  settings.saveTopic()
  for _ in 0..<200 where sent == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
  try await Task.sleep(nanoseconds: 300_000_000)
  assert(sent == 1 && remote["description"] as? String == "Mine", "\(sent)")

  // An edit in progress stays; saving it does not replace what came from the cloud meanwhile.
  await refresh()
  settings.detail.stringValue = "Mine again"
  let template = "# {title}\n\nWeb\n\n{screenshots}\n\n{text}"
  change(["markdown_template": template])
  await refresh()
  assert(settings.detail.stringValue == "Mine again", "the edit in progress is gone")
  settings.saveTopic()
  try await Task.sleep(nanoseconds: 300_000_000)
  assert(sent == 1 && remote["markdown_template"] as? String == template, "a newer cloud value replaced")
  assert(settings.template == template && settings.detail.stringValue == "Mine", settings.detail.stringValue)
  assert(settings.saveStatus.stringValue == L("cloud.folders.changedAnotherMacNew"), settings.saveStatus.stringValue)

  // The cloud changes while the form cannot follow it (under the dialog of the global context setting), then that one is saved.
  settings.window.orderOut(nil)
  change(["description": "Under the dialog"])
  await refresh()
  settings.window.orderFront(nil)
  assert(settings.detail.stringValue == "Mine", "the form followed the cloud")
  settings.globalContextChanged()
  assert(settings.detail.stringValue == "Under the dialog", settings.detail.stringValue)
}

/// On the real main thread with a running loop: the controls wait for it.
@MainActor func folderSettingsTests() {
  var done = false
  Task { @MainActor in
    do { try await folderSettingsScenario() } catch { fatalError("\(error)") }
    done = true
  }
  let until = Date().addingTimeInterval(60)
  while !done && Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
  assert(done, "folder settings did not finish")
  print("PASS: an open folder settings window shows newer cloud settings and never saves old values over them")
}
