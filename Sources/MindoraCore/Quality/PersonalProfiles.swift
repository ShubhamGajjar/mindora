import Foundation
import Logging

// MQ5: personal profiles. Mindora learns your style per kind of app and language from what you
// kept (sealed, 30 days), shows it, and applies it only once you turn it on. Nothing is logged and
// nothing leaves the Mac; deleting dictation history takes what was learned from it.

/// Your style in one kind of app, measured from the dictations you kept (MQ5).
public struct StyleTraits: Sendable, Equatable {
    public var samples = 0
    /// Shares, 0…1, of dictations that start lowercase, end without a full stop, hold an emoji, or
    /// read as Hinglish or Gujlish.
    public var lowercaseStarts = 0.0
    public var noFinalPeriod = 0.0
    public var emoji = 0.0
    public var mixedLanguage = 0.0
    /// Words a sentence, on average.
    public var sentenceWords = 0.0

    public init() {}

    /// Traits need this many dictations before they make rules.
    public static let minimumSamples = 5

    public static func measure(_ texts: [String]) -> StyleTraits {
        let texts = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var traits = StyleTraits()
        traits.samples = texts.count
        guard !texts.isEmpty else { return traits }
        let n = Double(texts.count)
        traits.lowercaseStarts = Double(texts.filter { $0.first(where: \.isLetter)?.isLowercase == true }.count) / n
        traits.noFinalPeriod = Double(texts.filter { text in
            guard let last = text.last(where: { !$0.isWhitespace }) else { return false }
            return !".!?…".contains(last)
        }.count) / n
        traits.emoji = Double(texts.filter { $0.contains(where: isEmoji) }.count) / n
        traits.mixedLanguage = Double(texts.filter { ["Hinglish", "Gujlish"].contains(LanguageGuess.label(for: $0, configured: "Mixed")) }.count) / n
        var sentences = 0, words = 0
        for text in texts {
            let parts = text.split(whereSeparator: { ".!?\n".contains($0) }).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            sentences += max(1, parts.count)
            words += Readback.words(text).count
        }
        traits.sentenceWords = Double(words) / Double(max(1, sentences))
        return traits
    }

    static func isEmoji(_ character: Character) -> Bool {
        character.unicodeScalars.contains { $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 0x2000) }
    }

    /// Two to four plain rules, once there are enough dictations: "Starts lowercase.", "No final
    /// period.", "Emoji are fine.", "Short sentences.", "Hinglish is fine, in Roman letters."
    public var rules: [String] {
        guard samples >= Self.minimumSamples else { return [] }
        var rules: [String] = []
        if lowercaseStarts >= 0.6 { rules.append("Starts lowercase.") }
        if noFinalPeriod >= 0.6 { rules.append("No final period.") }
        if emoji >= 0.3 { rules.append("Emoji are fine.") }
        if mixedLanguage >= 0.3 { rules.append("Hinglish is fine, in Roman letters.") }
        if sentenceWords > 0, sentenceWords <= 8 { rules.append("Short sentences.") }
        if sentenceWords >= 22 { rules.append("Long, complete sentences.") }
        return Array(rules.prefix(4))
    }
}

/// One of your past dictations, as heard and as you kept it: a style example (MQ5).
public struct StyleExample: Sendable, Equatable {
    public var heard: String
    public var kept: String

    public init(heard: String, kept: String) {
        self.heard = heard
        self.kept = kept
    }
}

/// What a dictation's cleanup gets from your profile (MQ5): the card's rules and two examples.
public struct DictationPersonalization: Sendable, Equatable {
    public var rules: [String]
    public var examples: [StyleExample]

    public init(rules: [String], examples: [StyleExample]) {
        self.rules = rules
        self.examples = examples
    }

    public var isEmpty: Bool { rules.isEmpty && examples.isEmpty }
}

/// The most similar past dictations in the same kind of app (MQ5): BM25 over what was heard,
/// in memory only. Retrieving a few profile items beats sending the whole profile (LaMP).
public struct DictationExamples: Sendable {
    struct Document: Sendable {
        var pair: DictationPair
        var terms: [String: Int]
        var length: Int
    }

    private var documents: [AppCategory: [Document]] = [:]
    private var frequencies: [AppCategory: [String: Int]] = [:]
    private var averageLength: [AppCategory: Double] = [:]
    /// Each side of an example is cut to this many characters.
    public static let exampleLimit = 300

    public init(pairs: [DictationPair]) {
        for pair in pairs where Self.usable(pair) {
            let words = Eval.words(pair.heard)
            let document = Document(pair: pair, terms: Dictionary(words.map { ($0, 1) }, uniquingKeysWith: +), length: words.count)
            documents[pair.category, default: []].append(document)
            for term in Set(words) { frequencies[pair.category, default: [:]][term, default: 0] += 1 }
        }
        for (category, docs) in documents {
            averageLength[category] = Double(docs.map(\.length).reduce(0, +)) / Double(max(1, docs.count))
        }
    }

    /// A pair that shows style rather than new content: short enough, and kept close in length to
    /// what was typed.
    static func usable(_ pair: DictationPair) -> Bool {
        let typed = Double(pair.typed.count), kept = Double(pair.kept.count)
        return !pair.kept.isEmpty && pair.heard.count <= 600 && kept <= typed * 1.6 + 10 && kept >= typed * 0.5 - 10
    }

    /// The `limit` most similar to `heard` in `category`, best first; nothing scores without a shared word.
    public func examples(for heard: String, category: AppCategory, limit: Int = 2) -> [StyleExample] {
        guard let docs = documents[category], !docs.isEmpty else { return [] }
        let query = Set(Eval.words(heard))
        let n = Double(docs.count), average = averageLength[category] ?? 1
        let (k1, b) = (1.2, 0.75)
        let scored = docs.compactMap { doc -> (Double, DictationPair)? in
            guard doc.pair.heard != heard else { return nil }
            var score = 0.0
            for term in query {
                guard let count = doc.terms[term] else { continue }
                let df = Double(frequencies[category]?[term] ?? 0)
                let idf = log(1 + (n - df + 0.5) / (df + 0.5))
                let tf = Double(count)
                score += idf * tf * (k1 + 1) / (tf + k1 * (1 - b + b * Double(doc.length) / average))
            }
            return score > 0 ? (score, doc.pair) : nil
        }
        return scored.sorted { $0.0 > $1.0 }.prefix(limit).map { _, pair in
            StyleExample(heard: String(pair.heard.prefix(Self.exampleLimit)), kept: String(pair.kept.prefix(Self.exampleLimit)))
        }
    }
}

/// A rule proposed from your edits (MQ5): the same kind of change three times in one kind of app.
/// You accept it into the card or dismiss it; nothing applies by itself.
public struct RuleProposal: Sendable, Equatable, Identifiable {
    /// "chat:okay→ok", "email:signoff".
    public var id: String
    public var category: AppCategory
    public var rule: String
    public var seen: Int
}

public enum EditRules {
    /// Changes seen this often in a category become a proposal.
    public static let sightings = 3

    /// Proposals from what you changed after dictations were typed: one word swapped for another
    /// ("okay" → "ok"), a sign-off taken out, a first capital or a final full stop removed. Those
    /// dismissed, or already among a card's rules, aren't proposed again.
    public static func proposals(_ pairs: [DictationPair], dismissed: Set<String> = [], existing: [AppCategory: [String]] = [:]) -> [RuleProposal] {
        var counts: [String: (category: AppCategory, rule: String, seen: Int)] = [:]
        func saw(_ id: String, _ category: AppCategory, _ rule: String) {
            counts[id, default: (category, rule, 0)].seen += 1
        }
        for pair in pairs {
            let typed = pair.typed.trimmingCharacters(in: .whitespacesAndNewlines)
            let kept = pair.kept.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !typed.isEmpty, !kept.isEmpty, typed != kept else { continue }
            let category = pair.category
            let a = Readback.words(typed), b = Readback.words(kept)
            var swaps: Set<String> = []
            for step in Eval.align(a.map { $0.lowercased() }, b.map { $0.lowercased() }) {
                guard case .substitute(let i, let j) = step else { continue }
                let from = a[i].lowercased(), to = b[j].lowercased()
                guard from.count >= 2, to.count >= 2, from.allSatisfy(\.isLetter), to.allSatisfy(\.isLetter) else { continue }
                swaps.insert("\(from)→\(to)")
            }
            for swap in swaps {
                let parts = swap.components(separatedBy: "→")
                saw("\(category.rawValue):\(swap)", category, "Write \u{201C}\(parts[1])\u{201D}, not \u{201C}\(parts[0])\u{201D}.")
            }
            if Self.signOff(in: typed) != nil, Self.signOff(in: kept) == nil, b.count < a.count {
                saw("\(category.rawValue):signoff", category, "No sign-off.")
            }
            if typed.first(where: \.isLetter)?.isUppercase == true, kept.first(where: \.isLetter)?.isLowercase == true {
                saw("\(category.rawValue):lowercase", category, "Starts lowercase.")
            }
            if typed.hasSuffix("."), !kept.hasSuffix("."), !kept.hasSuffix("!"), !kept.hasSuffix("?") {
                saw("\(category.rawValue):period", category, "No final period.")
            }
        }
        return counts.compactMap { id, value in
            guard value.seen >= sightings, !dismissed.contains(id), !(existing[value.category] ?? []).contains(value.rule) else { return nil }
            return RuleProposal(id: id, category: value.category, rule: value.rule, seen: value.seen)
        }.sorted { ($0.seen, $1.id) > ($1.seen, $0.id) }
    }

    static let signOffs = ["thanks", "thank you", "thanks!", "best", "best regards", "regards", "cheers", "kind regards", "warm regards", "thx"]

    /// The sign-off a text ends with, if any.
    static func signOff(in text: String) -> String? {
        let last = text.components(separatedBy: CharacterSet(charactersIn: "\n.!")).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .last { !$0.isEmpty } ?? ""
        let cleaned = last.trimmingCharacters(in: CharacterSet(charactersIn: ",.! "))
        return signOffs.contains(cleaned) ? cleaned : nil
    }
}

/// The Roman spellings you use for Hindi and Gujarati words (MQ5): "nahi" or "nahin", "kya" or
/// "kia". Learned from Hinglish and Gujlish text you typed or kept; words are grouped by their loose
/// sound key. After romanizing, a word is swapped to your spelling when its group has a clear
/// favourite (70% or more of your uses, at least 3) and the word itself is rare there.
public struct PersonalSpellings: Sendable, Equatable {
    /// A spelling → yours, both lowercased.
    public private(set) var preferred: [String: String] = [:]

    public init() {}

    public init(texts: [String]) {
        var groups: [String: [String: Int]] = [:]
        for text in texts where ["Hinglish", "Gujlish"].contains(LanguageGuess.label(for: text, configured: "Mixed")) {
            for word in Eval.words(text) where word.count >= 3 && word.allSatisfy({ $0.isLetter && $0.isASCII }) && !ContextualVocabulary.commonWords.contains(word) {
                groups[LooseSpelling.key(word), default: [:]][word, default: 0] += 1
            }
        }
        for (_, spellings) in groups where spellings.count >= 2 {
            let total = spellings.values.reduce(0, +)
            guard total >= 3, let favourite = spellings.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }),
                Double(favourite.value) / Double(total) >= 0.7
            else { continue }
            for (spelling, count) in spellings where spelling != favourite.key {
                // Rare in your writing, and close in shape: never a different word that happens to sound alike.
                guard Double(count) / Double(total) <= 0.3, spelling.first == favourite.key.first, abs(spelling.count - favourite.key.count) <= 2 else { continue }
                preferred[spelling] = favourite.key
            }
        }
    }

    public var isEmpty: Bool { preferred.isEmpty }

    /// The text with each word in your spelling, keeping its capital; and how many changed.
    public func respell(_ text: String) -> (text: String, changed: Int) {
        guard !preferred.isEmpty else { return (text, 0) }
        var result = ""
        var word = ""
        var changed = 0
        func flush() {
            guard !word.isEmpty else { return }
            if let yours = preferred[word.lowercased()] {
                result += word.first?.isUppercase == true ? yours.prefix(1).uppercased() + yours.dropFirst() : yours
                changed += 1
            } else {
                result += word
            }
            word = ""
        }
        for character in text {
            if character.isLetter { word.append(character) } else {
                flush()
                result.append(character)
            }
        }
        flush()
        return (result, changed)
    }
}

/// What dictation's cleanup asks of your profile (MQ5), and what it reports for MQ1's counts.
public protocol DictationPersonalizing: Sendable {
    /// The card's rules and examples for a dictation in this context; nil with the card off.
    func personalization(for context: DictationContext, heard: String) async -> DictationPersonalization?
    /// Romanized text in your spellings, and how many words changed.
    func respell(_ text: String) async -> (text: String, changed: Int)
    /// How tidying went: whether it romanized, and whether it had to fall back.
    func tidied(romanizing: Bool, fellBack: Bool) async
}

/// Your profiles (MQ5): the kept dictations opened in memory, the examples index and the
/// spellings, rebuilt at launch and when a new dictation is kept (a few seconds later). Style
/// applies only where its card is on.
public actor PersonalProfiles: DictationPersonalizing {
    private let store: Store
    private let settings: @Sendable () async -> MindoraConfig.Quality
    private let typing: (@Sendable () async -> [String])?
    private let stats: StatBatcher?
    private var pairs: [DictationPair] = []
    private var index = DictationExamples(pairs: [])
    private var spellings = PersonalSpellings()
    private var rebuilding: Task<Void, Never>?
    /// When the profiles were last built: stale ones are rebuilt as they're used, so history you
    /// deleted (or that aged out) stops counting within minutes, with nothing running at idle.
    private var builtAt: Date?
    static let staleAfter: TimeInterval = 600

    /// - Parameter typing: your typed text (sealed typing history, opened), for spellings.
    public init(
        store: Store, settings: @escaping @Sendable () async -> MindoraConfig.Quality, typing: (@Sendable () async -> [String])? = nil,
        stats: StatBatcher? = nil
    ) {
        self.store = store
        self.settings = settings
        self.typing = typing
        self.stats = stats
    }

    /// Opens the kept pairs (and your typing) and rebuilds the examples and spellings.
    public func refresh() async {
        let pairs = (try? await store.dictationPairs()) ?? []
        let typed = await typing?() ?? []
        self.pairs = pairs
        index = DictationExamples(pairs: pairs)
        spellings = PersonalSpellings(texts: pairs.map(\.kept) + typed)
        builtAt = Date()
    }

    /// A rebuild in the background when the profiles are older than ten minutes.
    private func refreshIfStale() {
        guard let builtAt, Date().timeIntervalSince(builtAt) > Self.staleAfter else { return }
        self.builtAt = Date()
        changed()
    }

    /// A refresh a little later, once: several kept dictations in a row cost one rebuild.
    public func changed() {
        guard rebuilding == nil else { return }
        rebuilding = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            await self?.finishRebuild()
        }
    }

    private func finishRebuild() async {
        rebuilding = nil
        await refresh()
    }

    // MARK: Dictation

    public func personalization(for context: DictationContext, heard: String) async -> DictationPersonalization? {
        guard context.kind == .dictate || context.kind == .voiceNote else { return nil }
        refreshIfStale()
        let settings = await settings()
        let category = AppCategory.of(bundleID: context.target.bundleID, url: context.target.url)
        let language = Self.languageLabel(context, heard: heard)
        guard let card = settings.styleCard(category, language: language), card.enabled else { return nil }
        let rules = card.rules.isEmpty ? traits(for: category).rules : card.rules
        let examples = card.examples ? index.examples(for: heard, category: category) : []
        let result = DictationPersonalization(rules: rules, examples: examples)
        return result.isEmpty ? nil : result
    }

    public func respell(_ text: String) async -> (text: String, changed: Int) {
        guard await settings().personalSpellings else { return (text, 0) }
        refreshIfStale()
        let result = spellings.respell(text)
        if result.changed > 0, await settings().measure { await stats?.add(StatName.dictationRespelled, result.changed) }
        return result
    }

    /// A meeting's romanized line in your spellings (not counted with dictation's).
    public func respellLine(_ text: String) async -> String {
        guard await settings().personalSpellings else { return text }
        refreshIfStale()
        return spellings.respell(text).text
    }

    public func tidied(romanizing: Bool, fellBack: Bool) async {
        guard romanizing, await settings().measure, let stats else { return }
        await stats.add(StatName.dictationRomanized)
        if fellBack { await stats.add(StatName.dictationRomanizeFallback) }
    }

    /// "English", "Hinglish"…: the language as Mindora names it, guessed for Mixed and Automatic.
    static func languageLabel(_ context: DictationContext, heard: String) -> String {
        let configured = MindoraConfig.Dictation.LanguageChoice(language: context.language, script: context.script).title
        return LanguageGuess.label(for: heard, configured: configured)
    }

    // MARK: What the pane shows

    /// The traits measured in one kind of app (from what you kept).
    public func traits(for category: AppCategory) -> StyleTraits {
        StyleTraits.measure(pairs.filter { $0.category == category }.map(\.kept))
    }

    /// Every kind of app with kept dictations, and its traits.
    public func allTraits() -> [AppCategory: StyleTraits] {
        Dictionary(uniqueKeysWithValues: Set(pairs.map(\.category)).map { ($0, traits(for: $0)) })
    }

    /// Rules waiting for your OK.
    public func proposals() async -> [RuleProposal] {
        let settings = await settings()
        var existing: [AppCategory: [String]] = [:]
        for (key, card) in settings.styleCards {
            if let category = AppCategory(rawValue: String(key.split(separator: ".").first ?? "")) { existing[category, default: []] += card.rules }
        }
        return EditRules.proposals(pairs, dismissed: Set(settings.dismissedProposals), existing: existing)
    }

    /// How many of your spellings are known (for the pane).
    public var spellingCount: Int { spellings.preferred.count }
}
