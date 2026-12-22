import Foundation
import MindoraCore
import UserNotifications

/// A macOS notification for each call prompt, with Record and Not now, so the question is seen
/// with the pill or with live activity off (M1.1). Not used while the notch shows the prompt.
@MainActor
public final class CallNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let category = "dev.mindora.call"
    /// Called with the call's id and "record" or "dismiss".
    public var onAnswer: ((String, String) -> Void)?
    private var askedForPermission = false

    public override init() {
        super.init()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // One action, so macOS shows it as a button on the notification rather than folding several
        // under "Options": Yes records; Close (macOS's own button, which can't be renamed) is No.
        // The button says what it does (UI7); closing still means not now.
        let record = UNNotificationAction(identifier: "record", title: "Record", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.category, actions: [record], intentIdentifiers: [], options: [.customDismissAction])
        ])
    }

    /// Posts "<title>: record this call?". The first time, macOS asks whether Mindora may notify.
    public func ask(_ call: DetectedCall) {
        Task {
            let center = UNUserNotificationCenter.current()
            if !askedForPermission {
                askedForPermission = true
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
            }
            let content = UNMutableNotificationContent()
            content.title = "Record this call?"
            content.body = [call.event?.title ?? call.title, call.app.name].joined(separator: " · ")
            content.categoryIdentifier = Self.category
            content.userInfo = ["call": call.id]
            try? await center.add(UNNotificationRequest(identifier: call.id, content: content, trigger: nil))
        }
    }

    /// "Call ended: recording stopped and saved", so a stop you didn't press is never a surprise.
    public func stopped(_ call: DetectedCall) {
        Task {
            let content = UNMutableNotificationContent()
            content.title = "Call ended, recording saved"
            content.body = "\(call.title). The summary follows."
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: call.id + ".stopped", content: content, trigger: nil))
        }
    }

    /// Takes the notification away once the call is answered or over.
    public func withdraw(_ callID: String) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [callID])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [callID])
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let callID = response.notification.request.content.userInfo["call"] as? String else { return }
        // Close counts as No; Yes, or a click on the notification itself, records.
        let action = response.actionIdentifier == UNNotificationDismissActionIdentifier ? "dismiss" : "record"
        await MainActor.run { onAnswer?(callID, action) }
    }

    /// Shown even while Mindora is the frontmost app.
    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
