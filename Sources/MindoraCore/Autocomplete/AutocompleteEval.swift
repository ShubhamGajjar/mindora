import Foundation

/// R5's offline evaluation: a fixed set of cases, each with the text before the caret, optional
/// conversation above, and the continuations a person would accept. Scored on what decides whether
/// a suggestion is taken: is its first word right (Tab takes it), how much of it matches, and how
/// often there's nothing. The cases are made up; none come from anyone's writing.
public enum AutocompleteEval {
    public struct Case: Codable, Sendable, Equatable {
        /// What kind of writing: "chat", "email", "notes", "punctuation", "midword"…
        public var kind: String
        public var before: String
        /// Acceptable continuations, any of which is right.
        public var expect: [String]
        public var conversation: String?

        public init(kind: String, before: String, expect: [String], conversation: String? = nil) {
            self.kind = kind
            self.before = before
            self.expect = expect
            self.conversation = conversation
        }
    }

    public struct Score: Sendable, Equatable {
        /// The suggestion's first word is the first word of an acceptable continuation.
        public var firstWord: Bool
        /// The longest shared start with an acceptable continuation, as a share of it (0…1).
        public var overlap: Double
        public var empty: Bool
    }

    /// The cases in a JSON Lines file (one case per line; blank lines and `#` comments skipped).
    public static func cases(jsonLines text: String) throws -> [Case] {
        try Eval.jsonLines(text, as: Case.self)
    }

    /// How `suggestion` (what would be shown after `before`) scores against the case.
    public static func score(_ suggestion: String, for item: Case) -> Score {
        let shown = suggestion.trimmingCharacters(in: .newlines)
        guard shown.contains(where: { !$0.isWhitespace }) else { return Score(firstWord: false, overlap: 0, empty: true) }
        let first = firstWord(shown)
        var best = 0.0
        var hit = false
        for expected in item.expect {
            if !first.isEmpty, first == firstWord(expected) { hit = true }
            let shared = sharedStart(normalized(shown), normalized(expected))
            best = max(best, Double(shared) / Double(max(1, normalized(expected).count)))
        }
        return Score(firstWord: hit, overlap: min(1, best), empty: false)
    }

    /// The first word, lowercased, without surrounding punctuation. Text that doesn't start with a
    /// space goes on with the word being typed: its first word is the rest of it ("ary" after "summ").
    static func firstWord(_ text: String) -> String {
        let word = text.drop(while: \.isWhitespace).prefix { !$0.isWhitespace }
        return word.trimmingCharacters(in: .punctuationCharacters.union(.symbols)).lowercased()
    }

    static func normalized(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
    }

    static func sharedStart(_ a: String, _ b: String) -> Int {
        zip(a, b).prefix { $0 == $1 }.count
    }

    /// Totals for a run: first-word rate, mean overlap and empty rate over all cases, and by kind.
    public struct Summary: Sendable, Equatable {
        public var count: Int
        public var firstWordRate: Double
        public var meanOverlap: Double
        public var emptyRate: Double

        public init(_ scores: [Score]) {
            count = scores.count
            let n = Double(max(1, scores.count))
            firstWordRate = Double(scores.filter(\.firstWord).count) / n
            meanOverlap = scores.map(\.overlap).reduce(0, +) / n
            emptyRate = Double(scores.filter(\.empty).count) / n
        }

        public var line: String {
            String(format: "%3d cases · first word %4.0f%% · overlap %4.0f%% · empty %4.0f%%", count, firstWordRate * 100, meanOverlap * 100, emptyRate * 100)
        }
    }
}
