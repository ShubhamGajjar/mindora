import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// A backend that records every call and can be told to fail.
final class FakeProvider: ModelProvider {
    let id: ProviderID
    let name: String
    let kind: ProviderKind
    private let modelList: [String]
    private let fails: Bool
    private let down: Bool
    private let calls = Mutex<[String]>([])

    /// `fails`: lists its models but can't answer. `down`: the server isn't running at all.
    init(_ id: ProviderID, kind: ProviderKind, models: [String], fails: Bool = false, down: Bool = false) {
        self.id = id
        name = id.rawValue
        self.kind = kind
        modelList = models
        self.fails = fails
        self.down = down
    }

    var log: [String] { calls.withLock { $0 } }

    func models() async throws -> [String] {
        calls.withLock { $0.append("models") }
        if down { throw ChatClientError.unreachable("connection refused") }
        return modelList
    }

    func complete(_ messages: [ChatMessage], model: String, maxTokens: Int) async throws -> ChatReply {
        calls.withLock { $0.append("complete \(model)") }
        if fails || down { throw ChatClientError.unreachable("down") }
        return ChatReply(text: "hello from \(name)", provider: id, model: model, usage: TokenUsage(inputTokens: 10, outputTokens: 2))
    }
}

@Suite struct ModelRouterTests {
    let local = FakeProvider(.ollama, kind: .local, models: ["nomic-embed-text", "gemma4:26b"])
    let cloud = FakeProvider(.anthropic, kind: .cloud, models: ["claude-opus-5-5"])

    func router(_ models: MindoraConfig.Models, providers: [any ModelProvider]? = nil, store: Store? = nil) throws -> ModelRouter {
        let url = FileManager.default.temporaryDirectory.appending(path: "mindora-router-\(UUID().uuidString)/config.json")
        let config = try ConfigStore(url: url) { MindoraConfig(models: models) }
        let all = providers ?? [local, cloud]
        return ModelRouter(config: config, store: store, memoryBytes: 64 << 30) { _ in all }
    }

    /// Q4: the model lists are reused for a while, not fetched on every request.
    @Test func modelListsAreReusedAcrossRequests() async throws {
        let local = FakeProvider(.ollama, kind: .local, models: ["gemma4:26b"])
        let router = try router(.init(routing: .localOnly), providers: [local])
        for _ in 0..<3 { _ = try await router.complete(ChatRequest(messages: [.user("Hi")])) }
        #expect(local.log.filter { $0 == "models" }.count == 1)
    }

    /// Q4: a cancelled request stops; no further candidates are tried.
    @Test func aCancelledRequestTriesNoOtherModels() async throws {
        let first = FakeProvider(.lmStudio, kind: .local, models: ["a"], fails: true)
        let second = FakeProvider(.ollama, kind: .local, models: ["b"])
        let router = try router(.init(routing: .localOnly), providers: [first, second])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await router.complete(ChatRequest(messages: [.user("Hi")]))
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(!second.log.contains { $0.hasPrefix("complete") })
    }

    /// Q4: an unknown chip on Apple silicon isn't ranked as an Intel Mac.
    @Test func anUnknownChipIsNotTheIntelTier() {
        #if arch(arm64)
        #expect(MacSpecs(memoryBytes: 64 << 30).chipClass == .apple)
        #endif
        #expect(MacSpecs(memoryBytes: 64 << 30, chip: "Intel(R) Core(TM) i7").chipClass == .basic)
    }

    @Test func localOnlyNeverContactsTheCloud() async throws {
        let router = try router(.init(routing: .localOnly, cloudFallback: ModelChoice(provider: .anthropic, model: "claude-opus-5-5")))
        let reply = try await router.complete(ChatRequest(messages: [.user("Hi")]))
        #expect(reply.provider == .ollama)
        #expect(reply.model == "gemma4:26b")  // The embedding model is skipped.
        await #expect(throws: ModelError.self) {
            _ = try await router.complete(ChatRequest(messages: [.user("Hi")], model: ModelChoice(provider: .anthropic, model: "claude-opus-5-5")))
        }
        #expect(cloud.log.isEmpty)  // Not even its model list.
        let status = await router.status()
        #expect(status.first { $0.id == .anthropic }?.allowed == false)
        #expect(cloud.log.isEmpty)
    }

    @Test func autoUsesTheCloudOnlyWhenLocalFailsAndPrivacyAllows() async throws {
        let failing = FakeProvider(.ollama, kind: .local, models: ["gemma4:26b"], fails: true)
        let router = try router(
            .init(routing: .auto, cloudFallback: ModelChoice(provider: .anthropic, model: "claude-opus-5-5")),
            providers: [failing, cloud])
        let reply = try await router.complete(ChatRequest(messages: [.user("Hi")]))
        #expect(reply.provider == .anthropic)
        #expect(failing.log.contains("complete gemma4:26b"))  // Local was tried first.

        // A meeting transcript (privacy local) must not go to the cloud, even in Auto.
        await #expect(throws: ChatClientError.unreachable("down")) {
            _ = try await router.complete(ChatRequest(messages: [.user("transcript")], purpose: .summary, privacy: .local))
        }
        #expect(cloud.log.filter { $0.hasPrefix("complete") }.count == 1)
    }

    @Test func manualUsesThePinAndRespectsPrivacy() async throws {
        let router = try router(.init(routing: .manual, pinned: ModelChoice(provider: .anthropic, model: "claude-opus-5-5")))
        #expect(try await router.complete(ChatRequest(messages: [.user("Hi")])).provider == .anthropic)
        await #expect(throws: ModelError.self) {
            _ = try await router.complete(ChatRequest(messages: [.user("transcript")], privacy: .local))
        }
        #expect(local.log.isEmpty)  // Manual means the pin and nothing else.
    }

    @Test func manualWithoutAPinExplainsWhatToDo() async throws {
        let router = try router(.init(routing: .manual))
        await #expect(throws: ModelError.noModelAvailable("Manual mode needs a pinned model; choose one in Settings → Models.")) {
            _ = try await router.complete(ChatRequest(messages: [.user("Hi")]))
        }
    }

    @Test func preferredLocalModelGoesFirst() async throws {
        let ollama = FakeProvider(.ollama, kind: .local, models: ["llama3.2:3b", "gemma4:26b"])
        let router = try router(
            .init(routing: .localOnly, preferredLocal: ModelChoice(provider: .ollama, model: "llama3.2:3b")), providers: [ollama])
        let plan = try await router.plan(for: ChatRequest(messages: [.user("Hi")]))
        #expect(plan.map { "\($0.0.id)/\($0.1)" } == ["ollama/llama3.2:3b", "ollama/gemma4:26b"])
    }

    @Test func preferredModelIsSkippedWhenItsServerDoesntHaveIt() async throws {
        let router = try router(.init(routing: .localOnly, preferredLocal: ModelChoice(provider: .ollama, model: "llama3.2:3b")))
        let plan = try await router.plan(for: ChatRequest(messages: [.user("Hi")]))
        #expect(plan.map { "\($0.0.id)/\($0.1)" } == ["ollama/gemma4:26b"])
    }

    @Test func doctorChecksThatTheChosenServerAnswers() async throws {
        let down = FakeProvider(.ollama, kind: .local, models: ["gemma4:26b"], down: true)
        let preferred = try router(
            .init(routing: .localOnly, preferredLocal: ModelChoice(provider: .ollama, model: "gemma4:26b")), providers: [down])
        #expect(await DoctorChecks.models(preferred, mode: .localOnly).ok == false)

        let pinned = try router(.init(routing: .manual, pinned: ModelChoice(provider: .ollama, model: "gemma4:26b")), providers: [down])
        let check = await DoctorChecks.models(pinned, mode: .manual)
        #expect(check.ok == false)
        #expect(check.detail.contains("isn't answering"))

        let missing = try router(.init(routing: .manual, pinned: ModelChoice(provider: .ollama, model: "qwen3:8b")))
        #expect(await DoctorChecks.models(missing, mode: .manual).detail.contains("doesn't have that model"))

        let healthy = try router(.init(routing: .localOnly))
        #expect(await DoctorChecks.models(healthy, mode: .localOnly) == DoctorReport.Check(name: "models", ok: true, detail: "localOnly: ollama, gemma4:26b"))
    }

    @Test func statusDoesntContactTheCloud() async throws {
        let router = try router(.init(routing: .manual, pinned: ModelChoice(provider: .anthropic, model: "claude-opus-5-5")))
        #expect(await DoctorChecks.models(router, mode: .manual, contactCloud: false).ok)
        #expect(cloud.log.isEmpty)
    }

    @Test func recordsEveryCallInTheUsageLog() async throws {
        let store = try Store.inMemory()
        let router = try router(.init(routing: .localOnly), store: store)
        _ = try await router.complete(ChatRequest(messages: [.user("Hi")]))
        _ = try await router.complete(ChatRequest(messages: [.user("Again")], purpose: .summary))
        let totals = try await store.usageTotals(since: .distantPast)
        #expect(totals == [UsageTotal(provider: "ollama", model: "gemma4:26b", calls: 2, failures: 0, inputTokens: 20, outputTokens: 4)])
    }
}
