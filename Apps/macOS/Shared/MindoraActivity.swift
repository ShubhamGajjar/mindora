import ActivityKit
import AppIntents
import Foundation

// Shared by the app and the Live Activities extension (N2). Plain types only: the extension links
// none of Mindora's libraries.

/// A Live Activity in the menu bar: the notch's top activity, beside the clock.
@available(macOS 27.3, *)
nonisolated struct MindoraActivityAttributes: ActivityAttributes {
    nonisolated struct ContentState: Codable, Hashable, Sendable {
        nonisolated struct Button: Codable, Hashable, Sendable {
            var id: String
            var title: String
            var isPrimary: Bool
        }

        /// The shell activity's ID, which the buttons answer to ("meeting", "call.…", "agent.…").
        var activityID: String
        /// `ActivityKind`'s raw value: "recording", "approval", "summarizing"…
        var kind: String
        var title: String
        var detail: String?
        var badge: String?
        var symbol: String
        /// A recording's start: the system draws the timer, so it needs no update per second.
        var started: Date?
        var warning: String?
        var buttons: [Button]
        /// Other activities waiting under this one.
        var more: Int
    }
}

/// A button on the Live Activity's card: runs in the app, as the notch's buttons do (N2).
@available(macOS 27.3, *)
struct ActivityButtonIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Live Activity button"
    static let isDiscoverable = false

    @Parameter(title: "Activity") var activityID: String
    @Parameter(title: "Button") var buttonID: String

    init() {}

    init(activityID: String, buttonID: String) {
        self.activityID = activityID
        self.buttonID = buttonID
    }

    func perform() async throws -> some IntentResult {
        let (activity, button) = (activityID, buttonID)
        await MainActor.run { ActivityButtons.handler?(activity, button) }
        return .result()
    }
}

/// Where the app hears its Live Activity's buttons; unset in the extension.
@MainActor
enum ActivityButtons {
    static var handler: ((String, String) -> Void)?
}
