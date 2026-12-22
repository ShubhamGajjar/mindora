import Foundation
import Logging
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Manual, Auto or Local-only: your Q5 answer, enforced in one place (PLAN.md §5.4).
/// A request that names a model is a manual choice and gets that model in Manual and
/// Auto; only Local-only and privacy-local data can refuse it.
public enum RoutingMode: String, Codable, Sendable, CaseIterable {
    /// The pinned model for every request that doesn't name one.
    case manual
    /// Local first; the cloud fallback only when no local model answers and the data may leave the Mac.
    case auto
    /// A hard switch: cloud providers are never contacted.
    case localOnly
}

/// The cloud providers Mindora knows, with their OpenAI-compatible endpoints (Anthropic has its own API).
public enum CloudProviders {
    public struct Entry: Sendable {
        public var id: ProviderID
        public var name: String
        /// Where to get a key.
        public var keyPage: String
        public var baseURL: URL?
    }

    public static let all: [Entry] = [
        Entry(id: .anthropic, name: "Anthropic", keyPage: "platform.claude.com", baseURL: nil),
        Entry(id: .openAI, name: "OpenAI", keyPage: "platform.openai.com", baseURL: URL(string: "https://api.openai.com/v1")),
        Entry(
            id: .gemini, name: "Gemini", keyPage: "aistudio.google.com",
            baseURL: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai")),
        Entry(id: .openRouter, name: "OpenRouter", keyPage: "openrouter.ai", baseURL: URL(string: "https://openrouter.ai/api/v1")),
        Entry(id: .groq, name: "Groq", keyPage: "console.groq.com", baseURL: URL(string: "https://api.groq.com/openai/v1")),
        Entry(id: .mistral, name: "Mistral", keyPage: "console.mistral.ai", baseURL: URL(string: "https://api.mistral.ai/v1")),
    ]

    /// The Keychain account holding a provider's key.
    public static func keyAccount(_ id: ProviderID) -> String { "provider.\(id.rawValue)" }
}

extension ProviderID {
    /// The name people know it by: "LM Studio", "Anthropic", or a custom server's own name.
    public var displayName: String {
        switch self {
        case .lmStudio: return "LM Studio"
        case .ollama: return "Ollama"
        default:
            if rawValue.hasPrefix("custom:") { return String(rawValue.dropFirst("custom:".count)) }
            return CloudProviders.all.first { $0.id == self }?.name ?? rawValue
        }
    }
}

/// Builds the current set of backends from the config and the keys in the secret store.
public struct ProviderCatalog: Sendable {
    public var secrets: any SecretStore
    public var session: URLSession

    public init(secrets: any SecretStore, session: URLSession = .shared) {
        self.secrets = secrets
        self.session = session
    }

    /// Local servers first (LM Studio, Ollama, then custom local ones), then every cloud provider with a key.
    public func providers(for config: MindoraConfig) -> [any ModelProvider] {
        var providers: [any ModelProvider] = [OpenAICompatibleProvider.lmStudio(session: session), OpenAICompatibleProvider.ollama(session: session)]
        for server in config.models.customServers {
            let key = server.kind == .cloud ? try? secrets.secret(CloudProviders.keyAccount(.custom(server.name))) : nil
            providers.append(OpenAICompatibleProvider(
                id: .custom(server.name), name: server.name, kind: server.kind, baseURL: server.baseURL, apiKey: key ?? nil,
                session: session))
        }
        for entry in CloudProviders.all {
            guard let key = try? secrets.secret(CloudProviders.keyAccount(entry.id)), !key.isEmpty,
                let provider = cloudProvider(entry.id, key: key)
            else { continue }
            providers.append(provider)
        }
        return providers
    }

    /// A cloud provider using `key`; also how Settings tests a key before saving it.
    public func cloudProvider(_ id: ProviderID, key: String) -> (any ModelProvider)? {
        guard let entry = CloudProviders.all.first(where: { $0.id == id }) else { return nil }
        if id == .anthropic {
            return AnthropicProvider(apiKey: key, session: session)
        }
        guard let baseURL = entry.baseURL else { return nil }
        return OpenAICompatibleProvider(id: id, name: entry.name, kind: .cloud, baseURL: baseURL, apiKey: key, session: session)
    }
}

/// A backend as the settings window and `models.list` show it.
public struct ProviderStatus: Codable, Sendable, Equatable {
    public var id: ProviderID
    public var name: String
    public var kind: ProviderKind
    /// False when the routing mode forbids it (cloud under Local-only).
    public var allowed: Bool
    public var reachable: Bool
    public var models: [String]
    public var error: String?

    public init(
        id: ProviderID, name: String? = nil, kind: ProviderKind, allowed: Bool = true, reachable: Bool, models: [String], error: String? = nil
    ) {
        self.id = id
        self.name = name ?? id.displayName
        self.kind = kind
        self.allowed = allowed
        self.reachable = reachable
        self.models = models
        self.error = error
    }
}

/// Picks a backend and model for each request, enforcing the routing mode and
/// privacy, tries candidates in order, and records every call in the usage log.
public actor ModelRouter {
    public typealias Providers = @Sendable (MindoraConfig) async -> [any ModelProvider]

    private let config: ConfigStore
    private let providers: Providers
    private let store: Store?
    private let clock: @Sendable () -> Date
    /// This Mac's memory, for Automatic's per-job model choice (`JobModelRecommendations`).
    private let memoryBytes: Int64
    /// The providers for the last models setting, reused for a minute (Q4: building them read
    /// every cloud key from the Keychain, on every request).
    private var providerCache: (models: MindoraConfig.Models, providers: [any ModelProvider], at: ContinuousClock.Instant)?
    /// Bumped by `forgetProviders`: providers built across one aren't kept (review fix).
    private var providerGeneration = 0
    /// Each local server's model list, reused for 30 s (Q4: every request asked every server).
    private var modelLists: [ProviderID: (models: [String]?, at: ContinuousClock.Instant)] = [:]
    static let providersFor = Duration.seconds(60)
    static let modelListsFor = Duration.seconds(30)
    private let log = Logger(label: "models")

    public init(
        config: ConfigStore, store: Store? = nil, clock: @escaping @Sendable () -> Date = Date.init,
        memoryBytes: Int64 = Int64(ProcessInfo.processInfo.physicalMemory),
        providers: @escaping Providers
    ) {
        self.config = config
        self.store = store
        self.clock = clock
        self.memoryBytes = memoryBytes
        self.providers = providers
    }

    /// Answers the request with the first candidate that works.
    public func complete(_ request: ChatRequest) async throws -> ChatReply {
        let candidates = try await plan(for: request)
        var lastError: (any Error)?
        for (provider, model) in candidates {
            // Stopped by the caller (dictation's time limit, a romanized line's timeout): no more
            // candidates are tried (Q4).
            try Task.checkCancellation()
            let started = ContinuousClock.now
            do {
                let reply = try await provider.complete(request.messages, model: model, maxTokens: request.maxTokens, thinking: request.thinking)
                await record(provider: provider.id, model: reply.model, request: request, started: started, usage: reply.usage, error: nil)
                return reply
            } catch {
                await record(provider: provider.id, model: model, request: request, started: started, usage: TokenUsage(), error: error)
                // Recorded first (review fix): a stopped request's tokens still count in the usage log.
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                log.notice("\(provider.name) \(model) failed; trying the next model", metadata: ["error": "\(error)"])
                lastError = error
                if case ModelError.refused = error { throw error }  // A decline isn't fixed by asking elsewhere.
            }
        }
        if let lastError { throw lastError }
        throw ModelError.noModelAvailable(Self.noModelHint(await config.config))
    }

    /// One agent turn with tools (M4.1): the same plan as `complete` (the routing mode, the
    /// request's privacy, failover in order), among the providers that can call tools. Usage is
    /// logged like chat's.
    public func completeWithTools(_ messages: [AgentMessage], tools: [ToolSpec], request: ChatRequest) async throws -> AgentTurn {
        let candidates = try await plan(for: request).compactMap { provider, model in
            (provider as? any ToolCallingProvider).map { ($0, model) }
        }
        var lastError: (any Error)?
        for (provider, model) in candidates {
            try Task.checkCancellation()
            let started = ContinuousClock.now
            do {
                let turn = try await provider.completeWithTools(messages, tools: tools, model: model, maxTokens: request.maxTokens)
                await record(provider: provider.id, model: turn.model, request: request, started: started, usage: turn.usage, error: nil)
                return turn
            } catch {
                await record(provider: provider.id, model: model, request: request, started: started, usage: TokenUsage(), error: error)
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                log.notice("\(provider.name) \(model) failed a tool turn; trying the next model", metadata: ["error": "\(error)"])
                lastError = error
                if case ModelError.refused = error { throw error }
            }
        }
        if let lastError { throw lastError }
        throw ModelError.noModelAvailable(Self.noModelHint(await config.config))
    }

    /// Answers the request as it's written. Like `complete`, it tries candidates in order,
    /// but moves on only while nothing has been shown: a reply that fails halfway ends there.
    public nonisolated func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatStreamEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task { await self.runStream(request, continuation) }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func runStream(_ request: ChatRequest, _ continuation: AsyncThrowingStream<ChatStreamEvent, any Error>.Continuation) async {
        let candidates: [(any ModelProvider, String)]
        do {
            candidates = try await plan(for: request)
        } catch {
            continuation.finish(throwing: error)
            return
        }
        var lastError: (any Error)?
        for (provider, model) in candidates {
            let started = ContinuousClock.now
            var shown = false
            do {
                for try await event in provider.stream(request.messages, model: model, maxTokens: request.maxTokens) {
                    switch event {
                    case .text(let text):
                        shown = true
                        continuation.yield(.text(text))
                    case .done(let reply):
                        await record(provider: provider.id, model: reply.model, request: request, started: started, usage: reply.usage, error: nil)
                        continuation.yield(.done(reply))
                        continuation.finish()
                        return
                    }
                }
                throw ChatClientError.badResponse("the reply ended early")
            } catch {
                await record(provider: provider.id, model: model, request: request, started: started, usage: TokenUsage(), error: error)
                if shown || Task.isCancelled {
                    continuation.finish(throwing: error)
                    return
                }
                if case ModelError.refused = error {
                    continuation.finish(throwing: error)
                    return
                }
                log.notice("\(provider.name) \(model) failed; trying the next model", metadata: ["error": "\(error)"])
                lastError = error
            }
        }
        if let lastError {
            continuation.finish(throwing: lastError)
        } else {
            continuation.finish(throwing: ModelError.noModelAvailable(Self.noModelHint(await config.config)))
        }
    }

    /// The providers for `config`, reused while its models setting is unchanged, for a minute.
    private func currentProviders(_ config: MindoraConfig) async -> [any ModelProvider] {
        let now = ContinuousClock.now
        if let cached = providerCache, cached.models == config.models, now - cached.at < Self.providersFor { return cached.providers }
        let generation = providerGeneration
        let fresh = await providers(config)
        // A key saved or removed while these were built: used once, not kept.
        if generation == providerGeneration { providerCache = (config.models, fresh, now) }
        return fresh
    }

    /// Embeds `texts` with a local embedding model (M4.3), never a cloud one: what's embedded is
    /// your notes, meetings and documents. `knowledge.embeddingModel` when set, else the best one a
    /// running local server has. Returns "provider/model" and one vector per text.
    public func embed(_ texts: [String], as use: EmbeddingUse) async throws -> (model: String, vectors: [[Float]]) {
        let config = await config.config
        let locals = await currentProviders(config).filter { $0.kind == .local }.compactMap { $0 as? any EmbeddingProvider }
        var chosen: (any EmbeddingProvider, String)?
        if let wanted = config.knowledge.embeddingModel {
            guard let provider = locals.first(where: { $0.id == wanted.provider }) else {
                throw ModelError.noModelAvailable("the embedding model's server (\(wanted.provider)) isn't a local one Mindora knows")
            }
            chosen = (provider, wanted.model)
        } else {
            let lists = await modelLists(of: locals)
            for provider in locals {
                if let model = EmbeddingModels.pick(lists[provider.id] ?? []) {
                    chosen = (provider, model)
                    break
                }
            }
        }
        guard let (provider, model) = chosen else {
            throw ModelError.noModelAvailable("no local embedding model: add one with `ollama pull embeddinggemma` (or nomic-embed-text)")
        }
        guard !texts.isEmpty else { return ("\(provider.id.rawValue)/\(model)", []) }
        let prefix = EmbeddingModels.prefix(for: model, use)
        let vectors = try await provider.embed(texts.map { prefix + $0 }, model: model)
        guard vectors.count == texts.count else { throw ChatClientError.badResponse("\(vectors.count) embeddings for \(texts.count) texts") }
        return ("\(provider.id.rawValue)/\(model)", vectors)
    }

    /// A cloud key was saved or removed: the next request builds the providers again.
    public func forgetProviders() {
        providerCache = nil
        providerGeneration += 1
    }

    /// Each local server's models (nil when it didn't answer), asked at the same time and reused
    /// for 30 s (Q4: one after another, on every request, 2 s each when a server was off).
    private func modelLists(of locals: [any ModelProvider]) async -> [ProviderID: [String]] {
        let now = ContinuousClock.now
        var result: [ProviderID: [String]] = [:]
        var stale: [any ModelProvider] = []
        for provider in locals {
            if let cached = modelLists[provider.id], now - cached.at < Self.modelListsFor {
                if let models = cached.models { result[provider.id] = models }
            } else {
                stale.append(provider)
            }
        }
        guard !stale.isEmpty else { return result }
        let fetched = await withTaskGroup(of: (ProviderID, [String]?).self) { group in
            for provider in stale { group.addTask { (provider.id, try? await provider.models()) } }
            var all: [(ProviderID, [String]?)] = []
            for await pair in group { all.append(pair) }
            return all
        }
        // A cancelled request's lists aren't kept (review fix): they'd mark every server down for 30 s.
        let cancelled = Task.isCancelled
        for (id, models) in fetched {
            if !cancelled { modelLists[id] = (models, now) }
            if let models { result[id] = models }
        }
        return result
    }

    /// The (provider, model) pairs to try, in order. Cloud providers are never even
    /// listed under Local-only, or for privacy-local requests. Local candidates are
    /// ones their running server lists; a pin, a named model and the cloud fallback
    /// aren't checked here (that would cost a cloud round trip per request).
    public func plan(for request: ChatRequest) async throws -> [(any ModelProvider, String)] {
        let config = await config.config
        let mode = config.models.routing
        let everything = await currentProviders(config)
        let allowed = everything.filter { provider in
            provider.kind == .local || (mode != .localOnly && request.privacy != .local)
        }

        if let wanted = request.model {
            guard let provider = allowed.first(where: { $0.id == wanted.provider }) else {
                if everything.contains(where: { $0.id == wanted.provider }) {
                    throw ModelError.blocked(Self.blockReason(mode: mode, privacy: request.privacy, provider: wanted.provider))
                }
                throw ModelError.noModelAvailable("\(wanted.provider) isn't set up")
            }
            return [(provider, wanted.model)]
        }

        // A model chosen for this job goes first, while the request may use it; the job's usual
        // candidates follow, so a stopped server doesn't strand it (M1.9). A cloud choice the
        // routing mode or the request's privacy forbids is passed over: the job runs as Automatic.
        if let job = config.models.job(request.purpose), let provider = allowed.first(where: { $0.id == job.provider }) {
            var candidates: [(any ModelProvider, String)] = [(provider, job.model)]
            let rest = (try? await automaticPlan(request, config: config, everything: everything, allowed: allowed)) ?? []
            for (other, model) in rest where !(other.id == provider.id && model == job.model) {
                candidates.append((other, model))
            }
            return candidates
        }
        return try await automaticPlan(request, config: config, everything: everything, allowed: allowed)
    }

    /// The candidates without a job's own choice: the pin in Manual, else local models (the
    /// preferred one first) and, in Auto, the cloud fallback.
    private func automaticPlan(
        _ request: ChatRequest, config: MindoraConfig, everything: [any ModelProvider], allowed: [any ModelProvider]
    ) async throws -> [(any ModelProvider, String)] {
        let mode = config.models.routing
        // Transcript and dictation clean-up (local-only, small mechanical tasks) use the local models
        // when the pin is a cloud model, rather than leaving the text untidied. Anything else
        // follows the pin, or fails.
        let pinIsUsable = config.models.pinned.map { pin in allowed.contains { $0.id == pin.provider } } ?? false
        if mode == .manual, ![.transcript, .dictation].contains(request.purpose) || pinIsUsable {
            guard let pin = config.models.pinned else {
                throw ModelError.noModelAvailable("Manual mode needs a pinned model; choose one in Settings → Models.")
            }
            guard let provider = allowed.first(where: { $0.id == pin.provider }) else {
                if everything.contains(where: { $0.id == pin.provider }) {
                    throw ModelError.blocked(Self.blockReason(mode: mode, privacy: request.privacy, provider: pin.provider))
                }
                throw ModelError.noModelAvailable("the pinned provider \(pin.provider) isn't set up")
            }
            return [(provider, pin.model)]
        }

        var candidates: [(any ModelProvider, String)] = []
        func add(_ provider: any ModelProvider, _ model: String) {
            if !candidates.contains(where: { $0.0.id == provider.id && $0.1 == model }) {
                candidates.append((provider, model))
            }
        }
        let locals = allowed.filter { $0.kind == .local }
        let offered = await modelLists(of: locals)
        // The preferred model goes first, but only while its server is up and still has it.
        if let preferred = config.models.preferredLocal, let provider = locals.first(where: { $0.id == preferred.provider }),
            offered[provider.id]?.contains(preferred.model) == true
        {
            add(provider, preferred.model)
        }
        // Each server's best model for this job on this Mac (a big one for chats, a small fast one
        // for clean-up), else its general default.
        for provider in locals {
            if let models = offered[provider.id],
                let model = JobModelRecommendations.automaticModel(for: request.purpose, from: models, memoryBytes: memoryBytes)
            {
                add(provider, model)
            }
        }
        if mode == .auto, request.privacy != .local, let fallback = config.models.cloudFallback,
            let provider = allowed.first(where: { $0.id == fallback.provider && $0.kind == .cloud })
        {
            add(provider, fallback.model)
        }
        guard !candidates.isEmpty else { throw ModelError.noModelAvailable(Self.noModelHint(config)) }
        return candidates
    }

    /// Every backend with its reachability and models. Cloud ones aren't contacted while blocked.
    public func status() async -> [ProviderStatus] {
        let config = await config.config
        let providers = await providers(config)
        // Asked at once, so one slow cloud provider doesn't hold up the rest.
        return await withTaskGroup(of: (Int, ProviderStatus).self) { group in
            for (index, provider) in providers.enumerated() {
                let allowed = provider.kind == .local || config.models.routing != .localOnly
                group.addTask {
                    guard allowed else {
                        return (index, ProviderStatus(id: provider.id, name: provider.name, kind: provider.kind, allowed: false, reachable: false, models: [], error: nil))
                    }
                    do {
                        let models = try await provider.models()
                        return (index, ProviderStatus(id: provider.id, name: provider.name, kind: provider.kind, allowed: true, reachable: true, models: models, error: nil))
                    } catch {
                        return (index, ProviderStatus(
                            id: provider.id, name: provider.name, kind: provider.kind, allowed: true, reachable: false, models: [],
                            error: String(describing: error)))
                    }
                }
            }
            var result: [(Int, ProviderStatus)] = []
            for await item in group { result.append(item) }
            return result.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private func record(provider: ProviderID, model: String, request: ChatRequest, started: ContinuousClock.Instant, usage: TokenUsage, error: (any Error)?) async {
        guard let store, request.logsUsage else { return }
        let duration = ContinuousClock.now - started
        let stopped = Task.isCancelled
        let record = UsageRecord(
            at: clock(), provider: provider.rawValue, model: model, purpose: request.purpose.rawValue,
            inputTokens: usage.inputTokens, outputTokens: usage.outputTokens,
            durationMs: Int(duration / .milliseconds(1)), ok: error == nil,
            error: stopped ? "stopped by the client" : error.map { String(describing: $0) })
        // A stopped reply still spent tokens, but the database refuses writes from a cancelled
        // task, so the record is written from a task of its own.
        await Task.detached { try? await store.recordUsage(record) }.value
    }

    static func blockReason(mode: RoutingMode, privacy: ChatPrivacy, provider: ProviderID) -> String {
        if mode == .localOnly {
            return "\(provider) is a cloud provider and the routing mode is Local-only."
        }
        return "\(provider) is a cloud provider and this data must stay on this Mac."
    }

    static func noModelHint(_ config: MindoraConfig) -> String {
        switch config.models.routing {
        case .localOnly: "no local model answered. Start LM Studio or Ollama."
        case .auto: "no local model answered, and there's no allowed cloud fallback with a key."
        case .manual: "the pinned model didn't answer."
        }
    }
}
