import Foundation

// M3.4: personalization. The settings, which fields the typing history may record, the custom
// instructions' preamble, and word choice: a small n-gram model of your own writing that nudges
// the model's next words through a bounded logit bias. See `docs/specs/M3.4.md`.

extension MindoraConfig.Autocomplete {
    /// `autocomplete.personalization` (M3.4). Read leniently.
    ///
    /// ```json
    /// "personalization": {
    ///   "record": false, "recordWithoutAccept": true, "wordChoice": 0.25, "instructions": "",
    ///   "learnFromVault": false, "retentionDays": 90, "maxEntriesPerApp": 500
    /// }
    /// ```
    public struct Personalization: Codable, Sendable, Equatable {
        /// Keep a typing history of the fields autocomplete runs in, encrypted on this Mac. Off by default.
        public var record = false
        /// Record fields where no suggestion was taken too (on by default once recording is on).
        /// Off: only fields where you took a suggestion.
        public var recordWithoutAccept = true
        /// How strongly suggestions lean toward your own words: 0 is off, 1 is the most.
        public var wordChoice = 0.25
        /// About you, your voice and tone, given to the model before the field's text.
        public var instructions = ""
        /// Add your own notes in the vault to the word counts (read on this Mac, never stored).
        public var learnFromVault = false
        /// Entries older than this are deleted.
        public var retentionDays = 90
        /// The newest this many entries per app are kept.
        public var maxEntriesPerApp = 500

        public static let instructionsLimit = 2_000
        public static let retentionRange = 1...3_650
        public static let entriesRange = 10...10_000

        public init() {}

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = Personalization()
            record = (try? c.decodeIfPresent(Bool.self, forKey: .record)) ?? defaults.record
            recordWithoutAccept = (try? c.decodeIfPresent(Bool.self, forKey: .recordWithoutAccept)) ?? defaults.recordWithoutAccept
            let strength = (try? c.decodeIfPresent(Double.self, forKey: .wordChoice)) ?? defaults.wordChoice
            wordChoice = strength.isFinite ? min(max(strength, 0), 1) : defaults.wordChoice
            instructions = String(((try? c.decodeIfPresent(String.self, forKey: .instructions)) ?? "").prefix(Self.instructionsLimit))
            learnFromVault = (try? c.decodeIfPresent(Bool.self, forKey: .learnFromVault)) ?? defaults.learnFromVault
            let days = (try? c.decodeIfPresent(Int.self, forKey: .retentionDays)) ?? defaults.retentionDays
            retentionDays = min(max(days, Self.retentionRange.lowerBound), Self.retentionRange.upperBound)
            let entries = (try? c.decodeIfPresent(Int.self, forKey: .maxEntriesPerApp)) ?? defaults.maxEntriesPerApp
            maxEntriesPerApp = min(max(entries, Self.entriesRange.lowerBound), Self.entriesRange.upperBound)
        }

        enum CodingKeys: String, CodingKey {
            case record, recordWithoutAccept, wordChoice, instructions, learnFromVault, retentionDays, maxEntriesPerApp
        }
    }
}

// MARK: - Recording rules

/// Which fields the typing history may record (M3.4).
public enum RecordingRules {
    /// Categories never recorded, even where you turned completions on.
    static let neverRecorded: Set<DenyReason> = [.passwordManager, .banking, .secureField, .mindora, .remoteDesktop]

    /// Whether this field's text may be recorded at all: recording is on, the field completes (not
    /// secure, not denied, editable), the app isn't turned off for recording, and it isn't a
    /// password manager or banking app.
    public static func allows(_ context: TextContext, settings: MindoraConfig.Autocomplete) -> Bool {
        guard settings.personalization.record, context.canComplete, !context.isSecure, let bundleID = context.bundleID,
            !bundleID.isEmpty
        else { return false }
        let rules = Dictionary(settings.apps.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, last in last })
        if rules[bundleID.lowercased()]?.record == false { return false }
        if AutocompletePolicy(sites: settings.sites).siteRule(for: context.host)?.record == false { return false }
        // The page's site counts here too (Q5), so a bank's web page is never recorded.
        let builtIn = AutocompletePolicy().denial(bundleID: bundleID, host: context.host, secure: false)
        if let builtIn, neverRecorded.contains(builtIn) { return false }
        return true
    }

    /// `allows`, and a suggestion was taken in the field unless "record without accepting" is on.
    public static func shouldRecord(_ context: TextContext, settings: MindoraConfig.Autocomplete, acceptedInField: Bool) -> Bool {
        allows(context, settings: settings) && (settings.personalization.recordWithoutAccept || acceptedInField)
    }

    /// The most of a field's text kept: its end.
    public static let maxCharacters = 2_000

    /// What's recorded for a field: its text around the caret, the last `maxCharacters`, trimmed.
    public static func text(of context: TextContext) -> String {
        let whole = context.before + context.after
        return String(whole.suffix(maxCharacters)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Custom instructions

/// Custom instructions as a stable header before the field's text (M3.4). Completion models here
/// are mostly base-style continuers, so the instructions read as notes at the top of a document;
/// the header is the same on every keystroke, so it stays at the start of the field's cache.
public enum WriterPreamble {
    /// Words kept at most.
    public static let wordLimit = 300

    /// nil when there are no instructions and no conversation (nothing changes then).
    /// - Parameter conversation: the text above the field (R5b), oldest first; it goes last, right
    ///   before what you're writing, so the model reads your text as the reply to it.
    public static func text(instructions: String, appName: String? = nil, conversation: String? = nil) -> String? {
        let words = instructions.split(whereSeparator: \.isWhitespace)
        let conversation = conversation?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasConversation = conversation.map { !$0.isEmpty } ?? false
        guard !words.isEmpty || hasConversation else { return nil }
        var text = ""
        if !words.isEmpty {
            var body = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            if words.count > wordLimit {
                body = words.prefix(wordLimit).joined(separator: " ")
            }
            body = String(body.prefix(MindoraConfig.Autocomplete.Personalization.instructionsLimit))
            text += "Notes about the writer:\n\(body)\n\n"
        }
        let place = appName.flatMap { $0.isEmpty ? nil : $0 }
        if let conversation, hasConversation {
            text += "Conversation\(place.map { " in \($0)" } ?? ""):\n\(conversation)\n\nMy reply:\n\n"
        } else if let place {
            text += "Written in \(place):\n\n"
        }
        return text
    }
}

// MARK: - Word choice

/// Unigram and bigram counts of your own writing (M3.4): what word you tend to use next. Words keep
/// their case as written (the model's tokens are case-sensitive); the word before is lowercased.
public struct WordCounts: Sendable, Equatable {
    public private(set) var unigrams: [String: Int] = [:]
    public private(set) var bigrams: [String: [String: Int]] = [:]
    /// Bigram heads kept at most; the rarest go first when it's over.
    public var maxHeads = 20_000
    public var maxWords = 50_000
    /// Next words kept per head (Q3): nothing reads more than 50, and common heads ("the") gathered
    /// thousands. Trimmed back to this whenever a head goes past twice as many.
    public var maxNext = 100
    /// Every word, by its lowercased form, in order (Q3): finishing a word looked up its start in
    /// every word ever typed before each suggestion; now it's a binary search.
    private var index: [IndexEntry] = []

    private struct IndexEntry: Sendable, Equatable {
        var lower: String
        var word: String
    }

    public init() {}

    /// Words of `text`, with `nil` at sentence and line breaks (no bigram spans one).
    static func words(_ text: String) -> [String?] {
        var result: [String?] = []
        var current = ""
        func flush() {
            let word = current.trimmingCharacters(in: CharacterSet(charactersIn: "'’-"))
            if !word.isEmpty, word.count <= 40 { result.append(word) }
            current = ""
        }
        for character in text {
            if character.isLetter || character.isNumber || character == "'" || character == "’" || character == "-" {
                current.append(character)
            } else {
                flush()
                if character.isNewline || ".!?;:…।。！？".contains(character) { result.append(nil) }
            }
        }
        flush()
        return result
    }

    public mutating func add(_ text: String) {
        var previous: String?
        for word in Self.words(text) {
            guard let word else {
                previous = nil
                continue
            }
            if unigrams[word] == nil { insertIntoIndex(word) }
            unigrams[word, default: 0] += 1
            if let previous {
                let head = previous.lowercased()
                bigrams[head, default: [:]][word, default: 0] += 1
                if let next = bigrams[head], next.count > maxNext * 2 { bigrams[head] = Self.top(next, maxNext) }
            }
            previous = word
        }
        if bigrams.count > maxHeads || unigrams.count > maxWords { prune() }
    }

    /// Takes `text`'s words back out (an entry replaced or deleted); counts never go below zero.
    public mutating func subtract(_ text: String) {
        var previous: String?
        for word in Self.words(text) {
            guard let word else {
                previous = nil
                continue
            }
            if let count = unigrams[word] {
                if count > 1 {
                    unigrams[word] = count - 1
                } else {
                    unigrams[word] = nil
                    removeFromIndex(word)
                }
            }
            if let previous {
                let head = previous.lowercased()
                if let count = bigrams[head]?[word] {
                    bigrams[head]?[word] = count > 1 ? count - 1 : nil
                    if bigrams[head]?.isEmpty == true { bigrams[head] = nil }
                }
            }
            previous = word
        }
    }

    /// The last word of `text`, lowercased as a bigram head, split exactly as the counts split it
    /// (the engine uses this too, so "follow-up" is one word on both sides); nil after a sentence
    /// or line break, where no bigram reaches.
    public static func lastWord(_ text: String) -> String? {
        guard let last = words(text).last, let word = last else { return nil }
        return word.lowercased()
    }

    /// Drops the rarest words and heads until it's back under 90% of the limits.
    mutating func prune() {
        if unigrams.count > maxWords {
            let keep = unigrams.sorted { $0.value > $1.value }.prefix(maxWords * 9 / 10)
            unigrams = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        if bigrams.count > maxHeads {
            let keep = bigrams.sorted { $0.value.values.reduce(0, +) > $1.value.values.reduce(0, +) }.prefix(maxHeads * 9 / 10)
            bigrams = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        for (head, next) in bigrams where next.count > maxNext { bigrams[head] = Self.top(next, maxNext) }
        rebuildIndex()
    }

    /// The `count` most frequent of `next`.
    private static func top(_ next: [String: Int], _ count: Int) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: next.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(count).map { ($0.key, $0.value) })
    }

    private mutating func rebuildIndex() {
        index = unigrams.keys.map { IndexEntry(lower: $0.lowercased(), word: $0) }
            .sorted { $0.lower != $1.lower ? $0.lower < $1.lower : $0.word < $1.word }
    }

    /// The first index whose entry isn't before `entry`.
    private func position(of entry: IndexEntry) -> Int {
        var low = 0, high = index.count
        while low < high {
            let middle = (low + high) / 2
            let item = index[middle]
            if item.lower < entry.lower || (item.lower == entry.lower && item.word < entry.word) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private mutating func insertIntoIndex(_ word: String) {
        let entry = IndexEntry(lower: word.lowercased(), word: word)
        index.insert(entry, at: position(of: entry))
    }

    private mutating func removeFromIndex(_ word: String) {
        let entry = IndexEntry(lower: word.lowercased(), word: word)
        let at = position(of: entry)
        if at < index.count, index[at] == entry { index.remove(at: at) }
    }

    public var isEmpty: Bool { unigrams.isEmpty }

    /// What word choice has learned, for the Personalization pane: the distinct words, and the word
    /// pairs seen often enough (`WordChoice.minimumCount`) to nudge a suggestion.
    public var learned: (words: Int, pairs: Int) {
        let pairs = bigrams.values.reduce(0) { total, next in total + next.values.filter { $0 >= WordChoice.minimumCount }.count }
        return (unigrams.count, pairs)
    }

    /// Adds another set of counts to these.
    public mutating func merge(_ other: WordCounts) {
        for (word, count) in other.unigrams { unigrams[word, default: 0] += count }
        for (head, next) in other.bigrams {
            for (word, count) in next { bigrams[head, default: [:]][word, default: 0] += count }
        }
        if bigrams.count > maxHeads || unigrams.count > maxWords {
            prune()
        } else {
            for (head, next) in bigrams where next.count > maxNext * 2 { bigrams[head] = Self.top(next, maxNext) }
            rebuildIndex()
        }
    }

    /// The words that followed `word`, most frequent first.
    public func continuations(after word: String, limit: Int) -> [(word: String, count: Int)] {
        guard let next = bigrams[word.lowercased()] else { return [] }
        return next.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(limit).map { ($0.key, $0.value) }
    }

    /// Your words starting with `prefix` (case-insensitive), longer than it, most frequent first.
    public func words(startingWith prefix: String, limit: Int) -> [(word: String, count: Int)] {
        let lower = prefix.lowercased()
        var found: [(word: String, count: Int)] = []
        // From the first entry at or after the prefix, while entries still start with it.
        var at = position(of: IndexEntry(lower: lower, word: ""))
        while at < index.count, index[at].lower.hasPrefix(lower) {
            let word = index[at].word
            if word.count > prefix.count, let count = unigrams[word] { found.append((word, count)) }
            at += 1
        }
        return found.sorted { $0.count != $1.count ? $0.count > $1.count : $0.word < $1.word }.prefix(limit).map { ($0.word, $0.count) }
    }
}

/// Which tokens to nudge, and how much (M3.4): the top continuations of the last word, and of
/// those the next ones, so a phrase of yours can follow. Small and bounded, so it never forces
/// nonsense: at most `maxLogit` added to a token, at most `maxEntries` entries, and none at all at Off.
public enum WordChoice {
    /// What "Max" adds to the most frequent continuation's first token.
    public static let maxLogit: Float = 1.5
    public static let maxEntries = 32
    /// Continuations of the last word.
    static let firstLevel = 8
    /// Continuations of each of the top `secondHeads` of those.
    static let secondHeads = 4
    static let secondLevel = 3
    /// A word must have followed at least this often to count.
    public static let minimumCount = 2

    /// The nudges for a completion after `before`, at `strength` (0 off … 1 max).
    public static func bias(before: String, counts: WordCounts, strength: Double) -> [CompletionBias] {
        guard strength > 0, strength.isFinite, !counts.isEmpty else { return [] }
        let scale = Float(min(strength, 1)) * maxLogit
        let trimmed = before.hasSuffix(" ") ? String(before.dropLast()) : before
        guard let last = trimmed.last else { return [] }
        let newline = before.last?.isNewline ?? false
        let lead = newline ? "" : " "
        var first: [(word: String, count: Int)] = []
        let midWord = !before.hasSuffix(" ") && (last.isLetter || last.isNumber)
        // Only the last two words matter (Q3): the whole window (2,000 characters or so) was split.
        let words = WordCounts.words(String(trimmed.suffix(240)))
        if midWord {
            // Finishing the word being typed: your words with that start, after the word before it first.
            guard let partial = words.last ?? nil else { return [] }
            let previous = words.count >= 2 ? words[words.count - 2] : nil
            let spaced = trimmed.dropLast(partial.count).last.map { $0.isWhitespace } ?? false
            var seen = Set<String>()
            for candidate in (previous.map { counts.continuations(after: $0, limit: 50) } ?? [])
                .filter({ $0.word.count > partial.count && $0.word.lowercased().hasPrefix(partial.lowercased()) })
                + counts.words(startingWith: partial, limit: firstLevel)
            where candidate.count >= minimumCount && seen.insert(candidate.word).inserted {
                first.append(candidate)
            }
            first = Array(first.prefix(firstLevel))
            return entries(first, after: nil, lead: spaced ? " " : "", scale: scale) + second(first, counts: counts, scale: scale)
        }
        // After a finished word (not after a sentence end): what you write next.
        guard last.isLetter || last.isNumber, let previous = words.last ?? nil else { return [] }
        first = counts.continuations(after: previous, limit: firstLevel).filter { $0.count >= minimumCount }
        return Array((entries(first, after: nil, lead: lead, scale: scale) + second(first, counts: counts, scale: scale)).prefix(maxEntries))
    }

    private static func entries(_ words: [(word: String, count: Int)], after: String?, lead: String, scale: Float) -> [CompletionBias] {
        guard let top = words.map(\.count).max(), top > 0 else { return [] }
        return words.map { word in
            // Square root: the second favourite still gets a fair share of the nudge.
            CompletionBias(after: after, text: lead + word.word, logit: scale * Float((Double(word.count) / Double(top)).squareRoot()))
        }
    }

    private static func second(_ heads: [(word: String, count: Int)], counts: WordCounts, scale: Float) -> [CompletionBias] {
        var result: [CompletionBias] = []
        for head in heads.prefix(secondHeads) {
            let next = counts.continuations(after: head.word, limit: secondLevel).filter { $0.count >= minimumCount }
            result += entries(next, after: head.word.lowercased(), lead: " ", scale: scale)
        }
        return result
    }

    /// The slider's stops.
    public static func label(_ strength: Double) -> String {
        switch strength {
        case ..<0.01: "Off"
        case ..<0.35: "Low"
        case ..<0.65: "Medium"
        case ..<0.95: "High"
        default: "Max"
        }
    }
}
