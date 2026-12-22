import Foundation
import Logging

/// Learns dictionary words from the fixes you make right after a dictation (M2.3).
///
/// A few seconds after text goes into a field Accessibility can read, the field is read back
/// and the dictated words are compared with what's there now. Only fixes that look like a
/// spelling the recognizer can't know are counted: a name or brand ("mindora" → "Mindora",
/// "get hub" can't be matched word for word, but "github" → "GitHub" can), a word with digits,
/// or a long technical word a letter or two off. Grammar edits ("their" → "there") and rewrites
/// aren't learned. The same fix in two different dictations becomes a dictionary entry.
public actor CorrectionLearner: DictationLearning {
    struct Pending: Codable, Equatable {
        var heard: String
        var write: String
        var count: Int
        var last: Date
        var dictations: [UUID]
    }

    private let config: ConfigStore
    private let file: URL
    private let delays: [Duration]
    private let sleep: @Sendable (Duration) async -> Void
    private let now: @Sendable () -> Date
    private var pending: [String: Pending]
    private let log = Logger(label: "dictation.learning")

    /// Fixes seen this many times become entries.
    static let sightings = 2

    public init(
        config: ConfigStore, file: URL, delays: [Duration] = [.seconds(8), .seconds(30)],
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.config = config
        self.file = file
        self.delays = delays
        self.sleep = sleep
        self.now = now
        pending = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Pending].self, from: $0) } ?? [:]
    }

    public func observe(inserted: String, raw: String, target: InsertionTarget, fieldText: @escaping @Sendable () async -> String?) async {
        guard !target.isSecure, inserted.split(whereSeparator: \.isWhitespace).count >= 2 else { return }
        let id = UUID()
        let (delays, sleep) = (delays, sleep)
        Task { [weak self] in
            for delay in delays {
                await sleep(delay)
                guard let field = await fieldText() else { return }
                let fixes = Self.corrections(inserted: inserted, field: field)
                if !fixes.isEmpty {
                    await self?.record(fixes, dictation: id)
                    return
                }
            }
        }
    }

    /// For tests: the pending counts.
    var pendingCount: Int { pending.count }

    func record(_ fixes: [(heard: String, write: String)], dictation: UUID) async {
        var learned: [DictionaryEntry] = []
        for fix in fixes {
            let key = fix.heard.lowercased() + "→" + fix.write
            var entry = pending[key] ?? Pending(heard: fix.heard.lowercased(), write: fix.write, count: 0, last: now(), dictations: [])
            guard !entry.dictations.contains(dictation) else { continue }
            entry.count += 1
            entry.last = now()
            entry.dictations = Array((entry.dictations + [dictation]).suffix(4))
            if entry.count >= Self.sightings {
                learned.append(DictionaryEntry(heard: entry.heard, write: entry.write, learned: true))
                pending[key] = nil
            } else {
                pending[key] = entry
            }
        }
        prune()
        save()
        guard !learned.isEmpty else { return }
        let found = learned
        _ = try? await config.update { config in
            for entry in found {
                // Your own entries win; a word already there isn't added again.
                guard !config.dictation.dictionary.contains(where: { $0.heard.caseInsensitiveCompare(entry.heard) == .orderedSame }) else { continue }
                config.dictation.dictionary.append(entry)
            }
        }
        log.notice("Learned \(found.count) dictionary word(s) from corrections")
    }

    private func prune() {
        let cutoff = now().addingTimeInterval(-30 * 86_400)
        pending = pending.filter { $0.value.last > cutoff }
        if pending.count > 200 {
            for key in pending.sorted(by: { $0.value.last < $1.value.last }).prefix(pending.count - 200).map(\.key) { pending[key] = nil }
        }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(pending).write(to: file, options: .atomic)
    }

    // MARK: Finding the fixes

    /// A word without the punctuation around it.
    static func bare(_ word: Substring) -> String {
        String(word).trimmingCharacters(in: .punctuationCharacters.union(.symbols))
    }

    /// The fixes in `field` to the words of `inserted`: one-to-one word substitutions in the span
    /// of the field that best matches what was inserted, kept only when they look like spellings.
    static func corrections(inserted: String, field: String) -> [(heard: String, write: String)] {
        // Apps that curl quotes as you type (Notes, Pages) didn't correct anything.
        let inserted = plainQuotes(inserted), field = plainQuotes(field)
        guard !field.contains(inserted) else { return [] }  // Untouched.
        let words = inserted.split(whereSeparator: \.isWhitespace)
        let fieldWords = Array(field.split(whereSeparator: \.isWhitespace).suffix(400))
        let n = words.count
        guard n >= 2, fieldWords.count >= n else { return [] }
        let wanted = words.map { bare($0).lowercased() }
        // The span of the same length that shares the most words, position by position.
        var best: (start: Int, matches: Int)?
        for start in 0...(fieldWords.count - n) {
            var matches = 0
            for i in 0..<n where bare(fieldWords[start + i]).lowercased() == wanted[i] { matches += 1 }
            if matches > (best?.matches ?? -1) { best = (start, matches) }
        }
        guard let best, Double(best.matches) / Double(n) >= 0.6 else { return [] }  // Rewritten, or not found.
        var fixes: [(heard: String, write: String)] = []
        for i in 0..<n {
            let heard = bare(words[i])
            let written = bare(fieldWords[best.start + i])
            guard !heard.isEmpty, !written.isEmpty, heard != written else { continue }
            // A capital after a full stop (or at the very start) starts a sentence; it doesn't make a name.
            let index = best.start + i
            let sentenceStart = index == 0 || fieldWords[index - 1].last.map { ".!?:".contains($0) } == true
            if looksLikeSpelling(heard: heard, written: written, sentenceStart: sentenceStart) { fixes.append((heard, written)) }
        }
        // More than a couple of fixes in one sentence is an edit, not spelling.
        return fixes.count <= 3 ? fixes : []
    }

    /// Whether `heard` → `written` is a spelling the recognizer couldn't know, not a grammar edit.
    /// ’‘ → ', “” → ".
    static func plainQuotes(_ text: String) -> String {
        text.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
    }

    static func looksLikeSpelling(heard: String, written: String, sentenceStart: Bool = false) -> Bool {
        let a = heard.lowercased(), b = written.lowercased()
        // A number changed to another number is an edit of the facts, not a spelling.
        let numeric: (String) -> Bool = { word in word.allSatisfy { $0.isNumber || $0.isPunctuation || $0.isSymbol } }
        if numeric(a), numeric(b) { return false }
        // The same letters with only punctuation changed ("email" → "e-mail") isn't learned,
        // unless capitals came with it (a product's spelling: "gpt4" → "GPT-4").
        if a != b, a.filter({ $0.isLetter || $0.isNumber }) == b.filter({ $0.isLetter || $0.isNumber }), !written.contains(where: \.isUppercase) {
            return false
        }
        let hasCapitals = written.contains { $0.isUppercase }
        let capitalizedInside = written.dropFirst().contains { $0.isUppercase }
        if a == b {
            // Only the case changed: a name or brand ("GitHub" anywhere, "Mindora" mid-sentence),
            // not a sentence being started with a capital.
            return capitalizedInside || hasCapitals && !sentenceStart
        }
        let distance = editDistance(a, b)
        let close = distance <= max(1, min(3, b.count / 3))
        if written.contains(where: \.isNumber) { return close }
        // A name or brand spelled differently.
        if hasCapitals, written.first?.isUppercase == true, close, b.count >= 4 { return true }
        // A long technical word a letter or two off.
        return b.count >= 7 && distance <= 2
    }

    static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            previous = current
        }
        return previous[b.count]
    }
}
