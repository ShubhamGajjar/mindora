import Foundation
import Synchronization

/// Your words written your way (M2.3): each entry's `heard` (a word or phrase as the recognizer
/// writes it) becomes `write`, matched whole-word and ignoring case.
public enum DictationDictionary {
    public static func apply(_ text: String, entries: [DictionaryEntry]) -> String {
        rules(for: entries).reduce(text) { $1.apply(to: $0) }
    }

    /// The last dictionary's compiled rules (Q3: they were compiled about three times a dictation).
    private static let cache = Mutex<(entries: [DictionaryEntry], rules: [WholeWordRule])?>(nil)

    static func rules(for entries: [DictionaryEntry]) -> [WholeWordRule] {
        if let cached = cache.withLock({ $0 }), cached.entries == entries { return cached.rules }
        // Longer phrases first, so "new york times" wins over "new york".
        let rules = entries.sorted { $0.heard.count > $1.heard.count }.compactMap { entry -> WholeWordRule? in
            let heard = entry.heard.trimmingCharacters(in: .whitespaces)
            guard !heard.isEmpty, heard != entry.write else { return nil }
            return WholeWordRule(heard: heard, write: entry.write)
        }
        cache.withLock { $0 = (entries, rules) }
        return rules
    }
}
