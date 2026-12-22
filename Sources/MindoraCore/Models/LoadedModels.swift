import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A model a local server holds in memory right now.
public struct LoadedModel: Sendable, Equatable, Identifiable {
    public var provider: ProviderID
    public var name: String
    /// Bytes it takes in memory; nil when the server doesn't say (LM Studio's older API).
    public var bytes: Int64?

    public var id: String { "\(provider.rawValue)/\(name)" }

    public init(provider: ProviderID, name: String, bytes: Int64?) {
        self.provider = provider
        self.name = name
        self.bytes = bytes
    }
}

/// Which models Ollama and LM Studio have loaded, and how much memory they take: Ollama's
/// `/api/ps`, LM Studio's `/api/v1/models` (its `/api/v0/models` when that's missing, without
/// sizes). Read-only, localhost only, short timeouts; a server that isn't running counts as none.
public enum LoadedModels {
    public static let ollamaURL = ChatServer.ollama.baseURL.deletingLastPathComponent().appending(path: "api/ps")
    public static let lmStudioURL = ChatServer.lmStudio.baseURL.deletingLastPathComponent().appending(path: "api/v1/models")
    public static let lmStudioLegacyURL = ChatServer.lmStudio.baseURL.deletingLastPathComponent().appending(path: "api/v0/models")

    /// Both servers, asked at once.
    public static func fetch(session: URLSession = LoadedModels.session) async -> [LoadedModel] {
        async let ollama = ollamaModels(session)
        async let lmStudio = lmStudioModels(session)
        return await ollama + lmStudio
    }

    /// The local servers (LM Studio, Ollama and local custom ones) with their models, without
    /// touching the cloud: for a status that's refreshed every few seconds.
    public static func localServers(_ config: MindoraConfig.Models, session: URLSession = LoadedModels.session) async -> [ProviderStatus] {
        var providers: [any ModelProvider] = [OpenAICompatibleProvider.lmStudio(session: session), OpenAICompatibleProvider.ollama(session: session)]
        for server in config.customServers where server.kind == .local {
            providers.append(OpenAICompatibleProvider(id: .custom(server.name), name: server.name, kind: .local, baseURL: server.baseURL, session: session))
        }
        return await withTaskGroup(of: (Int, ProviderStatus).self) { group in
            for (index, provider) in providers.enumerated() {
                group.addTask {
                    do {
                        let models = try await provider.models()
                        return (index, ProviderStatus(id: provider.id, name: provider.name, kind: .local, allowed: true, reachable: true, models: models, error: nil))
                    } catch {
                        return (index, ProviderStatus(
                            id: provider.id, name: provider.name, kind: .local, allowed: true, reachable: false, models: [], error: String(describing: error)))
                    }
                }
            }
            var result: [(Int, ProviderStatus)] = []
            for await item in group { result.append(item) }
            return result.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// Asks a server to free one of its loaded models (the sidebar's manual override): Ollama by
    /// `keep_alive: 0`, LM Studio 0.4 through `/api/v1/models/unload`. True when the server agreed.
    public static func unload(_ model: LoadedModel, session: URLSession = LoadedModels.session) async -> Bool {
        let url: URL
        let body: [String: Any]
        switch model.provider {
        case .ollama:
            url = ChatServer.ollama.baseURL.deletingLastPathComponent().appending(path: "api/generate")
            body = ["model": model.name, "keep_alive": 0]
        case .lmStudio:
            url = ChatServer.lmStudio.baseURL.deletingLastPathComponent().appending(path: "api/v1/models/unload")
            body = ["instance_id": model.name]
        default:
            return false
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (_, response) = try? await session.data(for: request) else { return false }
        return (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
    }

    /// Total bytes of the models whose size is known.
    public static func totalBytes(_ models: [LoadedModel]) -> Int64 {
        models.reduce(0) { $0 + ($1.bytes ?? 0) }
    }

    /// `{"models": [{"name": "gemma4:26b", "size": 17000000000, "size_vram": …}]}`.
    public static func parseOllama(_ data: Data) -> [LoadedModel] {
        struct Reply: Decodable {
            struct Model: Decodable {
                var name: String?
                var model: String?
                var size: Int64?
            }
            var models: [Model]?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return [] }
        return (reply.models ?? []).compactMap { model in
            guard let name = model.name ?? model.model else { return nil }
            return LoadedModel(provider: .ollama, name: name, bytes: model.size)
        }
    }

    /// LM Studio 0.4's `{"models": [{"key": "qwen/qwen3-4b", "size_bytes": …, "loaded_instances": [{"id": …}]}]}`:
    /// one entry per loaded instance.
    public static func parseLMStudio(_ data: Data) -> [LoadedModel]? {
        struct Reply: Decodable {
            struct Model: Decodable {
                struct Instance: Decodable { var id: String? }
                var key: String?
                var size_bytes: Int64?
                var loaded_instances: [Instance]?
            }
            var models: [Model]?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data), let models = reply.models else { return nil }
        return models.flatMap { model -> [LoadedModel] in
            (model.loaded_instances ?? []).map { instance in
                LoadedModel(provider: .lmStudio, name: instance.id ?? model.key ?? "model", bytes: model.size_bytes)
            }
        }
    }

    /// LM Studio's older `{"data": [{"id": …, "state": "loaded"}]}`, which has no sizes.
    public static func parseLMStudioLegacy(_ data: Data) -> [LoadedModel] {
        struct Reply: Decodable {
            struct Model: Decodable {
                var id: String
                var state: String?
            }
            var data: [Model]?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return [] }
        return (reply.data ?? []).filter { $0.state == "loaded" }.map { LoadedModel(provider: .lmStudio, name: $0.id, bytes: nil) }
    }

    /// Localhost answers at once or not at all.
    public static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 2
        configuration.timeoutIntervalForResource = 3
        return URLSession(configuration: configuration)
    }()

    private static func ollamaModels(_ session: URLSession) async -> [LoadedModel] {
        await data(ollamaURL, session).map(parseOllama) ?? []
    }

    private static func lmStudioModels(_ session: URLSession) async -> [LoadedModel] {
        if let data = await data(lmStudioURL, session), let models = parseLMStudio(data) { return models }
        return await data(lmStudioLegacyURL, session).map(parseLMStudioLegacy) ?? []
    }

    private static func data(_ url: URL, _ session: URLSession) async -> Data? {
        guard let (data, response) = try? await session.data(from: url),
            (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return data
    }
}
