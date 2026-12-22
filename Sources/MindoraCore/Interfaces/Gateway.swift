import Foundation

// M4.6c: the local model gateway. An OpenAI-compatible endpoint on 127.0.0.1 (port 11435) so other
// agents (Hermes, OpenCode, T3 Code's text generators) use Mindora's models: chat (streamed, and
// with tools), embeddings, and the model list, all through the router, so your routing mode holds
// (Local only gives them local models only). Off by default; every request needs the gateway's
// token (kept in the Keychain).

extension MindoraConfig.Agent {
    /// The model gateway's settings.
    public struct Gateway: Codable, Sendable, Equatable {
        public var enabled = false
        public var port = 11_435

        public init(enabled: Bool = false, port: Int = 11_435) {
            self.enabled = enabled
            self.port = port
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
            port = (try? c.decodeIfPresent(Int.self, forKey: .port)).map { min(max($0, 1_024), 65_535) } ?? 11_435
        }
    }
}

/// One HTTP request to the gateway.
public struct GatewayRequest: Sendable {
    public var method: String
    public var path: String
    /// Lowercased names.
    public var headers: [String: String]
    public var body: Data

    public init(method: String, path: String, headers: [String: String], body: Data) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }
}

/// The gateway's answer: JSON, or server-sent events (each a `data:` payload).
public enum GatewayResponse: Sendable {
    case json(status: Int, JSONValue)
    case events(AsyncThrowingStream<String, any Error>)
}

public struct Gateway: Sendable {
    let router: ModelRouter
    let token: @Sendable () async -> String?

    public init(router: ModelRouter, token: @escaping @Sendable () async -> String?) {
        self.router = router
        self.token = token
    }

    static func error(_ status: Int, _ message: String, type: String = "invalid_request_error") -> GatewayResponse {
        .json(status: status, .object(["error": .object(["message": .string(message), "type": .string(type)])]))
    }

    public func handle(_ request: GatewayRequest) async -> GatewayResponse {
        // Only for this Mac by name too: a page that rebinds a domain to 127.0.0.1 is turned away.
        let host = (request.headers["host"] ?? "").split(separator: ":").first.map(String.init)?.lowercased() ?? ""
        guard ["127.0.0.1", "localhost", "[::1]", ""].contains(host) else { return Self.error(403, "Mindora's gateway answers only this Mac.") }
        guard let expected = await token(), !expected.isEmpty, let given = request.headers["authorization"], Self.same(given, "Bearer \(expected)") else {
            return Self.error(
                401, "Give Mindora's gateway token as `Authorization: Bearer …` (`mindora gateway` shows it).", type: "authentication_error")
        }
        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
        do {
            switch (request.method, path) {
            case ("GET", "/v1/models"): return await models()
            case ("POST", "/v1/chat/completions"): return try await chat(request.body)
            case ("POST", "/v1/embeddings"): return try await embeddings(request.body)
            default: return Self.error(404, "Mindora's gateway has /v1/models, /v1/chat/completions and /v1/embeddings.")
            }
        } catch let error as GatewayFailure {
            return Self.error(400, error.message)
        } catch {
            return Self.error(502, "\(error)", type: "server_error")
        }
    }

    struct GatewayFailure: Error { var message: String }

    /// Equal, compared in constant time.
    static func same(_ a: String, _ b: String) -> Bool {
        let (x, y) = (Array(a.utf8), Array(b.utf8))
        guard x.count == y.count else { return false }
        var difference: UInt8 = 0
        for index in x.indices { difference |= x[index] ^ y[index] }
        return difference == 0
    }

    // MARK: Models

    func models() async -> GatewayResponse {
        let listed = await router.status().filter { $0.allowed && $0.reachable }.flatMap { provider in
            provider.models.map { JSONValue.object(["id": .string("\(provider.id.rawValue)/\($0)"), "object": .string("model"), "owned_by": .string(provider.id.rawValue)]) }
        }
        return .json(status: 200, .object(["object": .string("list"), "data": .array(listed)]))
    }

    // MARK: Chat

    /// An OpenAI message's text: a string, or its text parts joined.
    static func text(_ content: JSONValue?) -> String {
        switch content {
        case .string(let text)?: return text
        case .array(let parts)?: return parts.compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
        default: return ""
        }
    }

    /// "provider/model" as a choice; anything else lets the router choose.
    static func choice(_ model: String?) -> ModelChoice? { model.flatMap { $0.contains("/") ? ModelChoice($0) : nil } }

    func chat(_ body: Data) async throws -> GatewayResponse {
        guard let request = try? JSONDecoder().decode(JSONValue.self, from: body), case .array(let messages)? = request["messages"], !messages.isEmpty else {
            throw GatewayFailure(message: "messages is missing")
        }
        let model = request["model"]?.stringValue
        let maxTokens = request["max_tokens"]?.clampedInt(1...128_000) ?? request["max_completion_tokens"]?.clampedInt(1...128_000) ?? 8_000
        let stream = request["stream"] == .bool(true)
        let id = "chatcmpl-\(UUID().uuidString.prefix(12).lowercased())"
        let created = Double(Int(Date().timeIntervalSince1970))
        if case .array(let tools)? = request["tools"], !tools.isEmpty {
            // With tools: one turn through the router's tool calling.
            let specs = tools.compactMap { tool -> ToolSpec? in
                guard let function = tool["function"], let name = function["name"]?.stringValue else { return nil }
                return ToolSpec(name: name, description: function["description"]?.stringValue ?? "", parameters: function["parameters"] ?? .schema([:]))
            }
            let conversation = messages.map(Self.agentMessage)
            let turn = try await router.completeWithTools(conversation, tools: specs, request: ChatRequest(messages: [], maxTokens: maxTokens, model: Self.choice(model)))
            var message: [String: JSONValue] = ["role": .string("assistant"), "content": turn.text.isEmpty ? .null : .string(turn.text)]
            if !turn.toolCalls.isEmpty {
                message["tool_calls"] = .array(turn.toolCalls.map { call in
                    .object(["id": .string(call.id), "type": .string("function"), "function": .object(["name": .string(call.name), "arguments": .string(call.arguments.compactJSON)])])
                })
            }
            let finish = turn.toolCalls.isEmpty ? "stop" : "tool_calls"
            let modelName = "\(turn.provider.rawValue)/\(turn.model)"
            if stream {
                var delta = message
                delta["content"] = turn.text.isEmpty ? nil : .string(turn.text)
                if case .array(let calls)? = message["tool_calls"] {
                    delta["tool_calls"] = .array(calls.enumerated().map { index, call in
                        var call = call
                        if case .object(var fields) = call { fields["index"] = .number(Double(index)); call = .object(fields) }
                        return call
                    })
                }
                let chunk = JSONValue.object([
                    "id": .string(id), "object": .string("chat.completion.chunk"), "created": .number(created), "model": .string(modelName),
                    "choices": .array([.object(["index": .number(0), "delta": .object(delta), "finish_reason": .string(finish)])]),
                ])
                return .events(AsyncThrowingStream { continuation in
                    continuation.yield(chunk.compactJSON)
                    continuation.yield("[DONE]")
                    continuation.finish()
                })
            }
            return .json(status: 200, .object([
                "id": .string(id), "object": .string("chat.completion"), "created": .number(created), "model": .string(modelName),
                "choices": .array([.object(["index": .number(0), "message": .object(message), "finish_reason": .string(finish)])]),
                "usage": .object(["prompt_tokens": .number(Double(turn.usage.inputTokens ?? 0)), "completion_tokens": .number(Double(turn.usage.outputTokens ?? 0))]),
            ]))
        }
        let chat = messages.compactMap { message -> ChatMessage? in
            let text = Self.text(message["content"])
            switch message["role"]?.stringValue {
            case "system", "developer": return .system(text)
            case "assistant": return .assistant(text)
            case "user": return .user(text)
            default: return nil
            }
        }
        guard chat.last?.role == "user" else { throw GatewayFailure(message: "the last message must be the user's") }
        let ask = ChatRequest(messages: chat, maxTokens: maxTokens, model: Self.choice(model))
        if stream {
            let router = router
            return .events(AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        for try await event in router.stream(ask) {
                            switch event {
                            case .text(let piece):
                                continuation.yield(JSONValue.object([
                                    "id": .string(id), "object": .string("chat.completion.chunk"), "created": .number(created), "model": .string(model ?? "mindora"),
                                    "choices": .array([.object(["index": .number(0), "delta": .object(["content": .string(piece)]), "finish_reason": .null])]),
                                ]).compactJSON)
                            case .done(let reply):
                                continuation.yield(JSONValue.object([
                                    "id": .string(id), "object": .string("chat.completion.chunk"), "created": .number(created),
                                    "model": .string("\(reply.provider.rawValue)/\(reply.model)"),
                                    "choices": .array([.object(["index": .number(0), "delta": .object([:]), "finish_reason": .string("stop")])]),
                                ]).compactJSON)
                            }
                        }
                        continuation.yield("[DONE]")
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            })
        }
        let reply = try await router.complete(ask)
        return .json(status: 200, .object([
            "id": .string(id), "object": .string("chat.completion"), "created": .number(created), "model": .string("\(reply.provider.rawValue)/\(reply.model)"),
            "choices": .array([.object(["index": .number(0), "message": .object(["role": .string("assistant"), "content": .string(reply.text)]), "finish_reason": .string("stop")])]),
            "usage": .object(["prompt_tokens": .number(Double(reply.usage.inputTokens ?? 0)), "completion_tokens": .number(Double(reply.usage.outputTokens ?? 0))]),
        ]))
    }

    /// An OpenAI message as the agent's (tool calls and results included).
    static func agentMessage(_ message: JSONValue) -> AgentMessage {
        let text = text(message["content"])
        switch message["role"]?.stringValue {
        case "system", "developer": return .system(text)
        case "assistant": return AgentMessage(role: .assistant, text: text, toolCalls: OpenAIToolFormat.toolCalls(message))
        case "tool": return AgentMessage(role: .tool, text: text, toolCallID: message["tool_call_id"]?.stringValue)
        default: return .user(text)
        }
    }

    // MARK: Embeddings

    func embeddings(_ body: Data) async throws -> GatewayResponse {
        guard let request = try? JSONDecoder().decode(JSONValue.self, from: body) else { throw GatewayFailure(message: "the body isn't JSON") }
        let inputs: [String]
        switch request["input"] {
        case .string(let text)?: inputs = [text]
        case .array(let items)?: inputs = items.compactMap(\.stringValue)
        default: throw GatewayFailure(message: "input must be a string or a list of strings")
        }
        guard !inputs.isEmpty, inputs.count <= 512 else { throw GatewayFailure(message: "give 1 to 512 inputs") }
        let result = try await router.embed(inputs.map { String($0.prefix(8_000)) }, as: .document)
        return .json(status: 200, .object([
            "object": .string("list"), "model": .string(result.model),
            "data": .array(result.vectors.enumerated().map { index, vector in
                .object(["object": .string("embedding"), "index": .number(Double(index)), "embedding": .array(vector.map { .number(Double($0)) })])
            }),
        ]))
    }
}
