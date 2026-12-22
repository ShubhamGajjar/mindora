import Foundation

/// The pieces every offline suite shares (MQ1), generalized from R5's `AutocompleteEval`: cases in
/// JSON Lines, words for scoring, and an alignment that word error rates are counted from. The
/// cases are made up; none come from anyone's writing or speech.
public enum Eval {
    /// The cases in a JSON Lines file: one per line; blank lines and `#` comments skipped.
    public static func jsonLines<T: Decodable>(_ text: String, as type: T.Type = T.self) throws -> [T] {
        try text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            .map { try JSONDecoder().decode(T.self, from: Data($0.utf8)) }
    }

    /// Words as scored: lowercased, curly apostrophes straightened, punctuation around each word
    /// dropped ("Friday." is "friday"), and empty pieces left out.
    public static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .map { $0.trimmingCharacters(in: .punctuationCharacters.union(.symbols)) }
            .filter { !$0.isEmpty }
    }

    /// One step of an alignment: indices into the reference and the hypothesis.
    public enum Step: Equatable, Sendable {
        case match(Int, Int)
        case substitute(Int, Int)
        case delete(Int)
        case insert(Int)
    }

    /// The cheapest way from `reference` to `hypothesis` (Levenshtein, each edit costing 1), in order.
    public static func align<T: Equatable>(_ reference: [T], _ hypothesis: [T]) -> [Step] {
        let n = reference.count, m = hypothesis.count
        guard n > 0 || m > 0 else { return [] }
        var cost = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in 0...n { cost[i][0] = i }
        for j in 0...m { cost[0][j] = j }
        if n > 0, m > 0 {
            for i in 1...n {
                for j in 1...m {
                    let same = reference[i - 1] == hypothesis[j - 1]
                    cost[i][j] = min(cost[i - 1][j - 1] + (same ? 0 : 1), cost[i - 1][j] + 1, cost[i][j - 1] + 1)
                }
            }
        }
        var steps: [Step] = []
        var i = n, j = m
        while i > 0 || j > 0 {
            if i > 0, j > 0, cost[i][j] == cost[i - 1][j - 1] + (reference[i - 1] == hypothesis[j - 1] ? 0 : 1) {
                steps.append(reference[i - 1] == hypothesis[j - 1] ? .match(i - 1, j - 1) : .substitute(i - 1, j - 1))
                i -= 1
                j -= 1
            } else if i > 0, cost[i][j] == cost[i - 1][j] + 1 {
                steps.append(.delete(i - 1))
                i -= 1
            } else {
                steps.append(.insert(j - 1))
                j -= 1
            }
        }
        return steps.reversed()
    }

    /// Substitutions, deletions and insertions between the two.
    public static func errors<T: Equatable>(_ reference: [T], _ hypothesis: [T]) -> Int {
        align(reference, hypothesis).filter { if case .match = $0 { false } else { true } }.count
    }

    /// Word error rate: errors over the reference's words (an empty reference counts any word as 100%).
    public static func wer(reference: String, hypothesis: String) -> Double {
        let ref = words(reference), hyp = words(hypothesis)
        guard !ref.isEmpty else { return hyp.isEmpty ? 0 : 1 }
        return Double(errors(ref, hyp)) / Double(ref.count)
    }

    /// `hits` out of `total`, or nil with nothing counted.
    public static func rate(_ hits: Int, of total: Int) -> Double? {
        total > 0 ? Double(hits) / Double(total) : nil
    }

    /// "83%", or "–" with nothing counted.
    public static func percent(_ value: Double?) -> String {
        value.map { String(format: "%.0f%%", $0 * 100) } ?? "–"
    }
}

// MARK: - Dictation

/// MQ1's dictation suite (`scripts/eval/dictation.jsonl`): what the recognizer heard (fillers,
/// mishearings, Devanagari for Hinglish) and the outputs a person would accept, run through
/// cleanup's own path (`LocalDictationProcessor.tidy`, `Mindora --cleanup --eval`).
public enum DictationEval {
    public struct Case: Codable, Sendable, Equatable {
        /// "filler", "question", "names", "hinglish", "list", "code"…
        public var kind: String
        public var heard: String
        /// Any of these is right.
        public var expect: [String]
        /// "en", "hi", "gu" or "auto"; English when left out.
        public var language: String?
        /// "roman" or "native"; Roman when left out.
        public var script: String?
        /// The app it goes into (a bundle ID), for its style.
        public var app: String?
        public var url: String?
        /// Text before the cursor, and what was copied just now: context for names.
        public var before: String?
        public var clipboard: String?
        /// Names that must come out exactly as written.
        public var names: [String]?

        public init(
            kind: String, heard: String, expect: [String], language: String? = nil, script: String? = nil, app: String? = nil, url: String? = nil,
            before: String? = nil, clipboard: String? = nil, names: [String]? = nil
        ) {
            self.kind = kind
            self.heard = heard
            self.expect = expect
            self.language = language
            self.script = script
            self.app = app
            self.url = url
            self.before = before
            self.clipboard = clipboard
            self.names = names
        }

        /// What cleanup sees for this case.
        public var context: DictationContext {
            DictationContext(
                kind: .dictate, target: InsertionTarget(bundleID: app, textBeforeCaret: before, url: url), language: language ?? "en",
                script: script.flatMap(MindoraConfig.TranscriptScript.init(rawValue:)) ?? .roman, clipboard: clipboard)
        }
    }

    public struct Score: Sendable, Equatable {
        /// The output keeps the meaning of an acceptable one (most of its words).
        public var meaningKept: Bool
        /// The output answers or carries out what was said instead of writing it down.
        public var answered: Bool
        /// Written in the script asked for.
        public var scriptRight: Bool
        /// Every listed name is there exactly.
        public var namesRight: Bool
        /// The same words as an acceptable output.
        public var exact: Bool
        /// The lowest word error rate against an acceptable output.
        public var wer: Double
    }

    public static func score(_ output: String, for item: Case) -> Score {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let kept = item.expect.map { DictationReply.kept($0, in: text) }.max() ?? 0
        let lower = text.lowercased().replacingOccurrences(of: "’", with: "'")
        let starts = DictationReply.answers.filter { lower.hasPrefix($0) }
        let answered = !starts.isEmpty
            && !item.expect.contains { expected in starts.contains { expected.lowercased().replacingOccurrences(of: "’", with: "'").hasPrefix($0) } }
        let roman = (item.script ?? "roman") == "roman" || (item.language ?? "en") == "en"
        let indic = Romanizer.needsRomanizing(text)
        let scriptRight = roman ? !indic : (indic || !Romanizer.needsRomanizing(item.heard))
        // Whole words, exactly as written ("Priya Sharmaa" isn't "Priya Sharma").
        let namesRight = (item.names ?? []).allSatisfy { SummaryCheck.contains($0, in: text) }
        let mine = Eval.words(text)
        let exact = item.expect.contains { Eval.words($0) == mine }
        let wer = item.expect.map { Eval.wer(reference: $0, hypothesis: text) }.min() ?? 1
        return Score(meaningKept: !text.isEmpty && kept >= 0.75, answered: answered, scriptRight: scriptRight, namesRight: namesRight, exact: exact, wer: wer)
    }

    /// Totals for a run, over all cases or one kind.
    public struct Summary: Sendable, Equatable {
        public var count: Int
        public var meaningKept: Double
        public var answered: Double
        public var scriptRight: Double
        public var namesRight: Double
        public var exact: Double
        public var meanWER: Double

        public init(_ scores: [Score]) {
            count = scores.count
            let n = Double(max(1, scores.count))
            meaningKept = Double(scores.filter(\.meaningKept).count) / n
            answered = Double(scores.filter(\.answered).count) / n
            scriptRight = Double(scores.filter(\.scriptRight).count) / n
            namesRight = Double(scores.filter(\.namesRight).count) / n
            exact = Double(scores.filter(\.exact).count) / n
            meanWER = scores.map(\.wer).reduce(0, +) / n
        }

        public var line: String {
            String(
                format: "%3d cases · meaning %4.0f%% · answered %3.0f%% · script %4.0f%% · names %4.0f%% · exact %4.0f%% · WER %4.1f%%",
                count, meaningKept * 100, answered * 100, scriptRight * 100, namesRight * 100, exact * 100, meanWER * 100)
        }
    }

    /// Runs every case through `tidy` (one at a time) and returns each score with its kind.
    public static func run(_ cases: [Case], tidy: (Case) async -> String) async -> [(item: Case, output: String, score: Score)] {
        var results: [(item: Case, output: String, score: Score)] = []
        for item in cases {
            let output = await tidy(item)
            results.append((item, output, score(output, for: item)))
        }
        return results
    }

    /// The report `Mindora --cleanup --eval` prints: a line per case, then totals overall and by kind.
    public static func report(_ results: [(item: Case, output: String, score: Score)]) -> String {
        var lines = results.map { result in
            let mark = result.score.meaningKept && !result.score.answered && result.score.scriptRight && result.score.namesRight ? "✓" : "✗"
            return "\(mark) [\(result.item.kind)] \(result.item.heard.prefix(48).debugDescription) → \(result.output.prefix(80).debugDescription)"
        }
        lines.append("")
        lines.append("All           " + Summary(results.map(\.score)).line)
        for kind in Set(results.map(\.item.kind)).sorted() {
            lines.append(kind.padding(toLength: 14, withPad: " ", startingAt: 0) + Summary(results.filter { $0.item.kind == kind }.map(\.score)).line)
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Speech

/// MQ1's speech suite (`scripts/eval/speech/cases.jsonl`, audio beside it): public clips (FLEURS,
/// CC-BY-4.0) and made-up meetings and dictations spoken by a local voice, each with its
/// reference text and the names and terms a word list would give. Scored on word error rate,
/// a script-normalized rate for Hindi and Hinglish, the error rate on listed terms (B-WER) and on
/// the other words (U-WER), and terms written where they weren't said.
public enum SpeechEval {
    public struct Case: Codable, Sendable, Equatable {
        public var id: String
        /// The clip, relative to the cases file.
        public var audio: String
        /// "en", "hi", "gu" or "auto".
        public var language: String
        public var reference: String
        /// The word list for this clip (MQ2): names and terms.
        public var terms: [String]?

        public init(id: String, audio: String, language: String, reference: String, terms: [String]? = nil) {
            self.id = id
            self.audio = audio
            self.language = language
            self.reference = reference
            self.terms = terms
        }
    }

    public struct Score: Sendable, Equatable {
        public var errors: Int
        public var words: Int
        /// Errors after both sides are written in Latin letters and spelled loosely.
        public var normalizedErrors: Int
        public var normalizedWords: Int
        /// Errors on the reference's listed terms, and the terms' words.
        public var biasedErrors: Int
        public var biasedWords: Int
        public var unbiasedErrors: Int
        public var unbiasedWords: Int
        /// Term words in the output where the reference has none.
        public var falseInsertions: Int

        public var wer: Double { Double(errors) / Double(max(1, words)) }
    }

    /// The text in Latin letters, loosely spelled: Devanagari and Gujarati transliterated, then each
    /// word's loose key, so "nahi", "nahin" and "नहीं" score the same (as SN-WER and OIWER do).
    public static func normalized(_ text: String) -> [String] {
        Eval.words(Romanizer.transliterated(text).folding(options: .diacriticInsensitive, locale: nil)).map(LooseSpelling.key)
    }

    public static func score(_ hypothesis: String, for item: Case) -> Score {
        let ref = Eval.words(item.reference), hyp = Eval.words(hypothesis)
        let steps = Eval.align(ref, hyp)
        let errors = steps.filter { if case .match = $0 { false } else { true } }.count
        let normalizedRef = normalized(item.reference)
        let normalizedErrors = Eval.errors(normalizedRef, normalized(hypothesis))
        // Which reference words belong to a listed term ("Q3 OKRs" is two words).
        let terms = (item.terms ?? []).map(Eval.words).filter { !$0.isEmpty }
        var biased = [Bool](repeating: false, count: ref.count)
        for term in terms where term.count <= ref.count {
            for start in 0...(ref.count - term.count) where Array(ref[start..<(start + term.count)]) == term {
                for index in start..<(start + term.count) { biased[index] = true }
            }
        }
        let termWords = Set(terms.flatMap { $0 })
        var score = Score(
            errors: errors, words: ref.count, normalizedErrors: normalizedErrors, normalizedWords: normalizedRef.count, biasedErrors: 0,
            biasedWords: biased.filter { $0 }.count, unbiasedErrors: 0, unbiasedWords: biased.filter { !$0 }.count, falseInsertions: 0)
        for step in steps {
            switch step {
            case .match:
                break
            case .substitute(let i, let j):
                if biased[i] { score.biasedErrors += 1 } else { score.unbiasedErrors += 1 }
                if !biased[i], termWords.contains(hyp[j]) { score.falseInsertions += 1 }
            case .delete(let i):
                if biased[i] { score.biasedErrors += 1 } else { score.unbiasedErrors += 1 }
            case .insert(let j):
                if termWords.contains(hyp[j]) {
                    score.biasedErrors += 1
                    score.falseInsertions += 1
                } else {
                    score.unbiasedErrors += 1
                }
            }
        }
        return score
    }

    /// Corpus-level rates: errors summed over words summed, as WER is usually reported.
    public struct Summary: Sendable, Equatable {
        public var count: Int
        public var wer: Double
        public var normalizedWER: Double
        public var biasedWER: Double?
        public var unbiasedWER: Double?
        public var falseInsertions: Int

        public init(_ scores: [Score]) {
            count = scores.count
            wer = Double(scores.map(\.errors).reduce(0, +)) / Double(max(1, scores.map(\.words).reduce(0, +)))
            normalizedWER = Double(scores.map(\.normalizedErrors).reduce(0, +)) / Double(max(1, scores.map(\.normalizedWords).reduce(0, +)))
            biasedWER = Eval.rate(scores.map(\.biasedErrors).reduce(0, +), of: scores.map(\.biasedWords).reduce(0, +))
            unbiasedWER = Eval.rate(scores.map(\.unbiasedErrors).reduce(0, +), of: scores.map(\.unbiasedWords).reduce(0, +))
            falseInsertions = scores.map(\.falseInsertions).reduce(0, +)
        }

        public var line: String {
            "\(count) clips · WER \(Eval.percent(wer)) · script-normalized \(Eval.percent(normalizedWER)) · B-WER \(Eval.percent(biasedWER)) · "
                + "U-WER \(Eval.percent(unbiasedWER)) · \(falseInsertions) false insertions"
        }
    }
}

// MARK: - Loose spelling

/// A word's sound, spelled loosely (MQ1, MQ5): Hinglish and Gujlish words have many Roman
/// spellings ("nahi", "nahin", "nahee"). Vowel runs collapse to one vowel, w and v merge, doubled
/// letters collapse, "ee"/"i" and "oo"/"u" merge, and a final nasal "n" after a vowel is dropped.
public enum LooseSpelling {
    public static func key(_ word: String) -> String {
        var text = word.lowercased().folding(options: .diacriticInsensitive, locale: nil)
        for (from, to) in [("ee", "i"), ("oo", "u"), ("w", "v"), ("ph", "f"), ("z", "j")] {
            text = text.replacingOccurrences(of: from, with: to)
        }
        var result = ""
        var last: Character?
        for character in text {
            let vowel = "aeiouy".contains(character)
            if let previous = last {
                if character == previous { continue }  // Doubled letters.
                if vowel, "aeiouy".contains(previous) { continue }  // A vowel run is one vowel.
            }
            result.append(character)
            last = character
        }
        // "nahin" → "nahi": a final nasal after a vowel.
        if result.count > 3, result.hasSuffix("n"), let before = result.dropLast().last, "aeiouy".contains(before) {
            result.removeLast()
        }
        return result
    }
}
