import Foundation

extension MindoraConfig {
    /// Model quality (MQ1–MQ5): the `quality` section of `config.json`. Read leniently: a bad hand
    /// edit costs only the value it broke.
    ///
    /// ```json
    /// "quality": {
    ///   "measure": true, "replay": true, "contextualWords": true, "proposeTemplates": true,
    ///   "checkSummaries": true, "recheckFlagged": true, "keepDictationEdits": true,
    ///   "styleCards": { "chat": { "enabled": true, "rules": ["Starts lowercase."], "examples": true } },
    ///   "personalSpellings": true, "categoryWordCounts": true, "autocompleteInstructions": { "chat": "…" }
    /// }
    /// ```
    public struct Quality: Codable, Sendable, Equatable {
        /// One style card (MQ5): rules measured from what you kept, shown and editable, used only
        /// once you turn it on.
        public struct StyleCard: Codable, Sendable, Equatable {
            public var enabled = false
            /// Plain rules, as the card shows them ("Starts lowercase.").
            public var rules: [String] = []
            /// Two of your own past dictations in this kind of app go with the rules, as examples.
            public var examples = true

            public init(enabled: Bool = false, rules: [String] = [], examples: Bool = true) {
                self.enabled = enabled
                self.rules = rules
                self.examples = examples
            }

            public init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
                rules = ((try? c.decodeIfPresent([String].self, forKey: .rules)) ?? [])
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                examples = (try? c.decodeIfPresent(Bool.self, forKey: .examples)) ?? true
            }
        }

        /// Count how suggestions, dictations and summaries fare (MQ1): numbers only, never text.
        public var measure = true
        /// Replay sealed history through the models to score them, only plugged in and idle (MQ1).
        public var replay = true
        /// A short word list per meeting and per dictation for the speech models, the romanizer and
        /// the summary (MQ2). Off, every meeting and dictation gets your custom words, as before.
        public var contextualWords = true
        /// Draft a template for a recurring meeting you keep editing, for your review (MQ3).
        public var proposeTemplates = true
        /// Check every summary point's names, numbers and dates against the transcript (MQ4).
        public var checkSummaries = true
        /// Ask the local model about the points the check flagged, plugged in (MQ4).
        public var recheckFlagged = true
        /// Keep what was heard and what you kept for each dictation, sealed, for 30 days (MQ5).
        public var keepDictationEdits = true
        /// Your style per kind of app, keyed by `AppCategory` ("chat") or category and language
        /// ("chat.Hinglish") (MQ5).
        public var styleCards: [String: StyleCard] = [:]
        /// Rule proposals you dismissed, by their id (MQ5).
        public var dismissedProposals: [String] = []
        /// Swap a romanized word to the spelling you use most (MQ5).
        public var personalSpellings = true
        /// Word choice weighs your words in this kind of app (MQ5).
        public var categoryWordCounts = true
        /// Extra "About you" lines per kind of app, keyed by `AppCategory` (MQ5).
        public var autocompleteInstructions: [String: String] = [:]

        public init() {}

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            measure = (try? c.decodeIfPresent(Bool.self, forKey: .measure)) ?? true
            replay = (try? c.decodeIfPresent(Bool.self, forKey: .replay)) ?? true
            contextualWords = (try? c.decodeIfPresent(Bool.self, forKey: .contextualWords)) ?? true
            proposeTemplates = (try? c.decodeIfPresent(Bool.self, forKey: .proposeTemplates)) ?? true
            checkSummaries = (try? c.decodeIfPresent(Bool.self, forKey: .checkSummaries)) ?? true
            recheckFlagged = (try? c.decodeIfPresent(Bool.self, forKey: .recheckFlagged)) ?? true
            keepDictationEdits = (try? c.decodeIfPresent(Bool.self, forKey: .keepDictationEdits)) ?? true
            // Each card on its own: one that doesn't read costs only itself.
            let cards = (try? c.decodeIfPresent([String: JSONValue].self, forKey: .styleCards)) ?? [:]
            styleCards = cards.compactMapValues { value in
                (try? JSONEncoder().encode(value)).flatMap { try? JSONDecoder().decode(StyleCard.self, from: $0) }
            }
            dismissedProposals = ((try? c.decodeIfPresent([String].self, forKey: .dismissedProposals)) ?? []).filter { !$0.isEmpty }
            personalSpellings = (try? c.decodeIfPresent(Bool.self, forKey: .personalSpellings)) ?? true
            categoryWordCounts = (try? c.decodeIfPresent(Bool.self, forKey: .categoryWordCounts)) ?? true
            autocompleteInstructions = ((try? c.decodeIfPresent([String: String].self, forKey: .autocompleteInstructions)) ?? [:])
                .filter { AppCategory(rawValue: $0.key) != nil }
                .mapValues { String($0.prefix(MindoraConfig.Autocomplete.Personalization.instructionsLimit)) }
        }

        /// The card for a kind of app in a language: the language's own, else the category's.
        public func styleCard(_ category: AppCategory, language: String?) -> StyleCard? {
            if let language, let card = styleCards["\(category.rawValue).\(language)"] { return card }
            return styleCards[category.rawValue]
        }
    }
}
