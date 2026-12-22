import Foundation

/// The text rules of accepting a suggestion (M3.3): what Tab and the full key take, whether text
/// after the caret blocks a suggestion, and which word the typo guard checks. Pure, so it's tested
/// without a field.
public enum SuggestionText {
    /// Punctuation that trails a word ("meeting," "done." "it's)"); left in the suggestion unless
    /// the rule takes it.
    static func isTrailingPunctuation(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { CharacterSet.punctuationCharacters.contains($0) || CharacterSet.symbols.contains($0) }
    }

    /// What the next-word key takes from `suggestion`: its leading spaces and next word. Trailing
    /// punctuation comes only with `.always`; the space after the word only with `addSpace`, and
    /// only when the word was taken whole. A suggestion that's only punctuation is taken as it is.
    public static func nextWord(of suggestion: String, punctuation: TrailingPunctuation, addSpace: Bool) -> String {
        let leading = suggestion.prefix { $0.isWhitespace && !$0.isNewline }
        let rest = suggestion[leading.endIndex...]
        let token = rest.prefix { !$0.isWhitespace }
        guard !token.isEmpty else { return String(leading) }
        var core = token
        while let last = core.last, isTrailingPunctuation(last) { core = core.dropLast() }
        let takeWhole = punctuation == .always || core.isEmpty
        var taken = String(leading) + String(takeWhole ? token : core)
        if addSpace, takeWhole || core.count == token.count {
            let after = rest[token.endIndex...]
            if let space = after.first, space == " " || space == "\u{00A0}" { taken.append(space) }
        }
        return taken
    }

    /// What the full key takes: everything, except with `.never` the trailing punctuation, which
    /// stays in the suggestion.
    public static func all(of suggestion: String, punctuation: TrailingPunctuation) -> String {
        guard punctuation == .never else { return suggestion }
        var text = Substring(suggestion)
        while let last = text.last, isTrailingPunctuation(last) { text = text.dropLast() }
        // Nothing but punctuation: take it, or the key would do nothing.
        return text.trimmingCharacters(in: .whitespaces).isEmpty ? suggestion : String(text)
    }

    /// Text after the caret on the same line: with "complete inside existing text" off, no suggestion.
    public static func blocksInsideText(after: String) -> Bool {
        for character in after {
            if character.isNewline { return false }
            // Invisible marks an editor leaves at the caret (zero-width spaces, joiners, an embedded
            // object's U+FFFC) aren't text that follows.
            if character.unicodeScalars.allSatisfy({ $0.properties.generalCategory == .format || $0.value == 0xFFFC }) { continue }
            if !character.isWhitespace { return true }
        }
        return false
    }

    /// The word the typo guard checks: the word right before the caret, `partial` while it's still
    /// being typed (no space or punctuation after it yet). Nil for words it never checks: under 3
    /// letters, with digits, or all capitals (acronyms, codes).
    public static func wordToCheck(before: String) -> (word: String, partial: Bool)? {
        var end = before.endIndex
        var partial = true
        // After a finished word: skip the space or punctuation that ended it (not a line break).
        while end > before.startIndex {
            let previous = before[before.index(before: end)]
            if previous.isLetter || previous.isNumber || previous == "'" || previous == "’" { break }
            if previous.isNewline { return nil }
            if previous.isWhitespace || isTrailingPunctuation(previous) {
                partial = false
                end = before.index(before: end)
                continue
            }
            return nil
        }
        var start = end
        while start > before.startIndex {
            let previous = before[before.index(before: start)]
            guard previous.isLetter || previous == "'" || previous == "’" || previous.isNumber else { break }
            start = before.index(before: start)
        }
        let word = before[start..<end].trimmingCharacters(in: CharacterSet(charactersIn: "'’"))
        guard word.count >= 3, !word.contains(where: \.isNumber), word.contains(where: \.isLowercase) else { return nil }
        return (word, partial)
    }

    /// Words in `text`, for statistics.
    public static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }.count
    }

    /// How many leading letters of `reply` repeat the end of the word being typed, judged by
    /// spelling: "tomor" + "rrow" isn't a word but "tomor" + "row" is, so 1; "tomor" + "tomorrow",
    /// 5. Zero when the joined word is fine as it is, or no shorter join is.
    public static func repeatedLetters(
        in reply: String, after before: String, isMisspelled: (String) async -> Bool
    ) async -> Int {
        let word = trailingWordFragment(before)
        let lead = String(reply.prefix { $0.isLetter })
        guard word.count >= 2, !lead.isEmpty, endsMidWord(before) else { return 0 }
        // Any length, up to the whole word: a reply can repeat all of it ("tomor" + "tomorrow").
        let overlaps = (1...min(word.count, lead.count)).filter { lead.lowercased().hasPrefix(word.suffix($0).lowercased()) }
        guard !overlaps.isEmpty, await isMisspelled(word + lead) else { return 0 }
        for k in overlaps.reversed() where !(await isMisspelled(word + String(lead.dropFirst(k)))) {
            return k
        }
        return 0
    }

    /// The letters of the word the caret is in, before the caret ("tomor" in "see you tomor").
    public static func trailingWordFragment(_ before: String) -> String {
        String(before.reversed().prefix { $0.isLetter }.reversed())
    }

    /// The text before the caret ends inside a word (a letter, digit or apostrophe).
    public static func endsMidWord(_ before: String) -> Bool {
        guard let last = before.last else { return false }
        return last.isLetter || last.isNumber || last == "'" || last == "’"
    }
}

/// How long to wait after a key before asking for a suggestion (M3.3): fast typing will likely go
/// on, so a request now would be thrown away; slow typing won't, so ask at once.
public struct AdaptiveDebounce: Sendable, Equatable {
    /// Gaps between keys, newest last.
    public private(set) var gaps: [Double] = []
    private var lastKey: Double?

    static let history = 8
    /// Longer gaps are pauses, not typing speed.
    static let longestGap = 1.0
    /// Below this median gap, typing counts as fast.
    static let fastGap = 0.15
    static let noHistory = 0.04
    static let shortest = 0.02
    static let longest = 0.1

    public init() {}

    public mutating func keystroke(at time: Double) {
        if let lastKey {
            let gap = time - lastKey
            if gap > 0, gap <= Self.longestGap {
                gaps.append(gap)
                if gaps.count > Self.history { gaps.removeFirst(gaps.count - Self.history) }
            }
        }
        lastKey = time
    }

    /// Seconds to wait after the last key.
    public var delay: Double {
        guard !gaps.isEmpty else { return Self.noHistory }
        let sorted = gaps.sorted()
        let median = sorted[sorted.count / 2]
        guard median < Self.fastGap else { return Self.shortest }
        return min(max(median * 0.75, Self.shortest), Self.longest)
    }
}
