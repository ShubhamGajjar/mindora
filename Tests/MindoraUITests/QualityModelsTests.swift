import Foundation
import Testing

@testable import MindoraCore
@testable import MindoraUI

// MQ1's Quality card and MQ5's Your style: what they read and what they save.

@MainActor
@Suite struct QualityModelsTests {
    @Test func theQualityCardReadsTheCounters() async throws {
        let store = try Store.inMemory()
        try await store.countStats([StatName.dictationEditWords: 100, StatName.dictationEditChanged: 7, StatName.autocompleteShown: 10, StatName.autocompleteTaken: 4])
        let model = QualityCardModel(store: store)
        await model.load(days: 7)
        #expect(model.report.postEdit.rate == 0.07)
        #expect(model.report.acceptance.rate == 0.4)
    }

    @Test func yourStyleSavesCardsAcceptsAndDismissesProposals() async throws {
        let config = ConfigStore.memoryOnly(url: FileManager.default.temporaryDirectory.appending(path: "style-\(UUID().uuidString).json"))
        let model = DictationStyleModel(config: config, profiles: nil)
        await model.load()
        #expect(!model.card(.chat).enabled)
        model.setEnabled(true, for: .chat)
        model.setRules("Starts lowercase.\n\nNo final period.", for: .chat)
        model.accept(RuleProposal(id: "chat:okay→ok", category: .chat, rule: "Write “ok”, not “okay”.", seen: 3))
        model.dismiss(RuleProposal(id: "email:signoff", category: .email, rule: "No sign-off.", seen: 3))
        var saved = await config.config.quality
        for _ in 0..<100 where saved.styleCards["chat"]?.rules.count != 3 || saved.dismissedProposals.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
            saved = await config.config.quality
        }
        #expect(saved.styleCards["chat"] == .init(enabled: true, rules: ["Starts lowercase.", "No final period.", "Write “ok”, not “okay”."], examples: true))
        #expect(saved.dismissedProposals == ["email:signoff"])
    }
}
