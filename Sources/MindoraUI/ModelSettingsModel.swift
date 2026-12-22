import Foundation
import MindoraCore
import Observation

/// Settings → Models (M0.3): the routing mode, local servers, API keys, the
/// models already on this Mac, and usage.
@Observable
public final class ModelSettingsModel {
    public struct KeyTest: Equatable {
        public var ok: Bool
        public var message: String
    }

    public private(set) var config = MindoraConfig()
    public private(set) var providers: [ProviderStatus] = []
    public private(set) var discovery: DiscoveryReport?
    public private(set) var usage: [UsageTotal] = []
    /// Cloud providers with a key in the Keychain.
    public private(set) var savedKeys: Set<ProviderID> = []
    public private(set) var keyTests: [ProviderID: KeyTest] = [:]
    public private(set) var testing: Set<ProviderID> = []
    public private(set) var isRefreshing = false
    public private(set) var isScanning = false
    /// Something that failed, shown until dismissed.
    public var problem: String?
    /// What's typed into each key field and not saved yet.
    public var keyDrafts: [ProviderID: String] = [:]

    private let configStore: ConfigStore
    private let router: ModelRouter
    private let store: Store
    private let secrets: any SecretStore
    private let catalog: ProviderCatalog
    private let discover: @Sendable () async -> DiscoveryReport

    public init(
        config: ConfigStore, router: ModelRouter, store: Store, secrets: any SecretStore, catalog: ProviderCatalog,
        discover: @escaping @Sendable () async -> DiscoveryReport
    ) {
        configStore = config
        self.router = router
        self.store = store
        self.secrets = secrets
        self.catalog = catalog
        self.discover = discover
    }

    // MARK: - Loading

    /// Follows the config while the window is open, refreshing the backends when model settings change.
    public func watch() async {
        var savedModels: MindoraConfig.Models?
        for await config in await configStore.changes() {
            self.config = config
            // Compared with the last saved value, not `self.config`, which `update` changes first.
            if config.models != savedModels {
                savedModels = config.models
                await refreshProviders()
            }
        }
    }

    public func refreshProviders() async {
        isRefreshing = true
        providers = await router.status()
        let secrets = secrets
        savedKeys = await Task.detached {
            Set(CloudProviders.all.map(\.id).filter { Self.savedKey(in: secrets, for: $0) != nil })
        }.value
        isRefreshing = false
    }

    public func refreshUsage() async {
        usage = (try? await store.usageTotals(since: Date().addingTimeInterval(-30 * 86_400))) ?? []
    }

    public func scan() async {
        isScanning = true
        discovery = await discover()
        isScanning = false
    }

    // MARK: - Changing settings

    /// Applies the change right away in the window and saves it to `config.json`.
    public func update(_ change: @escaping @Sendable (inout MindoraConfig) -> Void) {
        var local = config
        change(&local)
        config = local
        Task {
            do {
                try await configStore.update(change)
            } catch {
                config = await configStore.config  // Show what's really in effect.
                problem = "Settings couldn't be saved, so nothing changed: \(error)"
            }
        }
    }

    public func saveKey(_ id: ProviderID) async {
        let key = (keyDrafts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        do {
            try await setSecret(key, for: id)
        } catch {
            problem = "The key couldn't be saved in the Keychain: \(error)"
            return
        }
        keyDrafts[id] = nil
        if id == .anthropic, config.models.cloudFallback == nil {
            // Auto's fallback once there's a key; nothing is sent until you choose Auto.
            update { $0.models.cloudFallback = ModelChoice(provider: .anthropic, model: AnthropicProvider.defaultModel) }
        }
        await refreshProviders()
    }

    public func removeKey(_ id: ProviderID) async {
        do {
            try await setSecret(nil, for: id)
        } catch {
            problem = "The key couldn't be removed from the Keychain: \(error)"
            return
        }
        keyTests[id] = nil
        if config.models.cloudFallback?.provider == id {
            update { $0.models.cloudFallback = nil }
        }
        await refreshProviders()
    }

    /// Lists the provider's models with the typed key, or the saved one. Sends no data and spends no tokens.
    public func testKey(_ id: ProviderID) async {
        let draft = (keyDrafts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let secrets = secrets
        let saved = draft.isEmpty ? await Task.detached { Self.savedKey(in: secrets, for: id) }.value : nil
        guard let key = draft.isEmpty ? saved : draft, let provider = catalog.cloudProvider(id, key: key) else {
            keyTests[id] = KeyTest(ok: false, message: "Paste a key first.")
            return
        }
        testing.insert(id)
        defer { testing.remove(id) }
        do {
            let models = try await provider.models()
            keyTests[id] = KeyTest(ok: true, message: "The key works: \(models.count) models available.")
        } catch {
            keyTests[id] = KeyTest(ok: false, message: String(describing: error))
        }
    }

    // The Keychain can block, on a locked keychain or an access prompt, so it's never called on the main actor.

    nonisolated private static func savedKey(in secrets: any SecretStore, for id: ProviderID) -> String? {
        guard let key = (try? secrets.secret(CloudProviders.keyAccount(id))) ?? nil, !key.isEmpty else { return nil }
        return key
    }

    private func setSecret(_ value: String?, for id: ProviderID) async throws {
        let secrets = secrets
        try await Task.detached { try secrets.setSecret(value, for: CloudProviders.keyAccount(id)) }.value
        await router.forgetProviders()  // Used from the next request (the router keeps them a minute, Q4).
    }

    // MARK: - Choices

    public var localProviders: [ProviderStatus] { providers.filter { $0.kind == .local } }

    /// Models of running local servers, embedding models left out.
    public var localChatModels: [ModelChoice] {
        choices(from: localProviders).filter { !$0.model.lowercased().contains("embed") }
    }

    /// Everything Manual mode could pin: running local models, and cloud models the mode allows.
    public var pinnableModels: [ModelChoice] {
        choices(from: providers.filter { $0.allowed }).filter { !$0.model.lowercased().contains("embed") }
    }

    public var cloudModels: [ModelChoice] {
        choices(from: providers.filter { $0.kind == .cloud && $0.allowed })
    }

    /// The choices, plus the current one when its server isn't answering, so a picker never shows blank.
    public func options(_ choices: [ModelChoice], keeping current: ModelChoice?) -> [ModelChoice] {
        guard let current, !choices.contains(current) else { return choices }
        return [current] + choices
    }

    public func label(_ choice: ModelChoice) -> String {
        let available = providers.contains { $0.id == choice.provider && $0.models.contains(choice.model) }
        return "\(choice.provider.displayName) · \(choice.model)" + (available ? "" : " (not available now)")
    }

    private func choices(from providers: [ProviderStatus]) -> [ModelChoice] {
        providers.flatMap { status in status.models.map { ModelChoice(provider: status.id, model: $0) } }
    }
}
