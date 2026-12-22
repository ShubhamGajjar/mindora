import Foundation
import Testing
@testable import MindoraCore

/// M1.9: a model chosen per job, and the speech model per job.
@Suite struct JobModelTests {
    let ollama = FakeProvider(.ollama, kind: .local, models: ["llama3.2:3b", "gemma4:26b"])
    let cloud = FakeProvider(.anthropic, kind: .cloud, models: ["claude-opus-5-5"])

    func router(_ models: MindoraConfig.Models) throws -> ModelRouter {
        let url = FileManager.default.temporaryDirectory.appending(path: "mindora-jobs-\(UUID().uuidString)/config.json")
        let config = try ConfigStore(url: url) { MindoraConfig(models: models) }
        let all: [any ModelProvider] = [ollama, cloud]
        // A 64 GB Mac, so Automatic's per-job pick doesn't depend on the machine running the tests.
        return ModelRouter(config: config, memoryBytes: 64 << 30) { _ in all }
    }

    func names(_ plan: [(any ModelProvider, String)]) -> [String] { plan.map { "\($0.0.id)/\($0.1)" } }

    @Test func aJobsChoiceGoesFirstAndTheUsualCandidatesFollow() async throws {
        var models = MindoraConfig.Models(routing: .localOnly)
        models.setJob(.summary, ModelChoice(provider: .ollama, model: "llama3.2:3b"))
        let router = try router(models)
        let summary = try await router.plan(for: ChatRequest(messages: [.user("t")], purpose: .summary, privacy: .local))
        #expect(names(summary) == ["ollama/llama3.2:3b", "ollama/gemma4:26b"])
        // Other jobs stay Automatic.
        #expect(names(try await router.plan(for: ChatRequest(messages: [.user("Hi")]))) == ["ollama/gemma4:26b"])
        // Automatic clean-up takes the small fast model on the same server.
        let cleanup = try await router.plan(for: ChatRequest(messages: [.user("t")], purpose: .transcript, privacy: .local))
        #expect(names(cleanup) == ["ollama/llama3.2:3b"])
    }

    @Test func aForbiddenCloudChoiceIsPassedOverNotAnError() async throws {
        var models = MindoraConfig.Models(routing: .localOnly)
        models.setJob(.chat, ModelChoice(provider: .anthropic, model: "claude-opus-5-5"))
        let router = try router(models)
        #expect(names(try await router.plan(for: ChatRequest(messages: [.user("Hi")]))) == ["ollama/gemma4:26b"])
        #expect(cloud.log.isEmpty)
        // Private text never goes to a cloud choice, even in Auto.
        var auto = MindoraConfig.Models(routing: .auto)
        auto.setJob(.dictation, ModelChoice(provider: .anthropic, model: "claude-opus-5-5"))
        let plan = try await self.router(auto).plan(for: ChatRequest(messages: [.user("x")], purpose: .dictation, privacy: .local))
        // Automatic gives clean-up the small fast model.
        #expect(names(plan) == ["ollama/llama3.2:3b"])
    }

    @Test func aRequestThatNamesAModelBeatsTheJobsChoice() async throws {
        var models = MindoraConfig.Models(routing: .auto)
        models.setJob(.chat, ModelChoice(provider: .ollama, model: "llama3.2:3b"))
        let plan = try await router(models).plan(for: ChatRequest(messages: [.user("Hi")], model: ModelChoice(provider: .ollama, model: "gemma4:26b")))
        #expect(names(plan) == ["ollama/gemma4:26b"])
    }

    @Test func aJobsChoiceWorksInManualEvenWithoutAPin() async throws {
        var models = MindoraConfig.Models(routing: .manual)
        models.setJob(.chat, ModelChoice(provider: .ollama, model: "llama3.2:3b"))
        #expect(names(try await router(models).plan(for: ChatRequest(messages: [.user("Hi")]))) == ["ollama/llama3.2:3b"])
    }

    @Test func choicesRoundTripAndOldFilesDecode() throws {
        var config = MindoraConfig()
        config.models.setJob(.transcript, ModelChoice(provider: .lmStudio, model: "qwen3-8b"))
        config.meetings.speechModel = .nemotron
        config.dictation.speechModel = .parakeet
        let decoded = try JSONDecoder().decode(MindoraConfig.self, from: JSONEncoder().encode(config))
        #expect(decoded.models.job(.transcript) == ModelChoice(provider: .lmStudio, model: "qwen3-8b"))
        #expect(decoded.models.job(.chat) == nil)
        #expect(decoded.meetings.speechModel == .nemotron && decoded.dictation.speechModel == .parakeet)
        let old = try JSONDecoder().decode(MindoraConfig.self, from: Data(#"{"models":{"routing":"auto"},"meetings":{"speechModel":"whisper"}}"#.utf8))
        #expect(old.models.jobs.isEmpty && old.meetings.speechModel == .auto && old.dictation.speechModel == .auto)
    }

    @Test func theRecognizerIsBuiltForTheChosenModel() {
        #expect(SpeechModelChoice.recognizerLanguage(.auto, language: "en") == "en")
        #expect(SpeechModelChoice.recognizerLanguage(.auto, language: "hi") == "hi")
        #expect(SpeechModelChoice.recognizerLanguage(.parakeet, language: "hi") == "en")
        #expect(SpeechModelChoice.recognizerLanguage(.nemotron, language: "en") == "auto")
        #expect(SpeechModelChoice.recognizerLanguage(.nemotron, language: "gu") == "gu")
        #expect(SpeechModelChoice.auto.resolved(for: "en") == .parakeet && SpeechModelChoice.auto.resolved(for: "auto") == .nemotron)
    }
}
