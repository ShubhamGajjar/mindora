import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A model server that speaks the OpenAI chat API: Ollama, LM Studio or any compatible one.
public struct ChatServer: Codable, Sendable, Equatable, Hashable {
    public var name: String
    /// Ends in `/v1`, e.g. `http://localhost:11434/v1`.
    public var baseURL: URL

    public init(name: String, baseURL: URL) {
        self.name = name
        self.baseURL = baseURL
    }

    public static let ollama = ChatServer(name: "Ollama", baseURL: URL(string: "http://localhost:11434/v1")!)
    public static let lmStudio = ChatServer(name: "LM Studio", baseURL: URL(string: "http://localhost:1234/v1")!)
    /// Tried in this order when nothing is configured.
    public static let local: [ChatServer] = [.lmStudio, .ollama]
}

public struct ChatMessage: Codable, Sendable, Equatable {
    public var role: String
    public var content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }

    public static func system(_ content: String) -> ChatMessage { ChatMessage(role: "system", content: content) }
    public static func user(_ content: String) -> ChatMessage { ChatMessage(role: "user", content: content) }
    public static func assistant(_ content: String) -> ChatMessage { ChatMessage(role: "assistant", content: content) }
}

public enum ChatClientError: Error, Equatable, Sendable, CustomStringConvertible {
    case unreachable(String)
    case http(status: Int, body: String)
    case badResponse(String)

    public var description: String {
        switch self {
        case .unreachable(let reason): "The model server can't be reached (\(reason))."
        case .http(let status, let body): "The model server answered HTTP \(status): \(body.prefix(300))"
        case .badResponse(let reason): "The model server sent something unexpected (\(reason))."
        }
    }
}

/// Talks to one OpenAI-compatible server.
public struct ChatClient: Sendable {
    /// One completion with what the server reported about it.
    public struct Completion: Sendable, Equatable {
        public var text: String
        public var model: String?
        public var usage: TokenUsage
        public var finishReason: String?
    }

    public var server: ChatServer
    public var session: URLSession
    /// Seconds to wait for a whole reply. Long transcripts on a laptop take a while.
    public var timeout: TimeInterval
    /// Sent as `Authorization: Bearer …` for cloud servers; local servers need none.
    public var apiKey: String?

    public init(server: ChatServer, session: URLSession = .shared, timeout: TimeInterval = 600, apiKey: String? = nil) {
        self.server = server
        self.session = session
        self.timeout = timeout
        self.apiKey = apiKey
    }

    /// The model IDs the server offers.
    public func models(timeout: TimeInterval = 2) async throws -> [String] {
        var request = URLRequest(url: server.baseURL.appending(path: "models"))
        request.timeoutInterval = timeout
        let data = try await send(request)
        guard let list = try? JSONDecoder().decode(ModelList.self, from: data) else {
            throw ChatClientError.badResponse("no model list in \(data.count) bytes")
        }
        return list.data.map(\.id)
    }

    /// One chat completion's text. Reasoning models' `<think>` blocks are removed.
    public func complete(model: String, messages: [ChatMessage], temperature: Double = 0.2) async throws -> String {
        try await completion(model: model, messages: messages, temperature: temperature).text
    }

    /// One chat completion, without streaming.
    /// - Parameters:
    ///   - temperature: omitted when nil; some cloud reasoning models reject it.
    ///   - maxTokensField: `max_tokens` for most servers; OpenAI's current models want `max_completion_tokens`.
    public func completion(
        model: String, messages: [ChatMessage], maxTokens: Int? = nil, temperature: Double? = 0.2,
        maxTokensField: String = "max_tokens", reasoningEffort: String? = nil
    ) async throws -> Completion {
        let request = try completionRequest(
            model: model, messages: messages, maxTokens: maxTokens, temperature: temperature, maxTokensField: maxTokensField,
            reasoningEffort: reasoningEffort)
        let data = try await send(request)
        guard
            let reply = try? JSONDecoder().decode(CompletionResponse.self, from: data),
            let choice = reply.choices.first, let content = choice.message.content
        else {
            throw ChatClientError.badResponse("no message in \(data.count) bytes")
        }
        return Completion(
            text: Self.removingThinking(content).trimmingCharacters(in: .whitespacesAndNewlines),
            model: reply.model,
            usage: TokenUsage(inputTokens: reply.usage?.promptTokens, outputTokens: reply.usage?.completionTokens),
            finishReason: choice.finishReason)
    }

    /// One chat completion with tools (M4.1): the reply's text and tool calls.
    public func toolCompletion(
        model: String, messages: [AgentMessage], tools: [ToolSpec], maxTokens: Int?, temperature: Double?, maxTokensField: String
    ) async throws -> (text: String, calls: [ToolCall], model: String?, usage: TokenUsage, finishReason: String?) {
        var request = URLRequest(url: server.baseURL.appending(path: "chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: JSONValue] = [
            "model": .string(model), "messages": OpenAIToolFormat.messages(messages), "stream": .bool(false),
        ]
        if !tools.isEmpty { body["tools"] = OpenAIToolFormat.tools(tools) }
        keepLoadedIfAsked(&body, model: model)
        if let temperature { body["temperature"] = .number(temperature) }
        if let maxTokens { body[maxTokensField] = .number(Double(maxTokens)) }
        request.httpBody = try JSONEncoder().encode(body)
        let data = try await send(request)
        guard let reply = try? JSONDecoder().decode(JSONValue.self, from: data), case .array(let choices)? = reply["choices"],
            let choice = choices.first
        else {
            throw ChatClientError.badResponse("no choice in \(data.count) bytes")
        }
        let message = choice["message"]
        let text = Self.removingThinking(message?["content"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let usage = TokenUsage(
            inputTokens: reply["usage"]?["prompt_tokens"]?.clampedInt(0...(1 << 40)),
            outputTokens: reply["usage"]?["completion_tokens"]?.clampedInt(0...(1 << 40)))
        return (text, OpenAIToolFormat.toolCalls(message), reply["model"]?.stringValue, usage, choice["finish_reason"]?.stringValue)
    }

    /// The `chat/completions` request, streaming or not. `includeUsage` asks a stream for its token counts.
    func completionRequest(
        model: String, messages: [ChatMessage], maxTokens: Int?, temperature: Double?, maxTokensField: String,
        stream: Bool = false, includeUsage: Bool = false, reasoningEffort: String? = nil
    ) throws -> URLRequest {
        var request = URLRequest(url: server.baseURL.appending(path: "chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        var body: [String: JSONValue] = [
            "model": .string(model),
            "messages": .array(messages.map { .object(["role": .string($0.role), "content": .string($0.content)]) }),
            "stream": .bool(stream),
        ]
        if stream, includeUsage { body["stream_options"] = .object(["include_usage": .bool(true)]) }
        if let temperature { body["temperature"] = .number(temperature) }
        if let maxTokens { body[maxTokensField] = .number(Double(maxTokens)) }
        if let reasoningEffort { body["reasoning_effort"] = .string(reasoningEffort) }
        keepLoadedIfAsked(&body, model: model)
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    /// Auto unload off (Home › Memory): asks Ollama to keep the model loaded (`ModelMemoryPolicy`).
    func keepLoadedIfAsked(_ body: inout [String: JSONValue], model: String) {
        guard server.isOllama, let keep = ModelMemoryPolicy.ollamaKeepAlive(for: model) else { return }
        body["keep_alive"] = .number(keep)
    }

    func send(_ request: URLRequest) async throws -> Data {
        var request = request
        if let apiKey {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()  // Stopped by the caller, not a server that's down (Q4).
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ChatClientError.unreachable(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw ChatClientError.badResponse("not HTTP") }
        guard (200..<300).contains(http.statusCode) else {
            throw ChatClientError.http(status: http.statusCode, body: String(decoding: data, as: UTF8.self))
        }
        return data
    }

    static func removingThinking(_ text: String) -> String {
        var result = text
        while let open = result.range(of: "<think>") {
            guard let close = result.range(of: "</think>", range: open.upperBound..<result.endIndex) else {
                result.removeSubrange(open.lowerBound..<result.endIndex)
                break
            }
            result.removeSubrange(open.lowerBound..<close.upperBound)
        }
        return result
    }

    /// The model to use when none is configured: a general chat model, preferring
    /// the plan's defaults (PLAN.md §5.2) and skipping embedding and coding models.
    public static func preferredModel(from models: [String]) -> String? {
        let usable = models.filter { id in
            let lower = id.lowercased()
            return !lower.contains("embed") && !lower.contains("coding") && !lower.contains("coder")
        }
        let preferences = ["qwen3.6", "qwen3", "gemma-4-26b", "gemma4:26b", "gemma4", "gemma-4", "llama"]
        for preference in preferences {
            if let match = usable.first(where: { $0.lowercased().contains(preference) }) {
                return match
            }
        }
        return usable.first
    }

    private struct ModelList: Decodable {
        struct Model: Decodable { var id: String }
        var data: [Model]
    }

    private struct CompletionResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { var content: String? }
            var message: Message
            var finishReason: String?

            enum CodingKeys: String, CodingKey {
                case message
                case finishReason = "finish_reason"
            }
        }

        struct Usage: Decodable {
            var promptTokens: Int?
            var completionTokens: Int?

            enum CodingKeys: String, CodingKey {
                case promptTokens = "prompt_tokens"
                case completionTokens = "completion_tokens"
            }
        }

        var model: String?
        var choices: [Choice]
        var usage: Usage?
    }
}

/// An OpenAI-compatible backend: LM Studio and Ollama locally; OpenAI, Gemini,
/// OpenRouter, Groq and Mistral in the cloud; or any custom URL.
public struct OpenAICompatibleProvider: ModelProvider, ToolCallingProvider {
    public let id: ProviderID
    public let name: String
    public let kind: ProviderKind
    let client: ChatClient

    public init(id: ProviderID, name: String, kind: ProviderKind, baseURL: URL, apiKey: String? = nil, session: URLSession = .shared) {
        self.id = id
        self.name = name
        self.kind = kind
        client = ChatClient(server: ChatServer(name: name, baseURL: baseURL), session: session, apiKey: apiKey)
    }

    public static func lmStudio(session: URLSession = .shared) -> OpenAICompatibleProvider {
        OpenAICompatibleProvider(id: .lmStudio, name: "LM Studio", kind: .local, baseURL: ChatServer.lmStudio.baseURL, session: session)
    }

    public static func ollama(session: URLSession = .shared) -> OpenAICompatibleProvider {
        OpenAICompatibleProvider(id: .ollama, name: "Ollama", kind: .local, baseURL: ChatServer.ollama.baseURL, session: session)
    }

    public func models() async throws -> [String] {
        try await client.models(timeout: kind == .local ? 2 : 15)
    }

    public func stream(_ messages: [ChatMessage], model: String, maxTokens: Int) -> AsyncThrowingStream<ChatStreamEvent, any Error> {
        #if canImport(Darwin)
        let request: URLRequest
        do {
            // Mistral rejects `stream_options`; it reports usage in the last chunk anyway.
            request = try client.completionRequest(
                model: model, messages: messages, maxTokens: maxTokens, temperature: kind == .local ? 0.2 : nil,
                maxTokensField: id == .openAI ? "max_completion_tokens" : "max_tokens", stream: true, includeUsage: id != .mistral)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        let (id, name, session) = (id, name, client.session)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let bytes: URLSession.AsyncBytes
                    do {
                        bytes = try await EventStream.open(request, session: session)
                    } catch let error as EventStream.StatusError {
                        throw ChatClientError.http(status: error.status, body: String(decoding: error.body, as: UTF8.self))
                    }
                    var filter = ThinkFilter()
                    var text = ""
                    var reply = ChatReply(text: "", provider: id, model: model)
                    for try await payload in EventStream.payloads(bytes) {
                        guard let chunk = try? JSONDecoder().decode(StreamChunk.self, from: payload) else { continue }
                        if let error = chunk.error { throw ChatClientError.http(status: 200, body: error.message ?? "stream error") }
                        if let served = chunk.model { reply.model = served }
                        if let usage = chunk.usage {
                            reply.usage = TokenUsage(inputTokens: usage.promptTokens, outputTokens: usage.completionTokens)
                        }
                        for choice in chunk.choices ?? [] {
                            if let reason = choice.finishReason { reply.stopReason = reason }
                            let visible = filter.feed(choice.delta?.content ?? "")
                            if !visible.isEmpty {
                                text += visible
                                continuation.yield(.text(visible))
                            }
                        }
                    }
                    let rest = filter.finish()
                    if !rest.isEmpty {
                        text += rest
                        continuation.yield(.text(rest))
                    }
                    reply.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !reply.text.isEmpty else {
                        throw ChatClientError.badResponse("\(name) returned no text (finish reason: \(reply.stopReason ?? "none"))")
                    }
                    continuation.yield(.done(reply))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        #else
        return completeAsStream(self, messages, model: model, maxTokens: maxTokens)
        #endif
    }

    /// One `data:` chunk of an OpenAI-compatible stream.
    private struct StreamChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { var content: String? }
            var delta: Delta?
            var finishReason: String?
            enum CodingKeys: String, CodingKey {
                case delta
                case finishReason = "finish_reason"
            }
        }

        struct Usage: Decodable {
            var promptTokens: Int?
            var completionTokens: Int?
            enum CodingKeys: String, CodingKey {
                case promptTokens = "prompt_tokens"
                case completionTokens = "completion_tokens"
            }
        }

        struct Failure: Decodable { var message: String? }

        var model: String?
        var choices: [Choice]?
        var usage: Usage?
        var error: Failure?
    }

    public func complete(_ messages: [ChatMessage], model: String, maxTokens: Int) async throws -> ChatReply {
        try await complete(messages, model: model, maxTokens: maxTokens, thinking: true)
    }

    public func complete(_ messages: [ChatMessage], model: String, maxTokens: Int, thinking: Bool) async throws -> ChatReply {
        // Local servers like a low temperature for faithful notes; cloud reasoning models may reject the field.
        // `reasoning_effort: none` turns thinking off on Ollama (and servers that follow OpenAI's field);
        // it's sent only to local servers, where unknown fields are ignored.
        let effort = !thinking && kind == .local ? "none" : nil
        func ask(_ effort: String?) async throws -> ChatClient.Completion {
            try await client.completion(
                model: model, messages: messages, maxTokens: maxTokens,
                temperature: kind == .local ? 0.2 : nil,
                maxTokensField: id == .openAI ? "max_completion_tokens" : "max_tokens",
                reasoningEffort: effort)
        }
        let completion: ChatClient.Completion
        do {
            completion = try await ask(effort)
        } catch ChatClientError.http(let status, _) where effort != nil && (400..<500).contains(status) && status != 429 {
            completion = try await ask(nil)  // A server that doesn't take "none" (Ollama does): ask as usual.
        }
        guard !completion.text.isEmpty else {
            // A reasoning model can spend the whole budget thinking; an empty answer is a failure, not a reply.
            throw ChatClientError.badResponse("\(name) returned no text (finish reason: \(completion.finishReason ?? "none"))")
        }
        return ChatReply(
            text: completion.text, provider: id, model: completion.model ?? model, usage: completion.usage,
            stopReason: completion.finishReason)
    }

    public func completeWithTools(_ messages: [AgentMessage], tools: [ToolSpec], model: String, maxTokens: Int) async throws -> AgentTurn {
        let reply = try await client.toolCompletion(
            model: model, messages: messages, tools: tools, maxTokens: maxTokens, temperature: kind == .local ? 0.2 : nil,
            maxTokensField: id == .openAI ? "max_completion_tokens" : "max_tokens")
        guard !reply.text.isEmpty || !reply.calls.isEmpty else {
            throw ChatClientError.badResponse("\(name) returned neither text nor a tool call (finish reason: \(reply.finishReason ?? "none"))")
        }
        return AgentTurn(
            text: reply.text, toolCalls: reply.calls, provider: id, model: reply.model ?? model, usage: reply.usage, stopReason: reply.finishReason)
    }
}
