import Foundation
import UserNotifications

/// "Use iPhone mic for Mac apps?" as a notification with Yes / No actions, for when the panel is closed.
/// Official UserNotifications API. Main queue for `onAnswer`.
final class MicQuestionNotifier: NSObject, UNUserNotificationCenterDelegate {
    private static let category = "MIC_QUESTION"
    private static let yesAction = "MIC_YES"
    private static let noAction = "MIC_NO"
    private static let requestID = "mic-question"

    /// true = use the iPhone mic, false = use this Mac's mic.
    var onAnswer: ((Bool) -> Void)?

    /// Registers the category and becomes the delegate. Call once at launch.
    func install() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let yes = UNNotificationAction(identifier: Self.yesAction, title: "Yes, use iPhone mic", options: [])
        let no = UNNotificationAction(identifier: Self.noAction, title: "No, use this Mac's mic", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.category, actions: [yes, no], intentIdentifiers: [], options: []),
        ])
    }

    /// Asks for permission the first time, then posts the question. Silent if the user declined notifications.
    func ask(deviceName: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "Use iPhone mic for Mac apps?"
            content.body = "\(deviceName) is connected. Choose Yes or No."
            content.categoryIdentifier = Self.category
            center.add(UNNotificationRequest(identifier: Self.requestID, content: content, trigger: nil))
        }
    }

    /// Removes the question from Notification Center (answered or session ended).
    func clear() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.requestID])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let answer: Bool?
        switch response.actionIdentifier {
        case Self.yesAction: answer = true
        case Self.noAction: answer = false
        default: answer = nil
        }
        if let answer {
            DispatchQueue.main.async { [weak self] in self?.onAnswer?(answer) }
        }
        completionHandler()
    }
}
