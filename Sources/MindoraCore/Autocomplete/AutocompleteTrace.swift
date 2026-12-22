import Foundation

/// One thing autocomplete did (`autocomplete.trace`), for working out why a suggestion didn't
/// show or Tab did nothing in a given app. Numbers and fixed words only: never the field's text,
/// a suggestion or what was typed.
public struct AutocompleteTraceEvent: Codable, Sendable, Equatable {
    /// Seconds of system uptime.
    public var time: Double
    /// "read", "ask", "reply", "show", "drop", "accept", "fix", "behind", "diverged", "spelling", …
    public var kind: String
    /// Lengths in characters, milliseconds, and 0/1 flags.
    public var numbers: [String: Double]
    /// A fixed word: a reason, a method, a stop reason or a placement.
    public var word: String?
    /// The app's bundle ID, on readings: which app it was, never what's in it.
    public var app: String?

    public init(time: Double, kind: String, numbers: [String: Double] = [:], word: String? = nil, app: String? = nil) {
        self.time = time
        self.kind = kind
        self.numbers = numbers
        self.word = word
        self.app = app
    }
}
