import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Claude through the Messages API, over raw HTTP (there's no Swift SDK).
///
/// Follows the current API: `anthropic-version: 2026-10-21`, adaptive thinking (always
/// on for current models) steered by `output_config.effort`, no sampling parameters,
/// server-side fallbacks on a safety decline, and `stop_reason: "refusal"` handled
/// before reading content.
public struct AnthropicProvider: ModelProvider, ToolCallingProvider {
    public static let defaultModel = "claude-opus-5-5"
    public static let apiVersion = "2026-10-21"
    public static let fallbackBeta = "server-side-fallback-2026-07-01"

    public let id = ProviderID.anthropic
    public let name = "Anthropic"
    public let kind = ProviderKind.cloud
    public var baseURL = URL(string: "https://api.anthropic.com/v1")!
    /// `low` … `max`. Claude Opus 5.5 defaults to `medium`; it's set explicitly so the choice is visible.
    public var effort = "medium"
    private let apiKey: String
    private let session: URLSession
    private let maxRetries: Int
    /// The first retry waits one unit, the second four (unless the API sends `retry-after`).
    private let retryUnit: Duration

    public init(apiKey: String, session: URLSession = .shared, maxRetries: Int = 2, retryUnit: Duration = .seconds(1)) {
        self.apiKey = apiKey
        self.session = session
        self.maxRetries = maxRetries
        self.retryUnit = retryUnit
    }

    /// The models this key can use. `GET /v1/models` spends no tokens, so it doubles as the connection test.
    public func models() async throws -> [String] {
        var ids: [String] = []
        var after: String?
        var pages = 0
        repeat {
            // At most 20 pages, and never the same cursor twice (Q5): a repeated `last_id` looped forever.
            pages += 1
            var components = URLComponents(url: baseURL.appending(path: "models"), resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "limit", value: "100")] + (after.map { [URLQueryItem(name: "after_id", value: $0)] } ?? [])
            var request = URLRequest(url: components.url!)
            request.timeoutInterval = 15
            let page: ModelPage = try await decode(send(request))
            ids += page.data.map(\.id)
            let next = page.hasMore == true ? page.lastID : nil
            after = next == after ? nil : next
        } while after != nil && pages < 20
        return ids
    }

    public func complete(_ messages: [ChatMessage], model: String, maxTokens: Int) async throws -> ChatReply {
        var request = URLRequest(url: baseURL.appending(path: "messages"))
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue(Self.fallbackBeta, forHTTPHeaderField: "anthropic-beta")
        request.httpBody = try JSONEncoder().encode(Self.body(messages, model: model, maxTokens: maxTokens, effort: effort))
        let reply: MessageResponse = try await decode(send(request))
        if reply.stopReason == "refusal" {
            let category = reply.stopDetails?.category.map { " (\($0))" } ?? ""
            throw ModelError.refused("\(reply.model ?? model) declined\(category)\(reply.stopDetails?.explanation.map { ": \($0)" } ?? "")")
        }
        let text = reply.content.filter { $0.type == "text" }.compactMap(\.text).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            // Thinking can use the whole budget; an empty answer is a failure, not a reply.
            throw ChatClientError.badResponse("\(reply.model ?? model) returned no text (stop reason: \(reply.stopReason ?? "none"))")
        }
        return ChatReply(
            text: text,
            provider: id,
            model: reply.model ?? model,
            usage: TokenUsage(inputTokens: reply.usage?.inputTokens, outputTokens: reply.usage?.outputTokens),
            stopReason: reply.stopReason)
    }

    public func stream(_ messages: [ChatMessage], model: String, maxTokens: Int) -> AsyncThrowingStream<ChatStreamEvent, any Error> {
        #if canImport(Darwin)
        var request = URLRequest(url: baseURL.appending(path: "messages"))
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue(Self.fallbackBeta, forHTTPHeaderField: "anthropic-beta")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        var body = Self.body(messages, model: model, maxTokens: maxTokens, effort: effort)
        body.stream = true
        do {
            request.httpBody = try JSONEncoder().encode(body)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        let (session, maxRetries, retryUnit, prepared) = (session, maxRetries, retryUnit, request)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let bytes = try await Self.openStream(prepared, session: session, maxRetries: maxRetries, retryUnit: retryUnit)
                    var reply = ChatReply(text: "", provider: .anthropic, model: model)
                    var text = ""
                    var refusal: StreamEvent.Delta?
                    for try await payload in EventStream.payloads(bytes) {
                        guard let event = try? JSONDecoder().decode(StreamEvent.self, from: payload) else { continue }
                        switch event.type {
                        case "message_start":
                            if let served = event.message?.model { reply.model = served }
                            reply.usage.inputTokens = event.message?.usage?.inputTokens
                        case "content_block_delta" where event.delta?.type == "text_delta":
                            // Thinking deltas are skipped; only the answer is shown.
                            if let chunk = event.delta?.text, !chunk.isEmpty {
                                text += chunk
                                continuation.yield(.text(chunk))
                            }
                        case "message_delta":
                            reply.stopReason = event.delta?.stopReason ?? reply.stopReason
                            if event.delta?.stopReason == "refusal" { refusal = event.delta }
                            if let output = event.usage?.outputTokens { reply.usage.outputTokens = output }
                        case "error":
                            let detail = event.error.map { "\($0.type ?? "error"): \($0.message ?? "")" } ?? "stream error"
                            throw ChatClientError.http(status: 200, body: detail)
                        default:
                            break
                        }
                    }
                    if let refusal {
                        let category = refusal.stopDetails?.category.map { " (\($0))" } ?? ""
                        throw ModelError.refused("\(reply.model) declined\(category)")
                    }
                    reply.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !reply.text.isEmpty else {
                        throw ChatClientError.badResponse("\(reply.model) returned no text (stop reason: \(reply.stopReason ?? "none"))")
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

    #if canImport(Darwin)
    /// Opens the stream, retrying overload, rate-limit and server errors as `send` does.
    private static func openStream(
        _ request: URLRequest, session: URLSession, maxRetries: Int, retryUnit: Duration
    ) async throws -> URLSession.AsyncBytes {
        var attempt = 0
        while true {
            do {
                return try await EventStream.open(request, session: session)
            } catch let error as EventStream.StatusError {
                if [429, 500, 502, 503, 504, 529].contains(error.status), attempt < maxRetries {
                    attempt += 1
                    try await Task.sleep(for: min(error.retryAfter.map { Duration.seconds($0) } ?? retryUnit * (attempt * attempt), .seconds(20)))
                    continue
                }
                throw ChatClientError.http(status: error.status, body: describeError(error.body))
            }
        }
    }
    #endif

    /// One event of a streamed Messages API reply.
    private struct StreamEvent: Decodable {
        struct Message: Decodable {
            var model: String?
            var usage: MessageResponse.Usage?
        }

        struct Delta: Decodable {
            var type: String?
            var text: String?
            var stopReason: String?
            var stopDetails: MessageResponse.StopDetails?

            enum CodingKeys: String, CodingKey {
                case type, text
                case stopReason = "stop_reason"
                case stopDetails = "stop_details"
            }
        }

        struct Failure: Decodable {
            var type: String?
            var message: String?
        }

        var type: String
        var message: Message?
        var delta: Delta?
        var usage: MessageResponse.Usage?
        var error: Failure?
    }

    /// One turn with tools (M4.1). The assistant's content blocks come back as `raw` and are sent
    /// back unchanged next time (thinking blocks must be). Tool choice stays automatic: current
    /// models refuse a forced one.
    public func completeWithTools(_ messages: [AgentMessage], tools: [ToolSpec], model: String, maxTokens: Int) async throws -> AgentTurn {
        var request = URLRequest(url: baseURL.appending(path: "messages"))
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue(Self.fallbackBeta, forHTTPHeaderField: "anthropic-beta")
        let (system, turns) = AnthropicToolFormat.request(messages)
        var body: [String: JSONValue] = [
            "model": .string(model), "max_tokens": .number(Double(maxTokens)), "messages": turns,
            "output_config": .object(["effort": .string(effort)]), "fallbacks": .string("default"),
        ]
        if let system { body["system"] = .string(system) }
        if !tools.isEmpty { body["tools"] = AnthropicToolFormat.tools(tools) }
        request.httpBody = try JSONEncoder().encode(body)
        let data = try await send(request)
        guard let reply = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw ChatClientError.badResponse("unexpected response")
        }
        let stop = reply["stop_reason"]?.stringValue
        if stop == "refusal" {
            let category = reply["stop_details"]?["category"]?.stringValue.map { " (\($0))" } ?? ""
            throw ModelError.refused("\(reply["model"]?.stringValue ?? model) declined\(category)")
        }
        let (text, calls) = AnthropicToolFormat.reply(reply["content"])
        guard !text.isEmpty || !calls.isEmpty else {
            throw ChatClientError.badResponse("\(reply["model"]?.stringValue ?? model) returned neither text nor a tool call (stop reason: \(stop ?? "none"))")
        }
        let usage = TokenUsage(
            inputTokens: reply["usage"]?["input_tokens"]?.clampedInt(0...(1 << 40)),
            outputTokens: reply["usage"]?["output_tokens"]?.clampedInt(0...(1 << 40)))
        return AgentTurn(
            text: text, toolCalls: calls, provider: id, model: reply["model"]?.stringValue ?? model, usage: usage, stopReason: stop,
            raw: reply["content"])
    }

    /// The request body: system messages go to `system`, the rest must alternate user/assistant.
    static func body(_ messages: [ChatMessage], model: String, maxTokens: Int, effort: String) -> RequestBody {
        let system = messages.filter { $0.role == "system" }.map(\.content).joined(separator: "\n\n")
        var turns: [RequestBody.Message] = []
        for message in messages where message.role != "system" && !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let role = message.role == "assistant" ? "assistant" : "user"
            if let last = turns.last, last.role == role {
                turns[turns.count - 1].content += "\n\n" + message.content
            } else {
                turns.append(.init(role: role, content: message.content))
            }
        }
        if turns.first?.role == "assistant" {
            turns.insert(.init(role: "user", content: "(continue)"), at: 0)
        }
        return RequestBody(
            model: model, maxTokens: maxTokens, system: system.isEmpty ? nil : system, messages: turns,
            outputConfig: .init(effort: effort), fallbacks: "default")
    }

    /// Sends with the auth headers, retrying overload, rate-limit and server errors twice
    /// (honouring `retry-after`), as the official SDKs do.
    private func send(_ request: URLRequest) async throws -> Data {
        var request = request
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        var attempt = 0
        while true {
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                throw ChatClientError.unreachable(error.localizedDescription)
            }
            guard let http = response as? HTTPURLResponse else { throw ChatClientError.badResponse("not HTTP") }
            if (200..<300).contains(http.statusCode) {
                return data
            }
            let retryable = [429, 500, 502, 503, 504, 529].contains(http.statusCode)
            if retryable, attempt < maxRetries {
                attempt += 1
                let asked = http.value(forHTTPHeaderField: "retry-after").flatMap(Double.init).map { Duration.seconds($0) }
                try await Task.sleep(for: min(asked ?? retryUnit * (attempt * attempt), .seconds(20)))
                continue
            }
            throw ChatClientError.http(status: http.statusCode, body: Self.describeError(data))
        }
    }

    /// "rate_limit_error: … (req_…)" from the API's error body, or the raw body.
    static func describeError(_ data: Data) -> String {
        guard let body = try? JSONDecoder().decode(ErrorBody.self, from: data) else {
            return String(decoding: data.prefix(300), as: UTF8.self)
        }
        return "\(body.error.type): \(body.error.message)" + (body.requestID.map { " (\($0))" } ?? "")
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ChatClientError.badResponse("unexpected response: \(error)")
        }
    }

    struct RequestBody: Encodable, Equatable {
        struct Message: Encodable, Equatable {
            var role: String
            var content: String
        }

        struct OutputConfig: Encodable, Equatable {
            var effort: String
        }

        var model: String
        var maxTokens: Int
        var system: String?
        var messages: [Message]
        var outputConfig: OutputConfig
        var fallbacks: String
        var stream: Bool?

        enum CodingKeys: String, CodingKey {
            case model, system, messages, fallbacks, stream
            case maxTokens = "max_tokens"
            case outputConfig = "output_config"
        }
    }

    private struct MessageResponse: Decodable {
        struct Block: Decodable {
            var type: String
            var text: String?
        }

        struct Usage: Decodable {
            var inputTokens: Int?
            var outputTokens: Int?

            enum CodingKeys: String, CodingKey {
                case inputTokens = "input_tokens"
                case outputTokens = "output_tokens"
            }
        }

        struct StopDetails: Decodable {
            var category: String?
            var explanation: String?
        }

        var model: String?
        var content: [Block]
        var stopReason: String?
        var stopDetails: StopDetails?
        var usage: Usage?

        enum CodingKeys: String, CodingKey {
            case model, content, usage
            case stopReason = "stop_reason"
            case stopDetails = "stop_details"
        }
    }

    private struct ModelPage: Decodable {
        struct Model: Decodable {
            var id: String
        }

        var data: [Model]
        var hasMore: Bool?
        var lastID: String?

        enum CodingKeys: String, CodingKey {
            case data
            case hasMore = "has_more"
            case lastID = "last_id"
        }
    }

    private struct ErrorBody: Decodable {
        struct Detail: Decodable {
            var type: String
            var message: String
        }

        var error: Detail
        var requestID: String?

        enum CodingKeys: String, CodingKey {
            case error
            case requestID = "request_id"
        }
    }
}
