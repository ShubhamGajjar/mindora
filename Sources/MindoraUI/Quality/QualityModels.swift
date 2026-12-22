import Foundation
import MindoraCore
import Observation

/// The Quality card's numbers (MQ1) for a range: counts only, never text. Meant for Today ›
/// Statistics beside the other features' cards.
@Observable
public final class QualityCardModel {
    public private(set) var report = QualityReport()
    private let store: Store?

    public init(store: Store?) {
        self.store = store
    }

    /// The last `days` days (nil: everything counted).
    public func load(days: Int?) async {
        guard let store else { return }
        let first = days.map { days -> String in
            let calendar = Calendar.statsDays
            let start = calendar.date(byAdding: .day, value: -(max(days, 1) - 1), to: calendar.startOfDay(for: Date())) ?? Date()
            return AutocompleteStatsDelta.day(of: start, calendar: calendar)
        }
        let counters = (try? await store.statCounters(from: first)) ?? []
        report = QualityReport.build(counters, from: first)
    }
}

/// "Your style" (MQ5): each kind of app's style measured from what you kept, its card (off until
/// you turn it on), and rules proposed from your edits. Meant for Settings → Dictation.
@Observable
public final class DictationStyleModel {
    public static let categories: [AppCategory] = [.chat, .email, .notes, .documents, .code]

    public private(set) var traits: [AppCategory: StyleTraits] = [:]
    public private(set) var proposals: [RuleProposal] = []
    public private(set) var cards: [String: MindoraConfig.Quality.StyleCard] = [:]
    public private(set) var spellings = 0
    public private(set) var keepsEdits = true

    private let config: ConfigStore
    private let profiles: PersonalProfiles?

    public init(config: ConfigStore, profiles: PersonalProfiles?) {
        self.config = config
        self.profiles = profiles
    }

    public func load() async {
        let settings = await config.config.quality
        cards = settings.styleCards
        keepsEdits = settings.keepDictationEdits
        guard let profiles else { return }
        traits = await profiles.allTraits()
        proposals = await profiles.proposals()
        spellings = await profiles.spellingCount
    }

    public func card(_ category: AppCategory) -> MindoraConfig.Quality.StyleCard {
        cards[category.rawValue] ?? MindoraConfig.Quality.StyleCard()
    }

    /// The rules a card would use: yours, else the measured ones.
    public func rules(_ category: AppCategory) -> [String] {
        let card = card(category)
        return card.rules.isEmpty ? (traits[category]?.rules ?? []) : card.rules
    }

    public func setEnabled(_ on: Bool, for category: AppCategory) {
        change(category) { $0.enabled = on }
    }

    public func setExamples(_ on: Bool, for category: AppCategory) {
        change(category) { $0.examples = on }
    }

    /// Your rules, one a line; empty brings back the measured ones.
    public func setRules(_ text: String, for category: AppCategory) {
        let rules = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        change(category) { $0.rules = rules }
    }

    /// A proposal into its card's rules (the measured ones first, when the card had none).
    public func accept(_ proposal: RuleProposal) {
        let measured = traits[proposal.category]?.rules ?? []
        change(proposal.category) { card in
            if card.rules.isEmpty { card.rules = measured }
            if !card.rules.contains(proposal.rule) { card.rules.append(proposal.rule) }
        }
        proposals.removeAll { $0.id == proposal.id }
    }

    public func dismiss(_ proposal: RuleProposal) {
        proposals.removeAll { $0.id == proposal.id }
        let id = proposal.id
        Task { [config] in
            _ = try? await config.update { config in
                if !config.quality.dismissedProposals.contains(id) { config.quality.dismissedProposals.append(id) }
            }
        }
    }

    private func change(_ category: AppCategory, _ edit: @escaping @Sendable (inout MindoraConfig.Quality.StyleCard) -> Void) {
        var card = card(category)
        edit(&card)
        cards[category.rawValue] = card
        let (key, updated) = (category.rawValue, card)
        Task { [config] in _ = try? await config.update { $0.quality.styleCards[key] = updated } }
    }
}
