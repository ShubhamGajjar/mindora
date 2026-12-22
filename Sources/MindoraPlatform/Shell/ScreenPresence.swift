import AppKit
import Foundation
import Synchronization

/// Whether someone is at the screen: awake, unlocked and in this user's session (Q1). Background
/// watchers pause while not, instead of polling a locked or sleeping Mac.
public enum ScreenPresence {
    /// `true` first, then each change, for as long as it's iterated.
    public static func changes() -> AsyncStream<Bool> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            continuation.yield(true)
            let away = Mutex<Set<String>>([])
            let workspace = NSWorkspace.shared.notificationCenter
            let distributed = DistributedNotificationCenter.default()
            func observe(_ center: NotificationCenter, _ name: Notification.Name, reason: String, isAway: Bool) -> Observer {
                let token = center.addObserver(forName: name, object: nil, queue: nil) { _ in
                    let change = away.withLock { reasons -> Bool? in
                        let wasPresent = reasons.isEmpty
                        if isAway { reasons.insert(reason) } else { reasons.remove(reason) }
                        return reasons.isEmpty == wasPresent ? nil : reasons.isEmpty
                    }
                    if let change { continuation.yield(change) }
                }
                return Observer(center: center, token: token)
            }
            let observers = [
                observe(workspace, NSWorkspace.screensDidSleepNotification, reason: "asleep", isAway: true),
                observe(workspace, NSWorkspace.screensDidWakeNotification, reason: "asleep", isAway: false),
                observe(workspace, NSWorkspace.sessionDidResignActiveNotification, reason: "session", isAway: true),
                observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification, reason: "session", isAway: false),
                observe(distributed, Notification.Name("com.apple.screenIsLocked"), reason: "locked", isAway: true),
                observe(distributed, Notification.Name("com.apple.screenIsUnlocked"), reason: "locked", isAway: false),
            ]
            continuation.onTermination = { _ in observers.forEach { $0.remove() } }
        }
    }

    /// A notification token and its center, removed when the stream ends.
    private struct Observer: @unchecked Sendable {
        // @unchecked: the token is only passed back to its center.
        let center: NotificationCenter
        let token: any NSObjectProtocol
        func remove() { center.removeObserver(token) }
    }
}
