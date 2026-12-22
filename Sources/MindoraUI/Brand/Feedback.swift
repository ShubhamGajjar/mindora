import AppKit
import Foundation

/// Haptics at commit points only (B1, rule 4): when something is decided, never for navigation or
/// hovering. Each fires on the same frame as the visual it confirms (`performanceTime: .now`), and
/// only a Force Touch trackpad under your finger feels it; elsewhere it does nothing.
@MainActor
public enum Feedback {
    public enum Moment: Sendable, CaseIterable {
        /// A hub tab's bubble crossing a tab.
        case tabCrossed
        /// Accept all, Allow, Undo, Turn off, Turn back on: a decision.
        case decided
        /// Recording starts or stops.
        case recording
        /// A to-do ticked, a key recorded: something small that took.
        case tick
        /// A permission came through.
        case granted
    }

    /// The pattern for each moment: a crisp alignment tick for crossings and small confirmations,
    /// the generic tap for decisions.
    nonisolated static func pattern(for moment: Moment) -> NSHapticFeedbackManager.FeedbackPattern {
        switch moment {
        case .tabCrossed, .tick: .alignment
        case .decided, .recording, .granted: .generic
        }
    }

    public static func commit(_ moment: Moment) {
        NSHapticFeedbackManager.defaultPerformer.perform(pattern(for: moment), performanceTime: .now)
    }
}
