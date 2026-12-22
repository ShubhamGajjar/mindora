import Foundation
import Synchronization
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Home › Memory's Auto unload (`models.autoUnload`, the user's ask 2026-12-21). On (the default),
/// models leave memory after a while unused: autocomplete's after 15 minutes (2 when power is
/// short), Ollama's on its own timer. Off, nothing unloads by itself: autocomplete's engine keeps
/// its model, and Mindora's Ollama requests ask it to keep theirs (`keep_alive: -1`). Unload and
/// Unload all still free them by hand.
public enum ModelMemoryPolicy {
    private static let state = Mutex((autoUnload: true, kept: Set<String>()))

    public static var autoUnload: Bool { state.withLock { $0.autoUnload } }

    /// Applies the setting. Turning it back on returns the Ollama models Mindora asked to keep,
    /// for `release` to hand back to Ollama's timer.
    @discardableResult
    public static func setAutoUnload(_ on: Bool) -> [String] {
        state.withLock { now in
            now.autoUnload = on
            guard on else { return [] }
            let kept = now.kept.sorted()
            now.kept = []
            return kept
        }
    }

    /// The `keep_alive` an Ollama request should carry, if any: -1 (keep) while Auto unload is off,
    /// remembering the model so it can be released later; nothing otherwise (Ollama's default).
    public static func ollamaKeepAlive(for model: String) -> Double? {
        state.withLock { now in
            guard !now.autoUnload else { return nil }
            now.kept.insert(model)
            return -1
        }
    }

    /// Turning Auto unload off: the Ollama models already loaded are kept too, not only those
    /// Mindora asks for from now on (review fix).
    public static func keepLoaded(session: URLSession = LoadedModels.session) async {
        for model in await ollamaLoaded(session) {
            guard let keep = ollamaKeepAlive(for: model.name) else { return }  // turned back on meanwhile
            await setKeepAlive(model.name, keep, session: session)
        }
    }

    /// Turning Auto unload back on: puts models back on Ollama's own idle timer (five minutes):
    /// those Mindora kept this run, and any loaded with no expiry at all, which an earlier run kept
    /// before it quit (review fix). Only loaded ones: asking about one that isn't would load it.
    public static func release(_ models: [String], session: URLSession = LoadedModels.session) async {
        let wanted = Set(models)
        for model in await ollamaLoaded(session) where wanted.contains(model.name) || model.keptForever {
            await setKeepAlive(model.name, "5m", session: session)
        }
    }

    private static func setKeepAlive(_ model: String, _ keepAlive: Any, session: URLSession) async {
        var request = URLRequest(url: ChatServer.ollama.baseURL.deletingLastPathComponent().appending(path: "api/generate"))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model, "keep_alive": keepAlive])
        _ = try? await session.data(for: request)
    }

    struct OllamaLoaded: Equatable {
        var name: String
        /// Ollama gives `keep_alive: -1` an expiry centuries away ("2319-04-02T…").
        var keptForever: Bool
    }

    private static func ollamaLoaded(_ session: URLSession) async -> [OllamaLoaded] {
        guard let (data, _) = try? await session.data(from: LoadedModels.ollamaURL) else { return [] }
        return parseOllamaLoaded(data)
    }

    /// `/api/ps`: each model's name and whether it never expires.
    static func parseOllamaLoaded(_ data: Data, now: Date = Date()) -> [OllamaLoaded] {
        struct Reply: Decodable {
            struct Model: Decodable {
                var name: String?
                var model: String?
                var expires_at: String?
            }
            var models: [Model]?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return [] }
        let year = Calendar(identifier: .gregorian).component(.year, from: now)
        return (reply.models ?? []).compactMap { model in
            guard let name = model.name ?? model.model else { return nil }
            let expires = model.expires_at.flatMap { Int($0.prefix(4)) } ?? year
            return OllamaLoaded(name: name, keptForever: expires > year + 50)
        }
    }
}

extension ChatServer {
    /// Ollama on its usual port, by its OpenAI-compatible address.
    var isOllama: Bool { baseURL.host == ChatServer.ollama.baseURL.host && baseURL.port == ChatServer.ollama.baseURL.port }
}
