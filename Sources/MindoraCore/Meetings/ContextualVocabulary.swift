import Foundation
import Synchronization

/// MQ2: a short word list for each meeting and each dictation, instead of one global list for
/// everything. A list that fits the audio raises rare-word accuracy; one that doesn't adds false
/// insertions (FluidAudio's measurements), so each list holds only what this meeting or this
/// dictation is likely to say: at most 50 terms for a meeting, 20 for a dictation, most specific
/// first, common words never.
public enum ContextualVocabulary {
    public static let meetingLimit = 50
    public static let dictationLimit = 20

    /// Where a term came from, most specific first.
    public enum Source: String, Sendable, Codable, Comparable {
        case attendee, roster, alias, template, series, slide, screen, clipboard, dictionary, custom

        var rank: Int {
            switch self {
            case .attendee: 0
            case .roster: 1
            case .alias: 2
            case .template: 3
            case .series: 4
            case .slide: 5
            case .screen: 6
            case .clipboard: 7
            case .dictionary: 8
            case .custom: 9
            }
        }

        public static func < (a: Source, b: Source) -> Bool { a.rank < b.rank }
    }

    public struct Term: Sendable, Equatable, Hashable, Codable {
        public var text: String
        public var source: Source

        public init(_ text: String, _ source: Source) {
            self.text = text
            self.source = source
        }
    }

    // MARK: Meetings

    /// The meeting's list: attendees and the call's roster, their People aliases, the template's
    /// words, terms the series keeps using (seen in at least two of its meetings), slide terms, then
    /// your custom words: first those the series or the title has used, then the rest, until 50.
    public static func meeting(
        attendees: [String] = [], roster: [String] = [], aliases: [String] = [], templateWords: [String] = [], seriesTerms: [SeriesTerm] = [],
        slideTerms: [String] = [], customWords: [String] = [], title: String? = nil
    ) -> [Term] {
        var terms: [Term] = []
        terms += attendees.map { Term($0, .attendee) }
        terms += roster.map { Term($0, .roster) }
        terms += aliases.map { Term($0, .alias) }
        terms += templateWords.map { Term($0, .template) }
        terms += seriesTerms.filter { $0.count >= 2 }.sorted { $0.count > $1.count }.map { Term($0.term, .series) }
        terms += slideTerms.map { Term($0, .slide) }
        // Custom words the series or the title has used go first; the rest fill what's left.
        let used = Set((seriesTerms.map(\.term) + Eval.words(title ?? "")).map { $0.lowercased() })
        let words = CustomWords(customWords).entries.map(\.word)
        let (seen, unseen) = (words.filter { used.contains($0.lowercased()) }, words.filter { !used.contains($0.lowercased()) })
        terms += (seen + unseen).map { Term($0, .custom) }
        return limited(terms, to: meetingLimit)
    }

    /// The recognizer's lines for a meeting's list: your custom words keep their "word: alias"
    /// form (`CustomWords`), other terms go in as they are.
    public static func recognizerLines(_ terms: [Term], customWords: [String]) -> [String] {
        let custom = Dictionary(CustomWords(customWords).entries.map { ($0.word.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        return terms.map { term in
            guard term.source == .custom, let entry = custom[term.text.lowercased()], !entry.aliases.isEmpty else { return term.text }
            return entry.word + ": " + entry.aliases.joined(separator: ", ")
        }
    }

    // MARK: Dictation

    /// The dictation's list, in memory only: names in the focused window's title (a chat's or a
    /// thread's), names in what you just copied, your dictionary's spellings, then your custom words,
    /// until 20.
    public static func dictation(windowTitle: String?, clipboard: String?, dictionary: [DictionaryEntry], customWords: [String]) -> [Term] {
        var terms: [Term] = []
        terms += names(inTitle: windowTitle).map { Term($0, .screen) }
        terms += names(inText: clipboard ?? "").map { Term($0, .clipboard) }
        terms += dictionary.map(\.write).filter { !$0.isEmpty }.map { Term($0, .dictionary) }
        // Your custom words as you wrote them, "word: alias, alias" included, for the recognizer.
        terms += customWords.filter { !CustomWords([$0]).entries.isEmpty }.map { Term($0.trimmingCharacters(in: .whitespaces), .custom) }
        return limited(terms, to: dictationLimit)
    }

    // MARK: Finding terms

    /// Without duplicates (case-insensitive, the more specific source kept), common words and
    /// one-letter terms, at most `limit`.
    static func limited(_ terms: [Term], to limit: Int) -> [Term] {
        var seen = Set<String>()
        var result: [Term] = []
        for term in terms {
            let text = term.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Compared by the word itself: "Argo" and "Argo: Argos, our go" are one term.
            let key = (text.split(separator: ":", maxSplits: 1).first.map(String.init) ?? text).trimmingCharacters(in: .whitespaces).lowercased()
            guard key.count >= 2, text.count <= 120, !seen.contains(key), !commonWords.contains(key) else { continue }
            seen.insert(key)
            result.append(Term(text, term.source))
            if result.count == limit { break }
        }
        return result
    }

    /// Names in a window title: "Chat | Priya Sharma | Microsoft Teams" → Priya Sharma; "general
    /// (Channel) - Acme - Slack" → Acme. The app's own name and generic words are left out.
    public static func names(inTitle title: String?) -> [String] {
        guard let title, !title.isEmpty else { return [] }
        let parts = title.components(separatedBy: CharacterSet(charactersIn: "|–—•·")).flatMap { $0.components(separatedBy: " - ") }
        return parts.flatMap { names(inText: $0, titlePart: true) }.filter { !appNames.contains($0.lowercased()) }
    }

    /// Capitalized runs that read as names ("Priya Sharma", "Acme Corp"), and an address book's
    /// "Name <address>" forms. A lone capitalized word starting a sentence isn't one ("Could you…"),
    /// except in a window title's part, which is a name by itself ("Priya (DM)").
    public static func names(inText text: String, titlePart: Bool = false) -> [String] {
        guard !text.isEmpty else { return [] }
        var found: [String] = []
        // "Priya Sharma <priya@example.com>"
        if let regex = try? NSRegularExpression(pattern: #"([\p{Lu}][\p{L}'’-]+(?:\s+[\p{Lu}][\p{L}'’-]+){0,3})\s*<[^>@\s]+@[^>\s]+>"#) {
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let range = Range(match.range(at: 1), in: text) { found.append(String(text[range])) }
            }
        }
        var run: [String] = []
        var runAtStart = false
        var sentenceStart = true
        func flush() {
            let lone = run.count == 1 && (commonWords.contains(run[0].lowercased()) || runAtStart && !titlePart)
            if !run.isEmpty, !lone { found.append(run.joined(separator: " ")) }
            run = []
        }
        for raw in text.split(whereSeparator: { $0.isWhitespace }) {
            let token = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”'‘’()[]{}<>*_,;:!?.…#@"))
            let capitalized = token.first?.isUppercase == true && token.count >= 2 && !token.contains("@")
                && !token.allSatisfy({ $0.isUppercase || $0.isNumber }) && token.contains(where: \.isLowercase)
            if capitalized, !(run.isEmpty && commonWords.contains(token.lowercased())) {
                if run.isEmpty { runAtStart = sentenceStart }
                run.append(token)
            } else {
                flush()
            }
            if raw.last.map({ ",;:()".contains($0) }) == true { flush() }
            sentenceStart = raw.last.map { ".!?".contains($0) } ?? false
            if sentenceStart { flush() }
        }
        flush()
        var unique: [String] = []
        for name in found where !unique.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            unique.append(name)
        }
        return unique
    }

    /// A slide's terms (MQ2): its title, and the capitalized words, acronyms and product names in
    /// its text ("Argo", "OKRs", "Q3", "GPT-4"), at most 12.
    public static func slideTerms(title: String?, text: String) -> [String] {
        var terms: [String] = []
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), title.count >= 3, title.count <= 40,
            title.split(separator: " ").count <= 4
        {
            terms.append(title)
        }
        terms += candidates(in: (title ?? "") + "\n" + text)
        return Array(limited(terms.map { Term($0, .slide) }, to: 12).map(\.text))
    }

    /// Words that are likely names or terms: capitalized mid-sentence, acronyms (two or more
    /// capitals), and words mixing letters and digits; common words and short ones left out.
    public static func candidates(in text: String) -> [String] {
        tokens(in: text).filter { $0.term && !$0.sentenceStart || $0.term && !$0.nameOnly }.map(\.token)
    }

    /// Each word that could be a term, whether it starts a sentence (a line starts one too), and
    /// whether only its capital makes it one.
    static func tokens(in text: String) -> [(token: String, sentenceStart: Bool, term: Bool, nameOnly: Bool)] {
        var found: [(token: String, sentenceStart: Bool, term: Bool, nameOnly: Bool)] = []
        for line in text.split(whereSeparator: \.isNewline) {
            var sentenceStart = true
            for raw in line.split(whereSeparator: { $0.isWhitespace }) {
                let token = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”'‘’()[]{}<>*_,;:!?.…#•"))
                defer { sentenceStart = raw.last.map { ".!?".contains($0) } ?? false }
                guard token.count >= 2, token.contains(where: \.isLetter), !commonWords.contains(token.lowercased()) else { continue }
                let capitals = token.filter { $0.isLetter && $0.isUppercase }.count
                let acronym = capitals >= 2 && token.count <= 12
                let mixed = token.contains(where: \.isNumber) && token.contains(where: \.isLetter) && token.count <= 12
                let name = token.first?.isUppercase == true && token.count >= 3
                found.append((token, sentenceStart, acronym || mixed || name, !(acronym || mixed)))
            }
        }
        return found
    }

    /// The series' terms after one more meeting: each candidate counts once per meeting it came up
    /// in (a term the series already knows counts at a sentence's start too); the 40 seen most are kept.
    public static func learned(_ known: [SeriesTerm], from transcript: [TranscriptSegment]) -> [SeriesTerm] {
        let knownTerms = Set(known.map { $0.term.lowercased() })
        let lines = transcript.filter { !$0.isPartial }
        let seen = Set(lines.flatMap { candidates(in: $0.text) })
            .union(lines.flatMap { tokens(in: $0.text) }.filter { $0.term && knownTerms.contains($0.token.lowercased()) }.map(\.token))
        var terms = known
        for term in seen {
            if let index = terms.firstIndex(where: { $0.term.caseInsensitiveCompare(term) == .orderedSame }) {
                terms[index].count += 1
            } else {
                terms.append(SeriesTerm(term: term, count: 1))
            }
        }
        return Array(terms.sorted { $0.count > $1.count }.prefix(40))
    }

    /// App names that window titles end with.
    static let appNames: Set<String> = [
        "microsoft teams", "teams", "slack", "discord", "whatsapp", "messages", "mail", "outlook", "telegram", "signal", "google chrome",
        "chrome", "safari", "arc", "firefox", "notion", "obsidian", "gmail", "inbox", "chat", "channel", "new message", "zoom",
    ]

    /// The words a list never holds: the language's most common words, which a recognizer already
    /// knows and a list would only write over similar sounds.
    static let commonWords: Set<String> = [
        "the", "a", "an", "and", "or", "but", "if", "then", "so", "to", "of", "in", "on", "at", "by", "for", "with", "from", "about", "as",
        "is", "are", "was", "were", "be", "been", "it", "its", "this", "that", "these", "those", "i", "you", "he", "she", "we", "they", "me",
        "him", "her", "us", "them", "my", "your", "our", "their", "what", "when", "where", "who", "why", "how", "which", "not", "no", "yes",
        "ok", "okay", "hi", "hello", "hey", "thanks", "thank", "please", "sorry", "good", "great", "new", "re", "fw", "fwd", "all", "any",
        "some", "one", "two", "today", "tomorrow", "yesterday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday",
        "sunday", "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november",
        "december", "meeting", "call", "chat", "team", "project", "update", "notes", "agenda", "inbox", "draft", "message", "general",
        "channel", "will", "can", "just", "also", "there", "here", "now", "let", "lets", "let's", "i'm", "it's", "don't", "can't",
        "mindora", "slide", "untitled", "home", "page", "edit", "view", "file", "window", "help", "could", "would", "should", "maybe",
        "sure", "yeah", "dear", "regards", "best", "cheers", "do", "did", "does", "have", "has", "had", "get", "got", "see", "send",
    ]
}

/// The word list of the meeting recording now (MQ2), read by the speech models at the start of
/// each line: begun with the meeting's list, grown with slide terms during the call, ended when it
/// stops. In memory only.
public final class LiveMeetingTerms: Sendable {
    public static let shared = LiveMeetingTerms()

    private struct State {
        var meetingID: String?
        var terms: [String] = []
        var version = 0
    }

    private let state = Mutex(State())

    public init() {}

    public func begin(meetingID: String, terms: [String]) {
        state.withLock { state in
            state.meetingID = meetingID
            state.terms = Array(terms.prefix(ContextualVocabulary.meetingLimit))
            state.version += 1
        }
    }

    /// Adds terms (slide terms), up to the meeting's limit; returns whether the list changed.
    @discardableResult
    public func add(_ terms: [String], to meetingID: String) -> Bool {
        state.withLock { state in
            guard state.meetingID == meetingID else { return false }
            var changed = false
            for term in terms where state.terms.count < ContextualVocabulary.meetingLimit
                && !state.terms.contains(where: { $0.split(separator: ":").first.map(String.init)?.caseInsensitiveCompare(term) == .orderedSame })
            {
                state.terms.append(term)
                changed = true
            }
            if changed { state.version += 1 }
            return changed
        }
    }

    public func end(meetingID: String) {
        state.withLock { state in
            guard state.meetingID == meetingID else { return }
            state = State(version: state.version + 1)
        }
    }

    /// The list now, and its version (it rises with every change), or nil between meetings.
    public func current() -> (terms: [String], version: Int)? {
        state.withLock { $0.meetingID == nil ? nil : ($0.terms, $0.version) }
    }
}

/// How eagerly a listed term replaces what was heard (MQ2), by use.
public struct VocabularyThresholds: Sendable, Equatable {
    /// The context-biasing weight; nil keeps the speech model's default.
    public var cbw: Float?
    /// The lowest string similarity between what was heard and a term; nil keeps the default.
    public var minSimilarity: Float?

    public init(cbw: Float? = nil, minSimilarity: Float? = nil) {
        self.cbw = cbw
        self.minSimilarity = minSimilarity
    }

    /// Meetings keep FluidAudio's recall-first defaults, with its rescue floors on.
    public static let meeting = VocabularyThresholds()
    /// Dictation: a wrong replacement costs more than a miss, so the term must win on acoustics
    /// alone and look much like what was heard (FluidAudio's advice for dictation, #967).
    public static let dictation = VocabularyThresholds(cbw: 0, minSimilarity: 0.7)
}
