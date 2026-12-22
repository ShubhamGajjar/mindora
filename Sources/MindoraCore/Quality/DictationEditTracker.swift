import Foundation

/// A dictation that just went into a field, for the readback (MQ1, MQ5).
public struct DictationEditSample: Sendable, Equatable {
    /// The stored dictation's row, so its kept text can be sealed beside it.
    public var dictationID: Int64?
    /// What the recognizer heard.
    public var heard: String
    /// What Mindora typed (after cleanup, with its spacing).
    public var typed: String
    public var bundleID: String?
    public var url: String?
    /// The language label ("Hinglish").
    public var language: String?

    public init(dictationID: Int64?, heard: String, typed: String, bundleID: String?, url: String?, language: String?) {
        self.dictationID = dictationID
        self.heard = heard
        self.typed = typed
        self.bundleID = bundleID
        self.url = url
        self.language = language
    }
}

/// Watches what you do with a dictation right after it's typed (MQ1, MQ5).
public protocol DictationEditObserving: Sendable {
    /// `sample` went into a field whose text `fieldText` reads. Watching happens in the background.
    func observe(_ sample: DictationEditSample, fieldText: @escaping @Sendable () async -> String?) async
}

/// The readback (MQ1): 8 and 30 seconds after a dictation, the field is read again and the typed
/// words are found in it. The last reading that still holds them is what you kept: the words you
/// changed count toward the post-edit rate (by kind of app and language), and with
/// `quality.keepDictationEdits` the heard, typed and kept text are sealed beside the dictation
/// (MQ5). A field that no longer holds them (a chat message sent at once) counts as unread.
/// Counts never hold text, and nothing is logged.
public actor DictationEditTracker: DictationEditObserving {
    private let store: Store
    private let stats: StatBatcher
    private let settings: @Sendable () async -> MindoraConfig.Quality
    private let delays: [Duration]
    private let sleep: @Sendable (Duration) async -> Void
    private let now: @Sendable () -> Date
    /// Told when a pair was kept, so MQ5's profiles can refresh.
    private let kept: (@Sendable () async -> Void)?

    public init(
        store: Store, stats: StatBatcher, settings: @escaping @Sendable () async -> MindoraConfig.Quality, delays: [Duration] = [.seconds(8), .seconds(30)],
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }, now: @escaping @Sendable () -> Date = Date.init,
        kept: (@Sendable () async -> Void)? = nil
    ) {
        self.store = store
        self.stats = stats
        self.settings = settings
        self.delays = delays
        self.sleep = sleep
        self.now = now
        self.kept = kept
    }

    public func observe(_ sample: DictationEditSample, fieldText: @escaping @Sendable () async -> String?) async {
        let settings = await settings()
        guard settings.measure || settings.keepDictationEdits else { return }
        guard Readback.words(sample.typed).count >= 1 else { return }
        let (delays, sleep) = (delays, sleep)
        Task { [weak self] in
            var last: String?
            for delay in delays {
                await sleep(delay)
                guard let field = await fieldText() else { continue }
                if let span = Readback.keptSpan(typed: sample.typed, field: field) { last = span }
            }
            await self?.finish(sample, kept: last, settings: settings)
        }
    }

    /// Counts the outcome and keeps the pair. Internal for tests.
    func finish(_ sample: DictationEditSample, kept span: String?, settings: MindoraConfig.Quality) async {
        let category = AppCategory.of(bundleID: sample.bundleID, url: sample.url)
        guard let span else {
            if settings.measure { await stats.add(StatName.dictationEditUnread) }
            return
        }
        let words = Readback.words(sample.typed).count
        let changed = Readback.changedWords(typed: sample.typed, kept: span)
        if settings.measure {
            var names = [StatName.dictationEditWords, StatName.dictationEdit(StatName.dictationEditWords, category: category)]
            var changes = [StatName.dictationEditChanged, StatName.dictationEdit(StatName.dictationEditChanged, category: category)]
            if let language = sample.language {
                names.append(StatName.dictationEdit(StatName.dictationEditWords, language: language))
                changes.append(StatName.dictationEdit(StatName.dictationEditChanged, language: language))
            }
            await stats.add(StatName.dictationEditChecked)
            await stats.add(names, words)
            await stats.add(changes, changed)
        }
        // Text only where typing history could keep it too: never an app denied for privacy
        // (password managers, banking, terminals).
        guard settings.keepDictationEdits, let id = sample.dictationID, Readback.mayKeepText(bundleID: sample.bundleID) else { return }
        let saved = (try? await store.saveDictationEdit(
            dictationID: id, category: category, language: sample.language, heard: sample.heard, typed: sample.typed,
            kept: span.trimmingCharacters(in: .whitespacesAndNewlines), words: words, changed: changed, at: now())) ?? false
        if saved { await kept?() }
    }
}

/// Finding a dictation again in its field, and what changed (MQ1).
public enum Readback {
    /// Words as compared: split on spaces, punctuation around them dropped, case kept (a fixed
    /// capital is a change you made).
    public static func words(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .map { $0.trimmingCharacters(in: .punctuationCharacters.union(.symbols)) }
            .filter { !$0.isEmpty }
    }

    static func key(_ word: String) -> String {
        word.lowercased().replacingOccurrences(of: "’", with: "'")
    }

    /// The span of `field` that holds what was typed, as you left it: the best local alignment of
    /// the typed words with the field's (edits, additions and deletions allowed), kept only when at
    /// least half the typed words are still there. Nil when it isn't found.
    public static func keptSpan(typed: String, field: String) -> String? {
        let typedText = CorrectionLearner.plainQuotes(typed).trimmingCharacters(in: .whitespacesAndNewlines)
        let fieldText = CorrectionLearner.plainQuotes(field)
        guard !typedText.isEmpty else { return nil }
        if fieldText.contains(typedText) { return typedText }
        // Words with their places in the field, so the span is cut from its own text.
        var fieldWords: [(key: String, range: Range<String.Index>)] = []
        var index = fieldText.startIndex
        while index < fieldText.endIndex {
            guard !fieldText[index].isWhitespace else {
                index = fieldText.index(after: index)
                continue
            }
            let start = index
            while index < fieldText.endIndex, !fieldText[index].isWhitespace { index = fieldText.index(after: index) }
            let word = String(fieldText[start..<index]).trimmingCharacters(in: .punctuationCharacters.union(.symbols))
            if !word.isEmpty { fieldWords.append((key(word), start..<index)) }
        }
        let wanted = words(typedText).prefix(400).map(key)
        guard !wanted.isEmpty, !fieldWords.isEmpty else { return nil }
        let haystack = Array(fieldWords.suffix(8_000))
        // Smith–Waterman over words: +2 a match, 0 a changed word, −1 a word added or removed; ties
        // go to the later end, so a changed last word stays in the span.
        let n = wanted.count, m = haystack.count
        var previous = [Int](repeating: 0, count: m + 1)
        var previousStart = [Int](repeating: 0, count: m + 1)
        var previousMatches = [Int](repeating: 0, count: m + 1)
        var best = (score: 0, start: 0, end: 0, matches: 0)
        for i in 1...n {
            var current = [Int](repeating: 0, count: m + 1)
            var currentStart = [Int](repeating: 0, count: m + 1)
            var currentMatches = [Int](repeating: 0, count: m + 1)
            for j in 1...m {
                let same = wanted[i - 1] == haystack[j - 1].key
                let diagonal = previous[j - 1] + (same ? 2 : 0)
                let up = previous[j] - 1
                let left = current[j - 1] - 1
                var score = 0, start = j - 1, matches = 0
                if diagonal > score {
                    score = diagonal
                    start = previous[j - 1] > 0 ? previousStart[j - 1] : j - 1
                    matches = (previous[j - 1] > 0 ? previousMatches[j - 1] : 0) + (same ? 1 : 0)
                }
                if up > score {
                    score = up
                    start = previousStart[j]
                    matches = previousMatches[j]
                }
                if left > score {
                    score = left
                    start = currentStart[j - 1]
                    matches = currentMatches[j - 1]
                }
                current[j] = score
                currentStart[j] = start
                currentMatches[j] = matches
                if score > 0, score >= best.score { best = (score, start, j, matches) }
            }
            previous = current
            previousStart = currentStart
            previousMatches = currentMatches
        }
        guard best.score > 0, best.matches * 2 >= n, best.end > best.start else { return nil }
        let range = haystack[best.start].range.lowerBound..<haystack[best.end - 1].range.upperBound
        return String(fieldText[range])
    }

    /// The words you changed: insertions, deletions and replacements between what was typed and
    /// what's there now (punctuation around words ignored, case counted).
    public static func changedWords(typed: String, kept: String) -> Int {
        Eval.errors(words(CorrectionLearner.plainQuotes(typed)), words(CorrectionLearner.plainQuotes(kept)))
    }

    /// Whether text from this app may be kept (MQ5): not where autocomplete is denied by default
    /// for privacy (password managers, banking, remote desktops, terminals and editors).
    public static func mayKeepText(bundleID: String?) -> Bool {
        guard let bundleID else { return true }
        return AppAdapter.builtIn.first { $0.matches(bundleID: bundleID) }?.denyCategory == nil
    }
}
