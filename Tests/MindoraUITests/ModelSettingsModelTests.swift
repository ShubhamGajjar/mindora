import Foundation
import MindoraCore
import Testing
@testable import MindoraUI

/// A backend that only lists models.
private struct ListingProvider: ModelProvider {
    let id: ProviderID
    let name: String
    let kind: ProviderKind
    let list: [String]

    func models() async throws -> [String] { list }

    func complete(_ messages: [ChatMessage], model: String, maxTokens: Int) async throws -> ChatReply {
        ChatReply(text: "hi", provider: id, model: model)
    }
}

@MainActor
@Suite struct ModelSettingsModelTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-settings-\(UUID().uuidString)", directoryHint: .isDirectory)

    func makeModel() throws -> (ModelSettingsModel, ConfigStore) {
        let config = try ConfigStore(url: folder.appending(path: "config.json"))
        let providers: [any ModelProvider] = [
            ListingProvider(id: .ollama, name: "Ollama", kind: .local, list: ["gemma4:26b"]),
            ListingProvider(id: .anthropic, name: "Anthropic", kind: .cloud, list: ["claude-opus-5-5"]),
        ]
        let router = ModelRouter(config: config) { _ in providers }
        let secrets = InMemorySecretStore()
        let model = ModelSettingsModel(
            config: config, router: router, store: try Store.inMemory(), secrets: secrets, catalog: ProviderCatalog(secrets: secrets),
            discover: { DiscoveryReport(memoryBytes: 0, models: []) })
        return (model, config)
    }

    /// Waits up to two seconds for `condition`.
    func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func changingTheModeRefreshesTheProviders() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, _) = try makeModel()
        let watcher = Task { await model.watch() }
        defer { watcher.cancel() }
        #expect(await eventually { !model.providers.isEmpty })
        #expect(model.cloudModels.isEmpty)  // Local only: cloud models aren't even listed.

        model.update { $0.models.routing = .auto }
        #expect(await eventually { model.cloudModels == [ModelChoice(provider: .anthropic, model: "claude-opus-5-5")] })
    }

    @Test func aFailedSaveShowsTheSettingReallyInEffect() async throws {
        let (model, config) = try makeModel()
        // A folder that can't be written to, so the save fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        model.update { $0.models.routing = .auto }
        #expect(model.config.models.routing == .auto)  // Shown at once…
        #expect(await eventually { model.problem != nil })
        #expect(model.config.models.routing == .localOnly)  // …and put back when the save fails.
        #expect(await config.config.models.routing == .localOnly)
    }
}
