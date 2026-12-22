import Foundation

/// "So far" during a recording (B5, BMeetingLive): how many lines sound like a decision or a to-do,
/// counted from the words alone, with no model call. Shown live and marked provisional; the
/// summary after the call is what counts.
public enum LiveOutcome {
    public struct Counts: Sendable, Equatable {
        public var decisions: Int
        public var todos: Int

        public init(decisions: Int, todos: Int) {
            self.decisions = decisions
            self.todos = todos
        }
    }

    /// Cues as whole words: "disagreed", "undecided" and "unsettled" aren't decisions; "can you hear
    /// me" isn't a to-do (B5 review).
    static let decisionCues: [[String]] = [
        ["agreed"], ["let's", "go", "with"], ["lets", "go", "with"], ["we'll", "go", "with"], ["we", "will", "go", "with"], ["decided"],
        ["decision", "is"], ["final", "answer"], ["going", "with"], ["settled"], ["approved"], ["sign", "off", "on"], ["go", "ahead", "with"],
        ["tay", "hua"], ["final", "hai"], ["pakka"],
    ]
    static let todoCues: [[String]] = [
        ["i'll", "send"], ["i", "will", "send"], ["i'll", "share"], ["i'll", "follow", "up"], ["will", "follow", "up"], ["can", "you", "send"],
        ["can", "you", "share"], ["could", "you", "send"], ["could", "you", "share"], ["please", "send"], ["please", "share"],
        ["action", "item"], ["action", "items"], ["todo"], ["by", "friday"], ["by", "monday"], ["by", "tuesday"], ["by", "wednesday"],
        ["by", "thursday"], ["by", "tomorrow"], ["by", "eod"], ["end", "of", "day"], ["i'll", "take", "it"], ["i'll", "take", "that"],
        ["bhej", "dunga"], ["bhej", "dungi"], ["kar", "dunga"], ["kar", "dungi"], ["dekh", "lunga"],
    ]
    /// A cue right after one of these doesn't count: "we haven't decided", "not approved".
    static let negations: Set<String> = [
        "not", "no", "never", "haven't", "havent", "hasn't", "hadn't", "didn't", "didnt", "don't", "dont", "isn't", "wasn't", "weren't",
        "won't", "can't", "cant", "cannot", "couldn't", "wouldn't", "shouldn't", "doesn't", "aren't", "nahi", "nahin", "na",
    ]

    /// Lines that sound like a decision, and lines that sound like someone taking something on.
    public static func scan(_ lines: [String]) -> Counts {
        var counts = Counts(decisions: 0, todos: 0)
        for line in lines {
            // Within one clause: "No problem, I'll send it" is a to-do; the "No" is another clause.
            let clauses = line.split(whereSeparator: { ".,;:!?".contains($0) }).map { tokens(String($0)) }
            if clauses.contains(where: { matches($0, decisionCues) }) { counts.decisions += 1 }
            if clauses.contains(where: { matches($0, todoCues) }) { counts.todos += 1 }
        }
        return counts
    }

    /// Lowercased words, apostrophes kept ("we'll"), curly ones made straight.
    static func tokens(_ line: String) -> [String] {
        line.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") })
            .map(String.init)
    }

    static func matches(_ words: [String], _ cues: [[String]]) -> Bool {
        for cue in cues where cue.count <= words.count {
            for start in 0...(words.count - cue.count) {
                // Compared in place, nothing copied (B7 review: it ran on every caption).
                var same = true
                for offset in 0..<cue.count where words[start + offset] != cue[offset] {
                    same = false
                    break
                }
                guard same else { continue }
                var negated = false
                for index in max(0, start - 3)..<start where negations.contains(words[index]) {
                    negated = true
                    break
                }
                if !negated { return true }
            }
        }
        return false
    }
}
