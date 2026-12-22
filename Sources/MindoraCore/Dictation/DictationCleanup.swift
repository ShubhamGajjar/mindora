import Foundation

/// The fixes made to dictated text in code, before any model (M2.2): fillers ("um", "uh", "you
/// know" said as a filler) go, a short word said twice in a stumble ("the the") is said once, and
/// the spoken commands "new line" and "new paragraph" become line breaks. Everything else stays
/// as it was heard. They're cheap and certain, so they apply even when no model is asked, and a
/// model's answer that can't be trusted falls back to them.
public enum DictationCleanup {
    /// All of the fixes, in order.
    public static func cheapFixes(_ text: String) -> String {
        tidyingSpaces(applyingSpokenCommands(collapsingRepeats(removingFillers(text))))
    }

    // MARK: Pieces

    /// A word (letters, marks and digits, with ' or - inside: "don't", "uh-huh"), a run of
    /// whitespace, or any other single character. Joined back, the pieces are the text.
    struct Piece: Equatable {
        enum Kind { case word, space, mark }
        var kind: Kind
        var text: String

        var lower: String { text.lowercased().replacingOccurrences(of: "’", with: "'") }
        var isLineBreak: Bool { kind == .space && text.contains(where: \.isNewline) }
        /// Spaces within a line.
        var isGap: Bool { kind == .space && !isLineBreak }
    }

    static func pieces(_ text: String) -> [Piece] {
        let characters = Array(text)
        var result: [Piece] = []
        var i = 0
        while i < characters.count {
            var j = i + 1
            if isWordCharacter(characters[i]) {
                while j < characters.count {
                    if isWordCharacter(characters[j]) {
                        j += 1
                    } else if "'’-".contains(characters[j]), j + 1 < characters.count, isWordCharacter(characters[j + 1]) {
                        j += 2
                    } else {
                        break
                    }
                }
                result.append(Piece(kind: .word, text: String(characters[i..<j])))
            } else if characters[i].isWhitespace {
                while j < characters.count, characters[j].isWhitespace { j += 1 }
                result.append(Piece(kind: .space, text: String(characters[i..<j])))
            } else {
                result.append(Piece(kind: .mark, text: String(characters[i])))
            }
            i = j
        }
        return result
    }

    /// Letters and digits in any script, with their combining marks (Devanagari vowel signs).
    static func isWordCharacter(_ character: Character) -> Bool {
        if character.isLetter || character.isNumber { return true }
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: return true
        default: return scalar.properties.isAlphabetic
        }
    }

    static func joined(_ pieces: [Piece]) -> String { pieces.map(\.text).joined() }

    // MARK: Fillers

    /// Sounds that only fill a pause. "like" isn't one: it's too often meant.
    static let fillers: Set<String> = ["um", "umm", "ummm", "uh", "uhh", "uhhh", "uhm", "uhmm", "erm", "er", "hm", "hmm", "hmmm"]

    /// Words a sentence can't pause after, so a comma left after one by a removed filler was only
    /// the hesitation: "I was, um, thinking" → "I was thinking", but "So, um, I think" → "So, I think".
    static let joiners: Set<String> = [
        "a", "an", "the", "to", "of", "and", "but", "or", "i", "we", "you", "they", "he", "she", "it", "my", "your", "our",
        "their", "his", "her", "its", "this", "these", "those", "in", "on", "at", "for", "with", "from", "by", "about", "is",
        "are", "was", "were", "am", "be", "been", "have", "has", "had", "do", "does", "did", "can", "could", "would",
        "should", "will", "may", "might", "must", "just", "really", "very", "if", "i'm", "it's", "we're", "you're",
        "they're", "he's", "she's", "i've", "we've", "i'll", "we'll", "i'd", "we'd", "don't", "can't", "won't", "didn't",
        "isn't", "wasn't", "think", "thought", "guess", "want", "wanted", "need", "needed", "hope", "feel", "believe",
    ]

    static func isFiller(_ word: String) -> Bool {
        // In capitals it's an acronym (ER, UM), not a hesitation.
        if word.count > 1, word == word.uppercased() { return false }
        return fillers.contains(word.lowercased())
    }

    static func removingFillers(_ text: String) -> String {
        var p = pieces(text)
        var i = 0
        while i < p.count {
            if let length = fillerLength(p, at: i), removeFiller(&p, at: i, length: length) { continue }
            i += 1
        }
        return joined(p)
    }

    /// The pieces the filler starting at `i` spans: 1, or 3 for "you know".
    static func fillerLength(_ p: [Piece], at i: Int) -> Int? {
        // A filler stands on its own: at the start, or after a space (not "user.er").
        guard p[i].kind == .word, i == 0 || p[i - 1].kind == .space else { return nil }
        if isFiller(p[i].text) { return 1 }
        if p[i].lower == "you", i + 2 < p.count, p[i + 1].isGap, p[i + 2].kind == .word, p[i + 2].lower == "know" { return 3 }
        return nil
    }

    /// Removes the filler at `i` with the punctuation that went with it. False when it stays
    /// ("you know" meant as words, or followed by something unusual).
    static func removeFiller(_ p: inout [Piece], at i: Int, length: Int) -> Bool {
        let end = i + length
        var markEnd = end
        while markEnd < p.count, p[markEnd].kind == .mark { markEnd += 1 }
        let marks = p[end..<markEnd].map(\.text).joined()
        guard marks.allSatisfy({ ",.!?…;:-—–".contains($0) }) else { return false }

        // What's before it on the same line, past one space; none at the start of a line.
        var before: Int?
        if i >= 2, p[i - 1].isGap { before = i - 2 }
        let sentenceStart = before.map { ".!?".contains(p[$0].text) } ?? true
        let lineEnd = markEnd == p.count || p[markEnd...].allSatisfy { $0.kind == .space } || p[markEnd].isLineBreak
        let commaBefore = before.map { p[$0].text == "," } ?? false
        // A stop ends the sentence; an ellipsis is only a trailing-off.
        let stop = marks.first { ".!?;:".contains($0) }.map(String.init)
        let ellipsis = marks.hasPrefix("..") || marks.contains("…")

        if length == 3 {
            // "You know, I think…" and "It was, you know, fine" are fillers; "Do you know where…",
            // "If you know, call" and "you know what I mean" aren't.
            let afterOK = marks.hasPrefix(",") || (stop != nil && !ellipsis) || (marks.isEmpty && lineEnd)
            guard afterOK, sentenceStart || commaBefore else { return false }
        }

        if var stop, !ellipsis, !sentenceStart {
            // "go, uh." → "go.": the stop stays; the filler and the comma or space before it go.
            if length == 3, stop == "?" { stop = "." }  // "It's hard, you know?" → "It's hard."
            p.replaceSubrange((commaBefore ? before! : i - 1)..<markEnd, with: [Piece(kind: .mark, text: stop)])
            return true
        }
        let capitalized = p[i].text.first?.isUppercase == true
        if stop != nil, !ellipsis {
            // "Yes. Um. Okay." → "Yes. Okay.": the filler was a sentence of its own.
            let to = markEnd < p.count && p[markEnd].isGap ? markEnd + 1 : markEnd
            p.removeSubrange(i..<to)
            if capitalized { capitalize(&p, at: i) }
            return true
        }
        if commaBefore, let before, lineEnd || (before >= 1 && p[before - 1].kind == .word && joiners.contains(p[before - 1].lower)) {
            // "go, uh" → "go"; "I was, um, thinking" → "I was thinking".
            p.removeSubrange(before..<markEnd)
            return true
        }
        // Inside a sentence: it goes with the commas, dots or dashes after it, and one space.
        var from = i
        var to = markEnd
        if to < p.count, p[to].isGap {
            to += 1
        } else if i > 0, p[i - 1].isGap {
            from = i - 1
        }
        p.removeSubrange(from..<to)
        // "Um, we should" → "We should".
        if sentenceStart, capitalized { capitalize(&p, at: from) }
        return true
    }

    /// The sentence's capital moves to the word that now starts it.
    static func capitalize(_ p: inout [Piece], at index: Int) {
        guard index < p.count, p[index].kind == .word, let first = p[index].text.first, first.isLowercase else { return }
        p[index].text = first.uppercased() + p[index].text.dropFirst()
    }

    // MARK: Repeated words

    /// Short words a speaker stumbles on. Content words aren't collapsed, and nor are words that are
    /// often meant twice ("that that", "had had", "very very", "bye bye", Hindi "jaldi jaldi").
    static let stumbles: Set<String> = [
        "a", "an", "the", "i", "to", "and", "of", "in", "at", "it", "we", "you", "he", "she", "they", "but", "or", "for",
        "with", "my", "our", "your", "his", "their", "this", "these", "those", "would", "should", "could", "was", "were",
        "are", "am", "be", "if", "just", "as", "from", "about", "me", "us", "them", "then", "what", "when", "where", "which",
        "who", "how", "why", "do", "does", "did", "have", "has", "not", "i'm", "it's", "we're", "you're", "they're", "i'll",
        "we'll", "don't", "i've", "we've", "there's",
    ]

    /// "the the report" → "the report", "I, I think" → "I think".
    static func collapsingRepeats(_ text: String) -> String {
        var p = pieces(text)
        var i = 0
        while i < p.count {
            guard p[i].kind == .word, stumbles.contains(p[i].lower) else {
                i += 1
                continue
            }
            var gap = i + 1
            if gap < p.count, p[gap].text == "," { gap += 1 }
            guard gap + 1 < p.count, p[gap].isGap, p[gap + 1].kind == .word, p[gap + 1].lower == p[i].lower else {
                i += 1
                continue
            }
            p.removeSubrange((i + 1)...(gap + 1))  // Keeps the first, with its capital.
        }
        return joined(p)
    }

    // MARK: Spoken commands

    /// A word before "new line" that makes it a noun, not the command: "add a new line".
    static let determiners: Set<String> = [
        "a", "an", "the", "this", "that", "another", "each", "every", "per", "one", "no", "any", "some", "my", "your", "its",
        "our", "their", "his", "her", "which", "what", "first", "last", "next", "extra", "blank", "empty",
    ]
    /// A word after it that does the same: "the new line character", "new line of code".
    static let nounFollowers: Set<String> = [
        "character", "characters", "char", "chars", "break", "breaks", "feed", "feeds", "symbol", "symbols", "separator",
        "separators", "delimiter", "delimiters", "of", "is", "was", "are",
    ]

    /// "new line" → a line break, "new paragraph" → an empty line between; the spaces and the
    /// punctuation recognition put around the command go ("Thanks. New line. Bye." → "Thanks.\nBye.").
    static func applyingSpokenCommands(_ text: String) -> String {
        var p = pieces(text)
        var i = 0
        while i < p.count {
            guard p[i].kind == .word else {
                i += 1
                continue
            }
            var end: Int?
            var lineBreak = "\n"
            if p[i].lower == "newline" || p[i].lower == "new-line" {
                end = i + 1
            } else if p[i].lower == "new", i + 2 < p.count, p[i + 1].isGap, p[i + 2].kind == .word {
                if p[i + 2].lower == "line" { end = i + 3 }
                if p[i + 2].lower == "paragraph" {
                    end = i + 3
                    lineBreak = "\n\n"
                }
            }
            guard let end else {
                i += 1
                continue
            }
            let previous = i >= 2 && p[i - 1].isGap && p[i - 2].kind == .word ? p[i - 2].lower : nil
            let next = end + 1 < p.count && p[end].isGap && p[end + 1].kind == .word ? p[end + 1].lower : nil
            if previous.map(determiners.contains) == true || next.map(nounFollowers.contains) == true {
                i = end
                continue
            }
            var stop = end
            while stop < p.count, p[stop].kind == .mark, ",.;:!?…".contains(p[stop].text) { stop += 1 }
            if stop < p.count, p[stop].kind == .space { stop += 1 }
            let after = stop > end && p[stop - 1].kind == .space ? p[stop - 1].text.filter(\.isNewline) : ""
            var from = i
            var kept = ""
            if i > 0, p[i - 1].kind == .space {
                from = i - 1
                kept = String(p[i - 1].text.filter(\.isNewline))
            }
            p.replaceSubrange(from..<stop, with: [Piece(kind: .space, text: kept + lineBreak + String(after))])
            i = from + 1
        }
        return joined(p)
    }

    // MARK: Spacing

    /// Spaces after removals: runs become one space, spaces around line breaks go, no space before
    /// a comma or a stop, no comma right before another stop, none at either end (line breaks stay).
    static func tidyingSpaces(_ text: String) -> String {
        var p = pieces(text)
        for k in p.indices where p[k].kind == .space {
            p[k].text = p[k].isLineBreak ? String(p[k].text.filter(\.isNewline)) : " "
        }
        var k = 0
        while k < p.count {
            let piece = p[k]
            if piece.kind == .mark, ",.!?;:…".contains(piece.text), k > 0, p[k - 1].isGap,
                k + 1 == p.count || p[k + 1].kind == .space
            {
                p.remove(at: k - 1)  // "go ." → "go."
                k -= 1
                continue
            }
            if piece.text == ",", let next = (k + 1..<p.count).first(where: { !p[$0].isGap }), p[next].kind == .mark,
                ",.!?;:".contains(p[next].text)
            {
                p.removeSubrange(k..<next)  // ", ." → "."
                continue
            }
            k += 1
        }
        if let first = p.first, first.isGap { p.removeFirst() }
        if let last = p.last, last.isGap { p.removeLast() }
        return joined(p)
    }
}
