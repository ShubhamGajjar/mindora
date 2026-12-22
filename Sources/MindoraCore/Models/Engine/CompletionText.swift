import Foundation

/// The plain-text and token arithmetic behind autocomplete (M3.1, PLAN.md §8 "Engine"). The engine
/// helper runs it for every completion; it's here, platform-neutral, so the app can use it too, such
/// as M3.3 showing the rest of a suggestion as you type it without a round trip.
public enum CompletionText {
    /// How many leading elements two sequences share: the part of a field's KV cache that a new prompt can keep.
    public static func commonPrefixLength<Element: Equatable>(_ a: [Element], _ b: [Element]) -> Int {
        var count = 0
        let limit = min(a.count, b.count)
        while count < limit, a[count] == b[count] {
            count += 1
        }
        return count
    }

    /// When the text now in the field is the text a suggestion was shown after, plus the start of that
    /// suggestion, the rest of it: what to show without asking the model again. nil when the text went
    /// another way, or nothing but spaces would be left. Compares Unicode scalars, so a typed combining
    /// mark can't hide inside the previous text's last character.
    public static func remainder(of suggestion: String, shownAfter previous: String, now text: String) -> String? {
        let before = Array(previous.unicodeScalars)
        let now = Array(text.unicodeScalars)
        let suggested = Array(suggestion.unicodeScalars)
        guard now.count >= before.count, now.starts(with: before) else { return nil }
        let typed = now[before.count...]
        guard typed.count < suggested.count, suggested.starts(with: typed) else { return nil }
        let rest = suggested[typed.count...]
        guard rest.contains(where: { !$0.properties.isWhitespace }) else { return nil }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: rest)
        return String(scalars)
    }

    /// Whether the caret stands at an open start, where any next word is a guess: an empty field,
    /// the start of a line, or a bare list marker or heading mark. Only there is a suggestion gated
    /// on the first token's confidence (R5a). After a finished sentence it isn't: you want the next
    /// sentence suggested too.
    public static func atOpenStart(_ before: String) -> Bool {
        let line = before.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return true }
        return trimmed.range(of: #"^([-*+]|\d+[.)]|[-*+] \[[ xX]\]|#{1,6}|>)$"#, options: .regularExpression) != nil
    }

    /// Characters of the old text's tail that `typedSince` looks for in the new text.
    static let anchorLength = 256

    /// What's been typed since a reading of `previous`, when the new reading `text` is `previous`
    /// plus more. The reader sends a sliding window (the last N characters, cut to a word), so in a
    /// long field the window's start moves on every key and `text` needn't start with `previous`
    /// (M3.3 review fix): the tail of `previous` is found in `text` instead, and what follows it is
    /// what was typed. nil when the tail isn't there (the text went another way).
    public static func typedSince(_ previous: String, now text: String) -> String? {
        let before = Array(previous.unicodeScalars)
        let now = Array(text.unicodeScalars)
        if now.count >= before.count, now.starts(with: before) {
            return scalarsString(now[before.count...])
        }
        guard before.count >= 16 else { return nil }
        let anchor = Array(before.suffix(anchorLength))
        // The latest place the tail fits: the typed part is short beside the anchor, so it can't hold it.
        var start = now.count - anchor.count
        while start >= 0 {
            if now[start] == anchor[0], now[start..<(start + anchor.count)].elementsEqual(anchor) {
                // What precedes the anchor must also end the window before it (as far as both reach).
                let precedingNew = now[..<start]
                let precedingOld = before[..<(before.count - anchor.count)]
                let overlap = min(precedingNew.count, precedingOld.count)
                guard precedingNew.suffix(overlap).elementsEqual(precedingOld.suffix(overlap)) else { return nil }
                return scalarsString(now[(start + anchor.count)...])
            }
            start -= 1
        }
        return nil
    }

    /// `remainder`, matching the two readings by the end of the earlier one (`typedSince`), so a
    /// sliding window's moving start doesn't hide the suggestion.
    public static func remainder(of suggestion: String, shownAfter previous: String, windowNow text: String) -> String? {
        guard let typed = typedSince(previous, now: text) else { return nil }
        return remainder(of: suggestion, shownAfter: previous, now: previous + typed)
    }

    private static func scalarsString(_ slice: ArraySlice<Unicode.Scalar>) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: slice)
        return String(scalars)
    }

    /// The prompt for the text before the caret. One trailing space is dropped, because tokenizers put
    /// the space at the start of the next word: the model then continues with " word", and
    /// `suggestion(_:droppedSpace:)` takes the space back off. This also keeps the KV cache from the
    /// request before the space was typed.
    public static func prompt(for textBeforeCaret: String) -> (text: String, droppedSpace: Bool) {
        if textBeforeCaret.hasSuffix(" "), !textBeforeCaret.hasSuffix("  ") {
            return (String(textBeforeCaret.dropLast()), true)
        }
        return (textBeforeCaret, false)
    }

    /// What to show for text generated after a prompt from `prompt(for:)`. After a dropped space, a
    /// continuation that doesn't start with a space would glue onto the word before it, so it's empty.
    public static func suggestion(_ generated: String, droppedSpace: Bool) -> String {
        guard droppedSpace else { return generated }
        return generated.hasPrefix(" ") ? String(generated.dropFirst()) : ""
    }

    /// The tokens to decode when the prompt is longer than `budget`: the first `keep` (the BOS token)
    /// stay, and the oldest of the rest are cut in steps of a quarter budget. The cut point moves only
    /// once every step, so while you type the window's start stays put and its cache stays valid.
    /// A budget of 0 or less leaves only the first `keep` (never the whole prompt: that would decode
    /// past the context); callers should refuse such a small budget before asking.
    public static func window<Element>(_ tokens: [Element], budget: Int, keep: Int) -> [Element] {
        let keep = min(max(0, keep), tokens.count)
        let body = tokens.count - keep
        guard budget > 0 else { return Array(tokens[..<keep]) }
        guard body > budget else { return tokens }
        let step = max(1, budget / 4)
        let over = body - budget
        let cut = (over + step - 1) / step * step
        return Array(tokens[..<keep]) + Array(tokens[(keep + cut)...])
    }

    /// UTF-8 bytes as text, leaving out a multi-byte character whose last bytes haven't been generated yet
    /// (a token can end halfway through an emoji or a Devanagari letter).
    public static func decodeUTF8(_ bytes: [UInt8]) -> String {
        var end = bytes.count
        // Find where the last character starts: at most 3 continuation bytes (10xxxxxx) back.
        var start = end - 1
        while start >= 0, end - start <= 4, bytes[start] & 0xC0 == 0x80 {
            start -= 1
        }
        if start >= 0, end - start <= 4 {
            let lead = bytes[start]
            let length = lead < 0x80 ? 1 : lead >> 5 == 0b110 ? 2 : lead >> 4 == 0b1110 ? 3 : lead >> 3 == 0b11110 ? 4 : 1
            if end - start < length {
                end = start
            }
        }
        return String(decoding: bytes[..<end], as: UTF8.self)
    }
}

/// Decides where a suggestion ends (PLAN.md §8: short generations that stop at a phrase boundary).
/// The engine calls `cut` after every generated token, and `finish` when generation stops for any
/// other reason.
public struct CompletionCutter: Sendable {
    public var rules: CompletionStopRules

    /// Characters that end a sentence. The ones after the first four need no space after them.
    private static let terminators: Set<Character> = [".", "!", "?", "…", "।", "。", "！", "？"]
    private static let endsWithoutSpace: Set<Character> = ["。", "！", "？"]
    /// Characters that may follow a terminator and still belong to the sentence: ." or ?) or ’.
    private static let closers: Set<Character> = ["\"", "'", "”", "’", ")", "]", "»"]

    public init(_ rules: CompletionStopRules) {
        self.rules = rules
    }

    /// The suggestion and why it ends, if a rule says to stop in the text generated so far; nil to keep going.
    public func cut(_ text: String) -> (text: String, reason: CompletionStopReason)? {
        var earliest: (end: String.Index, reason: CompletionStopReason)?
        func consider(_ end: String.Index, _ reason: CompletionStopReason) {
            if earliest == nil || end < earliest!.end {
                earliest = (end, reason)
            }
        }
        if rules.newline, let newline = text.firstIndex(where: \.isNewline) {
            consider(newline, .newline)
        }
        for stop in rules.stopStrings where !stop.isEmpty {
            if let range = text.range(of: stop) {
                consider(range.lowerBound, .stopString)
            }
        }
        if rules.sentenceEnd, let end = sentenceEnd(in: text) {
            consider(end, .sentenceEnd)
        }
        if let earliest {
            let kept = String(text[..<earliest.end])
            if let max = rules.maxCharacters, kept.count > max {
                return (Self.trimmed(Self.wordsWithin(text, max)), .maxCharacters)
            }
            return (Self.trimmed(kept), earliest.reason)
        }
        if let max = rules.maxCharacters, text.count > max {
            return (Self.trimmed(Self.wordsWithin(text, max)), .maxCharacters)
        }
        return nil
    }

    /// The suggestion when generation stopped without a rule firing: at the token limit, the end of the
    /// text or a full context. At the token limit, a last word that may be cut off is dropped unless
    /// `lastWordComplete` says the next token starts a new word.
    public func finish(_ text: String, reason: CompletionStopReason, lastWordComplete: Bool = false) -> String {
        var text = text
        if reason == .maxTokens, rules.wholeWords, !lastWordComplete, let last = text.last, last.isLetter || last.isNumber,
           let space = text.lastIndex(where: \.isWhitespace), text[..<space].contains(where: { !$0.isWhitespace }) {
            text = String(text[..<space])
        }
        return Self.trimmed(text)
    }

    /// Where the first sentence ends: just after its terminator and any closing quote or bracket, once a
    /// space follows (so "3.5" and "e.g" mid-word don't count, and the decision waits for the next token).
    func sentenceEnd(in text: String) -> String.Index? {
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            guard Self.terminators.contains(character) else {
                index = text.index(after: index)
                continue
            }
            var end = text.index(after: index)
            while end < text.endIndex, Self.terminators.contains(text[end]) || Self.closers.contains(text[end]) {
                end = text.index(after: end)
            }
            if Self.endsWithoutSpace.contains(character) || (end < text.endIndex && text[end].isWhitespace) {
                return end
            }
            index = end
        }
        return nil
    }

    /// The longest run of whole words in the first `max` characters (all of them if there's no word break).
    private static func wordsWithin(_ text: String, _ max: Int) -> String {
        let head = text.prefix(max + 1)
        if let space = head.lastIndex(where: \.isWhitespace), head[..<space].contains(where: { !$0.isWhitespace }) {
            return String(head[..<space])
        }
        return String(text.prefix(max))
    }

    private static func trimmed(_ text: String) -> String {
        var text = text
        while let last = text.last, last.isWhitespace {
            text.removeLast()
        }
        return text
    }
}
