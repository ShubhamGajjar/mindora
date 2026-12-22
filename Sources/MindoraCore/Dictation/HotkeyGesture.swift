import Foundation

/// How the hotkey starts and stops dictation (M2.1).
public enum DictationMode: String, Codable, Sendable, CaseIterable {
    /// Talk while it's held.
    case hold
    /// Press to start, press again to stop.
    case toggle
    /// A tap toggles; holding longer is push-to-talk.
    case auto

    public var label: String {
        switch self {
        case .hold: "Hold to talk"
        case .toggle: "Press to start and stop"
        case .auto: "Tap to toggle, hold to talk"
        }
    }
}

/// Turns hotkey events into dictation steps (M2.1). Pure: events and the clock in, actions out.
///
/// A modifier hotkey (Right ⌥) is never swallowed, so it may turn out to be part of a shortcut:
/// the microphone starts on key-down (`begin`, so the first word isn't lost), but dictation is
/// only `confirm`ed once it's clearly meant (a tap with nothing else pressed, or a hold); any other
/// input before that `cancel`s silently.
public struct HotkeyGesture: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        /// Start capturing audio, tentatively.
        case begin
        /// It's a dictation: show it.
        case confirm
        /// Stop listening and type what was said.
        case finish
        /// It was a shortcut, or a tap in Hold mode: drop it without a word.
        case cancel
        /// You pressed Esc: drop it and say so.
        case abort
    }

    enum State: Sendable, Equatable {
        case idle
        /// Down, not yet confirmed (since `at`).
        case pressed(at: Double)
        /// Confirmed while held: push-to-talk.
        case holding
        /// Confirmed and latched: a second press stops it.
        case latched
        /// The stopping press is down; its release is ignored.
        case stopping
    }

    public var mode: DictationMode
    /// A modifier hotkey can be part of a shortcut; a key chord or mouse button can't.
    public var isModifier: Bool
    /// Shorter than this is a tap; longer is a hold.
    public var tapLimit: Double
    private(set) var state = State.idle

    public init(mode: DictationMode, isModifier: Bool, tapLimit: Double = 0.3) {
        self.mode = mode
        self.isModifier = isModifier
        self.tapLimit = tapLimit
    }

    /// Whether a dictation is underway (audio running).
    public var isActive: Bool { state != .idle }

    /// Held down as push-to-talk: letting go finishes it.
    public var isHolding: Bool {
        switch state {
        case .holding: true
        case .pressed: mode == .hold
        default: false
        }
    }

    /// Back to idle, when the session ended some other way (an error, a time limit).
    public mutating func reset() { state = .idle }

    public mutating func handle(_ event: HotkeyEvent) -> [Action] {
        switch (event, state) {
        case (.escape, .idle):
            return []
        case (.escape, _):
            state = .idle
            return [.abort]

        case (.pressed(let at), .idle):
            // A key chord or button can't be a shortcut: Hold and Toggle start for sure at once.
            if !isModifier, mode != .auto {
                state = mode == .hold ? .holding : .latched
                return [.begin, .confirm]
            }
            state = .pressed(at: at)
            return [.begin]
        case (.pressed, .latched):
            state = .stopping
            return [.finish]
        case (.pressed, _):
            return []  // A repeat or a stray second down.

        case (.released(let at), .pressed(let since)):
            let tap = at - since < tapLimit
            switch mode {
            case .hold:
                state = .idle
                return [.cancel]  // Too short to be meant.
            case .toggle:
                state = .latched
                return [.confirm]
            case .auto:
                if tap {
                    state = .latched
                    return [.confirm]
                }
                // Held past the limit without a tick confirming it: it was a hold; finish it.
                state = .idle
                return [.confirm, .finish]
            }
        case (.released, .holding):
            state = .idle
            return [.finish]
        case (.released, .stopping):
            state = .idle
            return []
        case (.released, _):
            return []

        case (.otherInput, .pressed):
            // Right ⌥ + E: an accented letter, not a dictation.
            state = .idle
            return [.cancel]
        case (.otherInput, .holding):
            // Typing while holding a modifier is a shortcut, however slowly it began.
            if isModifier {
                state = .idle
                return [.cancel]
            }
            return []
        case (.otherInput, _):
            return []  // Typing while a latched dictation runs is fine.
        }
    }

    /// Called often while the key is down: a hold past the tap limit becomes push-to-talk.
    public mutating func tick(now: Double) -> [Action] {
        guard case .pressed(let since) = state, now - since >= tapLimit else { return [] }
        switch mode {
        case .hold, .auto:
            state = .holding
            return [.confirm]
        case .toggle:
            return []  // Toggle confirms on release.
        }
    }
}
