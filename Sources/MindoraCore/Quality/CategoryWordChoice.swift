import Foundation

extension WordChoice {
    /// Words a kind of app's own counts must hold before they weigh in (MQ5).
    public static let categoryMinimumWords = 2_000

    /// Whether a kind of app's counts hold enough words (every use counted) to weigh in.
    public static func holdsEnough(_ counts: WordCounts) -> Bool {
        counts.unigrams.values.reduce(0, +) >= categoryMinimumWords
    }

    /// The nudges of your words in this kind of app (70%) blended with all your words (30%), by
    /// token: a phrase you write only in chat rises there, and no nudge grows past either source's.
    public static func blend(global: [CompletionBias], local: [CompletionBias], localWeight: Float = 0.7) -> [CompletionBias] {
        struct Key: Hashable {
            var after: String?
            var text: String
        }
        var logits: [Key: Float] = [:]
        var order: [Key] = []
        for (entries, weight) in [(local, localWeight), (global, 1 - localWeight)] {
            for entry in entries {
                let key = Key(after: entry.after, text: entry.text)
                if logits[key] == nil { order.append(key) }
                logits[key, default: 0] += entry.logit * weight
            }
        }
        return order.map { CompletionBias(after: $0.after, text: $0.text, logit: logits[$0] ?? 0) }
            .filter { $0.logit > 0.01 }
            .sorted { $0.logit > $1.logit }
            .prefix(maxEntries)
            .map { $0 }
    }
}
