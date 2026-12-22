import Foundation

/// Rich text put together by paragraphs (R1). Chrome's rich text (contenteditable: Obsidian,
/// Gmail, Notion, Slack…) counts its caret without the line breaks between blocks or its
/// embedded objects, its marker text leaves those breaks out, and its value merges blank lines
/// and shows checkboxes as line breaks: no two of them line up. The caret's own paragraph,
/// read through its text marker, is right in every case, and so are the paragraphs before it,
/// walked back one by one. These are the pure parts: joining, cleaning and walking.
public enum RichText {
    /// U+FFFC, an embedded object (a checkbox, a widget) in marker text.
    public static let object: Character = "\u{FFFC}"

    /// The earlier paragraphs (oldest first) and the caret's paragraph up to the caret, as one text.
    ///
    /// Two units get a line break between them unless one already has it at the junction (a
    /// `<br>` comes as its own "\n" unit) or the line goes on past an object: a checkbox widget ends
    /// Chrome's unit, so `"- ⧈" | " Buy milk"` is one line (`lineContinues`). At the start of a line
    /// (nothing before the caret in its paragraph, something earlier) the text ends with "\n".
    /// Objects are then dropped (`cleaned`).
    public static func join(units: [String], current: String) -> String {
        var text = ""
        for unit in units + [current] where !unit.isEmpty {
            if needsBreak(after: text), unit.first?.isNewline == false { text += "\n" }
            text += unit
        }
        if current.isEmpty, needsBreak(after: text) { text += "\n" }
        return cleaned(text)
    }

    /// The next unit starts a new line after `text`: there's text, it doesn't end with a line
    /// break, and its last line isn't a list marker and a checkbox waiting for the rest of the line.
    private static func needsBreak(after text: String) -> Bool {
        guard let last = text.last, !last.isNewline else { return false }
        return !lineContinues(text)
    }

    /// The text ends with an object on a line that holds nothing else but a list marker ("- ⧈",
    /// "1. ⧈", "⧈"): a task's checkbox, and the line goes on after it. After words ("Buy milk⧈")
    /// the object is a block-level checkbox that Chrome hangs on the end of the line before its own.
    static func lineContinues(_ text: String) -> Bool {
        guard text.last == object else { return false }
        let lineStart = text.lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
        return text[lineStart...].allSatisfy { character in
            character == object || character.isWhitespace || character.isNumber || "-*+•·.)".contains(character)
        }
    }

    /// Without objects. Only the objects go: a space beside one stays, even doubled ("- ⧈ Buy" →
    /// "-  Buy"). Cleaning has to work character by character, so text typed at the caret shows up
    /// unchanged: a space typed right after a checkbox, dropped, would read as a key the app hadn't
    /// drawn (review fix).
    public static func cleaned(_ text: String) -> String {
        guard text.contains(object) else { return text }
        return String(text.filter { $0 != object })
    }

    /// The caret's paragraph from the caret on, if it holds up: the paragraph's whole text must be
    /// the part before the caret and this part. A caret anchored at the very end of a block reads a
    /// wrong "after" (Chrome gives the whole block); then it's empty, as at the end of a line.
    public static func paragraphAfter(before: String, after: String, whole: String) -> String {
        whole == before + after ? after : ""
    }

    /// The paragraph's part before the caret, trusted when the whole paragraph starts with it, or
    /// when the whole can't be read (an empty answer at the end of a block, where the part before
    /// still is the block's text).
    public static func paragraphBeforeHolds(_ before: String, whole: String) -> Bool {
        whole.isEmpty || whole.hasPrefix(before)
    }

    /// The value's text before the caret ends the way the caret's paragraph does (its last 200
    /// characters, objects left out): the check that agreeing counts really mean Chrome's caret
    /// indexes the value, and not a missing line break cancelled out by an object (review fix).
    public static func ends(_ text: String, with paragraph: String) -> Bool {
        let paragraph = cleaned(paragraph)
        let count = min(paragraph.count, 200)
        guard count > 0 else { return true }
        return text.suffix(count) == paragraph.suffix(count)
    }

    /// Earlier paragraphs and the caret's paragraph, as the text before the caret: whole paragraphs,
    /// the oldest dropped only once the text passes `budget + slack`, so its start doesn't move while
    /// you type in the caret's paragraph (the engine reuses its cache from there; R2). Only a caret's
    /// paragraph longer than that on its own is cut, at a word start.
    public static func window(units: [String], current: String, budget: Int, slack: Int) -> (text: String, truncated: Bool) {
        let limit = budget + slack
        var text = join(units: units, current: current)
        var dropped = false
        if text.count > limit, !units.isEmpty {
            // The fewest oldest units to drop so the rest fits, by halving (Q1: it used to join every
            // remaining paragraph again for each one dropped). Dropping units never lengthens the text.
            var low = 1, high = units.count
            var fits: String?
            while low <= high {
                let middle = (low + high) / 2
                let candidate = join(units: Array(units[middle...]), current: current)
                if candidate.count <= limit {
                    fits = candidate
                    high = middle - 1
                } else {
                    low = middle + 1
                }
            }
            text = fits ?? join(units: [], current: current)
            dropped = true
        }
        let (bounded, cut) = bounded(text, limit: limit)
        return (bounded, dropped || cut)
    }

    /// The text before the caret at most `limit` characters long, cut at a line or word start so it
    /// never begins mid-word (as `TextWindow` does for plain fields).
    public static func bounded(_ text: String, limit: Int) -> (text: String, truncated: Bool) {
        guard text.count > limit else { return (text, false) }
        var kept = text.suffix(max(0, limit))
        let dropped = text[..<kept.startIndex].last
        let cutInWord = !(dropped?.isWhitespace ?? true) && !(kept.first?.isWhitespace ?? true)
        if cutInWord, let space = kept.prefix(TextWindow.wordSlack).firstIndex(where: \.isWhitespace) {
            kept = kept[kept.index(after: space)...]
        }
        return (String(kept), true)
    }

    /// The caret's paragraph text after the caret, at most `limit` characters, cut at a word end.
    public static func boundedAfter(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        var kept = text.prefix(max(0, limit))
        let dropped = text[kept.endIndex...].first
        if !(dropped?.isWhitespace ?? true), !(kept.last?.isWhitespace ?? true),
            let space = kept.suffix(TextWindow.wordSlack).lastIndex(where: \.isWhitespace)
        {
            kept = kept[..<space]
        }
        return String(kept)
    }

    /// The characters just before the caret for dictation's spacing (at most `count`): the caret's
    /// paragraph's own, or "\n" at the start of a line with text above, or "" at the very start.
    public static func charactersBeforeCaret(paragraph: String, textAbove: Bool, count: Int) -> String {
        let cleaned = cleaned(paragraph)
        if cleaned.isEmpty { return textAbove ? "\n" : "" }
        return String(cleaned.suffix(count))
    }

    /// The paragraph up to the caret ends with `word` (a misspelled word and what followed it),
    /// with no letter running into it from the left: the only text a spelling fix may Backspace
    /// over, all of it on the caret's own line.
    public static func endsWithWord(_ paragraph: String, word: String) -> Bool {
        let paragraph = cleaned(paragraph)
        guard !word.isEmpty, paragraph.hasSuffix(word) else { return false }
        let rest = paragraph.dropLast(word.count)
        guard let previous = rest.last else { return true }
        return !(previous.isLetter || previous.isNumber || previous == "'" || previous == "’")
    }

    /// How much of Chrome's caret count a text takes: its UTF-16 units, objects left out (the count
    /// leaves them out; a `<br>`'s "\n" counts).
    public static func weight(_ text: String) -> Int {
        text.utf16.count - text.utf16.reduce(0) { $0 + ($1 == 0xFFFC ? 1 : 0) }
    }

    // MARK: - Walking back

    /// The paragraphs before a marker, walked back one by one through two questions to the app.
    /// Generic over the marker so tests drive it with numbers.
    public struct Walk<Marker> {
        /// The start of the paragraph before `marker` (or of its own, when `marker` is inside one);
        /// nil when the app has no answer.
        public var previousStart: (Marker) -> Marker?
        /// The text from one marker to another; nil when the app has no answer.
        public var text: (Marker, Marker) -> String?
        /// Out of time: the walk stops where it is (a busy app answers each question slowly).
        public var expired: () -> Bool
        /// How much of the field a unit takes, in the count `field` is given in: UTF-16 units for the
        /// app's marker count (the default), or `RichText.weight` for its caret count.
        public var weigh: (String) -> Int

        public init(
            previousStart: @escaping (Marker) -> Marker?, text: @escaping (Marker, Marker) -> String?,
            expired: @escaping () -> Bool = { false }, weigh: @escaping (String) -> Int = { $0.utf16.count }
        ) {
            self.previousStart = previousStart
            self.text = text
            self.expired = expired
            self.weigh = weigh
        }

        public struct Result {
            /// Oldest first.
            public var units: [String] = []
            /// The walk got to the field's start (nothing earlier was left out).
            public var reachedStart = false
            /// It ended at the budget, the unit limit or the start; false when an answer failed or time
            /// ran out, and then it isn't kept (the next reading walks again; review fix).
            public var complete = true
            /// Questions asked.
            public var calls = 0
        }

        /// Units before `start` until their text reaches `budget` characters, `limit` units, or the
        /// start (an empty step there: the app hands back the same place).
        /// - Parameter field: how much of the field lies before `start` (in `weigh`'s count). The app
        ///   walks on past the field's start into the page around it (a title, a toolbar); a unit
        ///   heavier than what's left is outside, and the walk ends there.
        public func units(before start: Marker, budget: Int, limit: Int, field: Int? = nil) -> Result {
            var result = Result()
            var newestFirst: [String] = []
            var total = 0
            var marker = start
            var steps = 0
            var left = field
            while total < budget, steps < limit {
                if expired() {
                    result.complete = false
                    break
                }
                if let left, left <= 0 {
                    result.reachedStart = true
                    break
                }
                steps += 1
                result.calls += 1
                guard let previous = previousStart(marker) else {
                    result.reachedStart = true
                    break
                }
                result.calls += 1
                guard let unit = text(previous, marker) else {
                    result.complete = false
                    break
                }
                if unit.isEmpty {
                    // The same place again: the field's start.
                    result.reachedStart = true
                    break
                }
                if let remaining = left {
                    let weight = weigh(unit)
                    guard weight <= remaining else {
                        result.reachedStart = true
                        break
                    }
                    left = remaining - weight
                }
                newestFirst.append(unit)
                total += unit.count
                marker = previous
            }
            if let left, left <= 0 { result.reachedStart = true }
            result.units = newestFirst.reversed()
            return result
        }

        /// Only the unit just before `start` (the cache's check that nothing above changed).
        public func lastUnit(before start: Marker) -> String? {
            guard let previous = previousStart(start) else { return "" }
            return text(previous, start)
        }
    }

    /// Earlier paragraphs kept for a field while you type within one paragraph.
    public struct Cached: Sendable, Equatable {
        public var field: String
        /// Where the caret's paragraph starts in the field (the app's marker count): another paragraph
        /// of the same length, under the same line, is still another paragraph (review fix).
        public var start: Int
        /// The field's length outside the caret's paragraph: typing inside it doesn't change this.
        public var outside: Int
        public var units: [String]
        public var reachedStart: Bool

        public init(field: String, start: Int, outside: Int, units: [String], reachedStart: Bool) {
            self.field = field
            self.start = start
            self.outside = outside
            self.units = units
            self.reachedStart = reachedStart
        }

        /// Still good for a reading of `field` whose caret paragraph starts at `start`, whose length
        /// outside that paragraph is `outside`, and whose unit just before it reads `lastUnit`.
        public func holds(field: String, start: Int, outside: Int, lastUnit: String?) -> Bool {
            self.field == field && self.start == start && self.outside == outside && lastUnit == (units.last ?? "")
        }
    }
}
