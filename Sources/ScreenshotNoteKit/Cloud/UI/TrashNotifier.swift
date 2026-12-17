import AppKit
import UserNotifications

/// System notification about a move to the Trash with a Restore action; without permission the message stays in the Cloud window.
final class TrashNotifier: NSObject, UNUserNotificationCenterDelegate {
  static let shared = TrashNotifier()
  func install() {
    let center = UNUserNotificationCenter.current()
    center.delegate = self
    center.setNotificationCategories([
      UNNotificationCategory(
        identifier: "session-trashed",
        actions: [UNNotificationAction(identifier: "restore", title: L("cloud.trash.restore"), options: [])],
        intentIdentifiers: [],
        options: [])
    ])
    CloudFolders.shared.onTrashedQuietly = { record, _ in TrashNotifier.shared.post(record) }
    CloudFolders.shared.onRetained = { topic in TrashNotifier.shared.postRetained(topic) }
  }
  /// Without permission the message in the Cloud window, which sync always adds, is enough.
  func postRetained(_ topic: Topic) {
    let text = LF(
      "cloud.cloudCopyDeletedAfter",
      topic.displayName)
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
      guard granted else { return }
      let content = UNMutableNotificationContent()
      content.title = "Screenshot Note"
      content.body = text
      UNUserNotificationCenter.current().add(
        UNNotificationRequest(identifier: "retention-" + topic.destination.path, content: content, trigger: nil))
    }
  }
  func post(_ record: SessionRecord) {
    let text = LF("cloud.trash.sessionMovedWebTrash", record.title)
    let fallback = LF("cloud.sessionMovedWebTrash", record.title)
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
      guard granted else {
        DispatchQueue.main.async {
          CloudFolders.shared.notify(fallback)
          NotificationCenter.default.post(name: .cloudFoldersChanged, object: nil)
        }
        return
      }
      let content = UNMutableNotificationContent()
      content.title = "Screenshot Note"
      content.body = text
      content.categoryIdentifier = "session-trashed"
      content.userInfo = ["session": record.id]
      UNUserNotificationCenter.current().add(
        UNNotificationRequest(identifier: "trash-" + record.id, content: content, trigger: nil))
    }
  }
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler done: @escaping () -> Void
  ) {
    if response.actionIdentifier == "restore",
      let id = (response.notification.request.content.userInfo["session"] as? String).flatMap(UUID.init(uuidString:))
    {
      Task { @MainActor in await CloudFolders.shared.restoreFromNotification(id) }
    }
    done()
  }
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void
  ) { done([.banner, .list]) }
}
