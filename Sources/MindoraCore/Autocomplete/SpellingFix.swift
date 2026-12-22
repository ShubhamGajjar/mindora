import Foundation

// M3.3b: fix spelling as you type. Which word before the caret is checked, which tokens never are,
// how a fix keeps the typed word's capitals, and the plan for swapping it in. Pure, so it's tested
// without a field or a spell checker. See `docs/specs/M3.3b-spelling.md`.

/// The word before the caret that may be misspelled.
public struct SpellingCandidate: Sendable, Equatable {
    /// The word as typed ("Recieve").
    public var word: String
    /// What follows it up to the caret: "" while it's being typed, else the space or punctuation
    /// that ended it (" ", ", ", "."). Kept as it is when the fix goes in.
    public var suffix: String
    /// Still being typed (nothing after it yet).
    public var partial: Bool

    public init(word: String, suffix: String, partial: Bool) {
        self.word = word
        self.suffix = suffix
        self.partial = partial
    }
}

/// How a fix replaces one word: the word and what follows it to the caret, and the fix.
public struct SpellingReplacement: Sendable, Equatable {
    /// The misspelled word, as typed.
    public var word: String
    /// The text between the word and the caret, kept.
    public var suffix: String
    /// The fix, in the word's capitals.
    public var fix: String

    public init(word: String, suffix: String, fix: String) {
        self.word = word
        self.suffix = suffix
        self.fix = fix
    }

    /// Accessibility: the word starts this many UTF-16 units before the caret…
    public var unitsBeforeCaret: Int { (word + suffix).utf16.count }
    /// …and is this long. Only this range is replaced.
    public var wordUnits: Int { word.utf16.count }
    /// Where the caret goes after an Accessibility replacement: past the kept suffix, measured from
    /// the word's start.
    public var caretAfterFix: Int { (fix + suffix).utf16.count }
    /// Keystrokes: Backspace this many times (one per character: a backspace deletes a whole
    /// grapheme in macOS text fields)…
    public var backspaces: Int { (word + suffix).count }
    /// …then type this.
    public var retyped: String { fix + suffix }

    /// The text before the caret still ends with the misspelled word as it was offered: the word,
    /// whole (no letter right before it), then the same suffix. Checked on a fresh reading right
    /// before anything changes; otherwise nothing does.
    public func stillApplies(before: String) -> Bool {
        let tail = word + suffix
        guard !word.isEmpty, before.hasSuffix(tail) else { return false }
        let head = before.dropLast(tail.count)
        guard let previous = head.last else { return true }
        return !(previous.isLetter || previous.isNumber || previous == "'" || previous == "’")
    }
}

public enum SpellingFix {
    /// Letters a word must have before it's checked while still being typed.
    public static let partialMinimum = 3
    /// The longest word checked.
    static let longest = 40

    /// The word before the caret to check, or nil when there's none worth checking:
    /// - right at a boundary (a space or punctuation after it), or still being typed;
    /// - letters only (an inner apostrophe is fine), 2+ letters when finished and
    ///   `partialMinimum`+ while typed;
    /// - not part of a URL, an email address, an @handle or #tag, a path, or code;
    /// - not an ALL-CAPS acronym, nor mixed case inside the word (iPhone, camelCase).
    public static func candidate(before: String) -> SpellingCandidate? {
        var end = before.endIndex
        // Back over what ended the word: spaces and closing punctuation on the same line.
        while end > before.startIndex {
            let previous = before[before.index(before: end)]
            if previous.isLetter || previous.isNumber || previous == "'" || previous == "’" { break }
            if previous.isNewline { return nil }
            guard previous.isWhitespace || SuggestionText.isTrailingPunctuation(previous) else { return nil }
            end = before.index(before: end)
        }
        let suffix = String(before[end...])
        // Only a short tail: one space or a little punctuation, not a paragraph of it.
        guard suffix.count <= 3 else { return nil }
        var start = end
        while start > before.startIndex {
            let previous = before[before.index(before: start)]
            guard previous.isLetter || previous.isNumber || previous == "'" || previous == "’" else { break }
            start = before.index(before: start)
        }
        var word = Substring(before[start..<end])
        // Leading or trailing apostrophes are quotes, not the word.
        while let first = word.first, first == "'" || first == "’" {
            word = word.dropFirst()
            start = before.index(after: start)
        }
        while let last = word.last, last == "'" || last == "’" { word = word.dropLast() }
        let partial = suffix.isEmpty
        guard !word.isEmpty, word.count <= longest, word.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "’" }),
            word.count >= (partial ? partialMinimum : 2)
        else { return nil }
        // The trimmed apostrophe after the word belongs to the suffix.
        let fullSuffix = String(before[before.index(start, offsetBy: word.count)...])
        guard !isSpecialToken(before: before, wordStart: start, wordEnd: before.index(start, offsetBy: word.count)) else { return nil }
        guard !isAcronymOrMixedCase(String(word)) else { return nil }
        return SpellingCandidate(word: String(word), suffix: fullSuffix, partial: partial)
    }

    /// The whitespace-separated token around the word looks like a URL, an address, a handle, a
    /// path or code.
    static func isSpecialToken(before: String, wordStart: String.Index, wordEnd: String.Index) -> Bool {
        var tokenStart = wordStart
        while tokenStart > before.startIndex, !before[before.index(before: tokenStart)].isWhitespace {
            tokenStart = before.index(before: tokenStart)
        }
        let lead = before[tokenStart..<wordStart]
        let tail = before[wordEnd...]
        if lead.contains(where: { "@#/\\_<>{}[]=$`~|*^%+&:.".contains($0) || $0.isNumber }) { return true }
        // Inside the tail (not just a closing mark): "word.com", "word_name", "word/path".
        let trailing = tail.prefix { !$0.isWhitespace }
        let inner = trailing.dropLast(trailing.reversed().prefix { ".,;:!?)\"'’”".contains($0) }.count)
        if inner.contains(where: { !$0.isWhitespace }) { return true }
        return false
    }

    /// ALL CAPS (an acronym, a code), or capitals after the first letter (iPhone, macOS, camelCase).
    static func isAcronymOrMixedCase(_ word: String) -> Bool {
        let letters = word.filter(\.isLetter)
        guard letters.contains(where: \.isLowercase) else { return true }
        return letters.dropFirst().contains(where: \.isUppercase)
    }

    /// A word you've told Mindora about: your custom words (meetings) and your dictation
    /// dictionary's spellings, compared without case.
    public static func isKnown(_ word: String, known: Set<String>) -> Bool {
        known.contains(word.lowercased())
    }

    /// The lowercased words of your custom words and dictionary, for `isKnown`.
    public static func knownWords(customWords: [String], dictionary: [DictionaryEntry]) -> Set<String> {
        var words = Set<String>()
        for phrase in customWords + dictionary.map(\.write) {
            for word in phrase.split(whereSeparator: { !($0.isLetter || $0 == "'" || $0 == "’") }) {
                words.insert(word.lowercased())
            }
        }
        return words
    }

    /// `fix` in the capitals of `word`: Title, UPPER or lower. A fix with its own inner capitals
    /// (a name the checker knows, "McDonald") keeps them unless the word was typed in capitals.
    public static func matchCase(_ fix: String, like word: String) -> String {
        let letters = word.filter(\.isLetter)
        guard let first = letters.first else { return fix }
        if letters.count > 1, letters.allSatisfy(\.isUppercase) { return fix.uppercased() }
        let fixHasInnerCapitals = fix.dropFirst().contains(where: \.isUppercase)
        if first.isUppercase {
            guard let head = fix.first else { return fix }
            return String(head).uppercased() + fix.dropFirst()
        }
        if fixHasInnerCapitals || fix.first?.isUppercase == true {
            // The checker's own capitals ("English", "iPhone"): a proper noun stays as it is.
            return fix
        }
        return fix.lowercased()
    }

    /// The replacement for `candidate` with the checker's `correction`, or nil when there's
    /// nothing to change.
    public static func replacement(for candidate: SpellingCandidate, correction: String) -> SpellingReplacement? {
        let fix = matchCase(correction.trimmingCharacters(in: .whitespacesAndNewlines), like: candidate.word)
        guard !fix.isEmpty, fix != candidate.word, !fix.contains(where: \.isNewline) else { return nil }
        return SpellingReplacement(word: candidate.word, suffix: candidate.suffix, fix: fix)
    }
}

/// Words you dismissed, per field: a dismissed word isn't offered again there.
public struct SpellingDismissals: Sendable, Equatable {
    private var byField: [String: Set<String>] = [:]
    private var order: [String] = []
    /// Fields remembered at most; the oldest are forgotten first.
    static let maxFields = 64

    public init() {}

    public mutating func dismiss(_ word: String, in field: String) {
        if byField[field] == nil {
            order.append(field)
            if order.count > Self.maxFields { byField[order.removeFirst()] = nil }
        }
        byField[field, default: []].insert(word.lowercased())
    }

    public func isDismissed(_ word: String, in field: String) -> Bool {
        byField[field]?.contains(word.lowercased()) ?? false
    }
}

/// Spell-checker verdicts kept by word (R2): the checker runs on the main actor, and while you type
/// the same words come up again and again. The most recent 512; cleared when your words change.
struct SpellingMemo {
    static let limit = 512
    private var verdicts: [String: Bool] = [:]
    private var order: [String] = []

    /// The remembered verdict; a hit becomes the most recent (Q3: least recently used goes first,
    /// as R2 meant, so the words you keep typing stay remembered).
    mutating func verdict(_ word: String, partial: Bool) -> Bool? {
        let key = Self.key(word, partial)
        guard let verdict = verdicts[key] else { return nil }
        if order.last != key, let at = order.lastIndex(of: key) {
            order.remove(at: at)
            order.append(key)
        }
        return verdict
    }

    mutating func remember(_ word: String, partial: Bool, _ verdict: Bool) {
        let key = Self.key(word, partial)
        guard verdicts.updateValue(verdict, forKey: key) == nil else { return }
        order.append(key)
        if order.count > Self.limit { verdicts[order.removeFirst()] = nil }
    }

    var count: Int { verdicts.count }

    private static func key(_ word: String, _ partial: Bool) -> String { (partial ? "p:" : "w:") + word }
}
