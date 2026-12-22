import Foundation

/// The words a user adds in Settings → Meetings so names, products and acronyms come out right.
/// Each entry is a word, optionally followed by how it tends to be misheard: `Mindora: Mind ora, Mendora`.
public struct CustomWords: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public var word: String
        public var aliases: [String]
    }

    public let entries: [Entry]
    /// Each spelling's pattern, longest first, compiled once (Q3: once per caption before, 4–8 a
    /// second per word while people talk).
    private let rules: [WholeWordRule]

    public init(_ lines: [String]) {
        let entries = lines.compactMap { line -> Entry? in
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let word = parts.first, !word.isEmpty else { return nil }
            let aliases = parts.count > 1
                ? parts[1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                : []
            return Entry(word: word, aliases: aliases)
        }
        self.entries = entries
        rules = entries.flatMap { entry in ([entry.word] + entry.aliases).map { ($0, entry.word) } }
            .sorted { $0.0.count > $1.0.count }
            .compactMap { WholeWordRule(heard: $0.0, write: $0.1) }
    }

    public static func == (a: CustomWords, b: CustomWords) -> Bool { a.entries == b.entries }

    /// The text with each custom word spelled as the user wrote it: recognizers boost the word
    /// but not its case ("parakeet"), and listed aliases become the word. Whole words only,
    /// case-insensitive; longer phrases first so "Mind ora" wins over "ora".
    public func apply(to text: String) -> String {
        guard !rules.isEmpty, !text.isEmpty else { return text }
        return rules.reduce(text) { $1.apply(to: $0) }
    }
}

/// A whole-word, case-insensitive replacement, compiled once.
struct WholeWordRule: Sendable {
    let regex: NSRegularExpression
    let template: String

    init?(heard: String, write: String) {
        let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: heard) + "(?![\\p{L}\\p{N}])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        self.regex = regex
        template = NSRegularExpression.escapedTemplate(for: write)
    }

    func apply(to text: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }
}
