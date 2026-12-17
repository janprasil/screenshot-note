import AppKit
import UserNotifications

final class TrashNotifier: NSObject, UNUserNotificationCenterDelegate {
  static let shared = TrashNotifier()
  func install() {
    let center = UNUserNotificationCenter.current()
    center.delegate = self
    center.setNotificationCategories([
      UNNotificationCategory(
        identifier: "session-trashed",
        actions: [UNNotificationAction(identifier: "restore", title: L("Obnovit"), options: [])], intentIdentifiers: [],
        options: [])
    ])
    CloudFolders.shared.onTrashedQuietly = { record, _ in TrashNotifier.shared.post(record) }
    CloudFolders.shared.onRetained = { topic in TrashNotifier.shared.postRetained(topic) }
  }
  /// Bez povolení stačí zpráva v okně Cloudu, kterou synchronizace přidala vždy.
  func postRetained(_ topic: Topic) {
    let text = LF(
      "Cloudová kopie byla smazána po konci předplatného, místní soubory jsou v koši složky %@ (.trash).",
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
    let text = LF("Relace %@ přesunuta do Koše na webu", record.title)
    let fallback = LF("Relace „%@“ přesunuta do Koše na webu (lze obnovit 30 dní).", record.title)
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
