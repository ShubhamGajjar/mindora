import Foundation

// Typed completion calls (M3.1), one request each.
extension EngineClient {
    /// Loads a GGUF model in the helper. The timeout covers reading the file and compiling Metal shaders.
    public func loadModel(_ load: CompletionModelLoad, timeout: Duration = .seconds(120)) async throws -> CompletionModelInfo {
        switch try await transport.send(.loadModel(load), timeout: timeout) {
        case .modelLoaded(let info): return info
        case .failure(let failure): throw EngineClientError.engine(failure)
        case let reply: throw EngineClientError.unexpectedReply(String(describing: reply))
        }
    }

    /// One completion. Throws `EngineClientError.engine` with `.cancelled` when a newer request replaced it,
    /// and with `.modelNotLoaded` when the helper has no model (it restarted, or unloaded it after idling).
    public func complete(_ request: CompletionRequest) async throws -> CompletionReply {
        switch try await transport.send(.complete(request), timeout: timeout) {
        case .completion(let reply): return reply
        case .failure(let failure): throw EngineClientError.engine(failure)
        case let reply: throw EngineClientError.unexpectedReply(String(describing: reply))
        }
    }

    /// Cancels every completion with an id up to `through`, queued or running.
    public func cancelCompletions(through requestID: UInt64) async throws {
        try expectDone(await transport.send(.cancelCompletions(through: requestID), timeout: timeout))
    }

    /// Frees one field's context.
    public func endSession(_ id: String) async throws {
        try expectDone(await transport.send(.endSession(id: id), timeout: timeout))
    }

    /// Frees the completion model and every field's context.
    public func unloadModel() async throws {
        try expectDone(await transport.send(.unloadModel, timeout: timeout))
    }

    private func expectDone(_ reply: EngineReply) throws {
        switch reply {
        case .done: return
        case .failure(let failure): throw EngineClientError.engine(failure)
        default: throw EngineClientError.unexpectedReply(String(describing: reply))
        }
    }
}

/// What autocomplete calls (M3.3): completions from the engine helper. It numbers requests so the
/// newest keystroke wins, and loads the model again when the helper restarted or unloaded it.
///
/// Calls may overlap: a `complete` made while another is waiting replaces it, and the older one
/// throws `CancellationError`. Cancelling the calling task also cancels the request in the helper.
public actor CompletionClient {
    public nonisolated let engine: EngineClient
    private var model: CompletionModelLoad?
    private var lastID: UInt64
    /// Rises with every `unload`, so a reload that was in flight can't undo it.
    private var unloads = 0

    /// - Parameter firstRequestID: by default a random client scope in the high 32 bits and a
    ///   counter from 1 in the low ones (`CompletionRequest.requestID`). The helper tracks which
    ///   requests are stale per scope, so another client (the bench beside the app) or an app that
    ///   restarted never makes this one's requests look old. No wall clock is involved.
    public init(engine: EngineClient, firstRequestID: UInt64? = nil) {
        self.engine = engine
        self.lastID = firstRequestID.map { $0 &- 1 } ?? CompletionRequest.newScope()
    }

    /// The model this client keeps loaded, if any.
    public var loadedModel: CompletionModelLoad? { model }

    /// Loads `model`, and remembers it so completions can load it again when needed.
    /// Throws `CancellationError` when `unload` was called while it loaded: the model is unloaded
    /// again, and not remembered.
    @discardableResult
    public func load(_ model: CompletionModelLoad) async throws -> CompletionModelInfo {
        let generation = unloads
        let info = try await engine.loadModel(model)
        guard generation == unloads else {
            try? await engine.unloadModel()
            throw CancellationError()
        }
        self.model = model
        return info
    }

    /// A suggestion for the text before the caret in field `session`.
    public func complete(
        session: String,
        textBeforeCaret: String,
        textAfterCaret: String? = nil,
        maxTokens: Int = 12,
        stop: CompletionStopRules = .phrase,
        preamble: String? = nil,
        bias: [CompletionBias] = []
    ) async throws -> CompletionReply {
        lastID += 1
        let request = CompletionRequest(
            requestID: lastID, sessionID: session, textBeforeCaret: textBeforeCaret, textAfterCaret: textAfterCaret,
            maxTokens: maxTokens, stop: stop, preamble: preamble, bias: bias)
        do {
            return try await send(request)
        } catch EngineClientError.engine(let failure) where failure.code == .modelNotLoaded {
            guard let model else { throw EngineClientError.engine(failure) }
            let generation = unloads
            try await load(model)
            // `unload` came in while this reloaded: the request is dropped, the model stays unloaded.
            guard generation == unloads else { throw CancellationError() }
            return try await send(request)
        }
    }

    /// Cancels every completion sent so far, such as when the field loses focus.
    public func cancelAll() async {
        try? await engine.cancelCompletions(through: lastID)
    }

    /// Frees a field's context once it's gone.
    public func endSession(_ id: String) async throws {
        try await engine.endSession(id)
    }

    /// Frees the model; completions fail with `.modelNotLoaded` until the next `load`.
    public func unload() async throws {
        model = nil
        unloads += 1
        try await engine.unloadModel()
    }

    private func send(_ request: CompletionRequest) async throws -> CompletionReply {
        let engine = engine
        do {
            return try await withTaskCancellationHandler {
                try await engine.complete(request)
            } onCancel: {
                Task { try? await engine.cancelCompletions(through: request.requestID) }
            }
        } catch EngineClientError.engine(let failure) where failure.code == .cancelled {
            throw CancellationError()
        }
    }
}
