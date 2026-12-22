import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// Provider tests share the stubbed network with `ChatClientTests`, so they live in its serialized suite.
extension ChatClientTests {
    func session(_ handler: @escaping StubURLProtocol.Handler) -> URLSession {
        StubURLProtocol.handler.withLock { $0 = handler }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    static func json(_ body: Data?) -> [String: Any] {
        ((try? JSONSerialization.jsonObject(with: body ?? Data())) as? [String: Any]) ?? [:]
    }

    @Test func anthropicSendsTheCurrentAPIShape() async throws {
        let provider = AnthropicProvider(apiKey: "sk-test", session: session { request, body in
            #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
            #expect(request.value(forHTTPHeaderField: "x-api-key") == "sk-test")
            #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
            #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "server-side-fallback-2026-07-01")
            let json = Self.json(body)
            #expect(json["model"] as? String == "claude-opus-5-5")
            #expect(json["max_tokens"] as? Int == 2_000)
            #expect(json["system"] as? String == "Be brief.")
            #expect(json["temperature"] == nil)  // Current models reject sampling parameters.
            #expect(json["fallbacks"] as? String == "default")
            #expect((json["output_config"] as? [String: Any])?["effort"] as? String == "medium")
            let messages = json["messages"] as? [[String: String]] ?? []
            #expect(messages.map { $0["role"] ?? "" } == ["user", "assistant", "user"])  // Merged so roles alternate.
            #expect(messages.first?["content"] == "Hi\n\nAre you there?")
            let reply = #"{"model":"claude-opus-5-5","stop_reason":"end_turn","content":[{"type":"thinking","thinking":""},{"type":"text","text":"Hello"},{"type":"text","text":" there"}],"usage":{"input_tokens":12,"output_tokens":3}}"#
            return (200, Data(reply.utf8))
        })
        let reply = try await provider.complete(
            [.system("Be brief."), .user("Hi"), .user("Are you there?"), .assistant("Yes."), .user("Good.")],
            model: AnthropicProvider.defaultModel, maxTokens: 2_000)
        #expect(reply == ChatReply(
            text: "Hello there", provider: .anthropic, model: "claude-opus-5-5",
            usage: TokenUsage(inputTokens: 12, outputTokens: 3), stopReason: "end_turn"))
    }

    @Test func anthropicTurnsARefusalIntoAnError() async {
        let provider = AnthropicProvider(apiKey: "sk-test", session: session { _, _ in
            (200, Data(#"{"model":"claude-opus-5-5","stop_reason":"refusal","stop_details":{"type":"refusal","category":"cyber"},"content":[]}"#.utf8))
        })
        await #expect(throws: ModelError.self) {
            _ = try await provider.complete([.user("…")], model: "claude-opus-5-5", maxTokens: 100)
        }
    }

    @Test func anthropicRetriesOverloadThenReportsTheAPIError() async {
        let calls = Mutex(0)
        let provider = AnthropicProvider(apiKey: "sk-test", session: session { _, _ in
            calls.withLock { $0 += 1 }
            let body = #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"},"request_id":"req_1"}"#
            return (529, Data(body.utf8))
        }, maxRetries: 1, retryUnit: .milliseconds(1))
        await #expect(throws: ChatClientError.http(status: 529, body: "overloaded_error: Overloaded (req_1)")) {
            _ = try await provider.complete([.user("Hi")], model: "claude-opus-5-5", maxTokens: 100)
        }
        #expect(calls.withLock { $0 } == 2)  // The first try plus one retry.
    }

    @Test func anthropicTreatsAnEmptyAnswerAsAFailure() async {
        let provider = AnthropicProvider(apiKey: "sk-test", session: session { _, _ in
            let reply = #"{"model":"claude-opus-5-5","stop_reason":"max_tokens","content":[{"type":"thinking","thinking":""}],"usage":{"input_tokens":5,"output_tokens":16000}}"#
            return (200, Data(reply.utf8))
        })
        await #expect(throws: ChatClientError.badResponse("claude-opus-5-5 returned no text (stop reason: max_tokens)")) {
            _ = try await provider.complete([.user("Summarize")], model: "claude-opus-5-5", maxTokens: 16_000)
        }
    }

    @Test func anthropicLeavesOutEmptyMessages() {
        let body = AnthropicProvider.body([.user("Hi"), .assistant("  "), .user("There")], model: "m", maxTokens: 10, effort: "medium")
        #expect(body.messages.map(\.content) == ["Hi\n\nThere"])
    }

    @Test func openAICompatibleTreatsAnEmptyAnswerAsAFailure() async {
        let provider = OpenAICompatibleProvider.lmStudio(session: session { _, _ in
            (200, Data(#"{"choices":[{"message":{"content":"<think>a long thought</think>"},"finish_reason":"length"}]}"#.utf8))
        })
        await #expect(throws: ChatClientError.badResponse("LM Studio returned no text (finish reason: length)")) {
            _ = try await provider.complete([.user("Hello")], model: "qwen", maxTokens: 10)
        }
    }

    @Test func anthropicListsModelsAcrossPages() async throws {
        let provider = AnthropicProvider(apiKey: "sk-test", session: session { request, _ in
            let after = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "after_id" }?.value
            let page = after == nil
                ? #"{"data":[{"id":"claude-opus-5-5"}],"has_more":true,"last_id":"claude-opus-5-5"}"#
                : #"{"data":[{"id":"claude-sonnet-5-5"}],"has_more":false,"last_id":"claude-sonnet-5-5"}"#
            return (200, Data(page.utf8))
        })
        #expect(try await provider.models() == ["claude-opus-5-5", "claude-sonnet-5-5"])
    }

    @Test func openAICompatibleSendsTheKeyAndReadsUsage() async throws {
        let provider = OpenAICompatibleProvider(
            id: .openAI, name: "OpenAI", kind: .cloud, baseURL: URL(string: "https://api.openai.com/v1")!, apiKey: "sk-oa",
            session: session { request, body in
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-oa")
                let json = Self.json(body)
                #expect(json["max_completion_tokens"] as? Int == 500)  // OpenAI's name for the limit.
                #expect(json["temperature"] == nil)  // Not sent to cloud models.
                let reply = #"{"model":"gpt-x","choices":[{"message":{"content":"Hi"},"finish_reason":"stop"}],"usage":{"prompt_tokens":9,"completion_tokens":1}}"#
                return (200, Data(reply.utf8))
            })
        let reply = try await provider.complete([.user("Hello")], model: "gpt-x", maxTokens: 500)
        #expect(reply.usage == TokenUsage(inputTokens: 9, outputTokens: 1))
        #expect(reply.stopReason == "stop")
    }

    @Test func localServersGetALowTemperatureAndNoKey() async throws {
        let provider = OpenAICompatibleProvider.ollama(session: session { request, body in
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let json = Self.json(body)
            #expect(json["temperature"] as? Double == 0.2)
            #expect(json["max_tokens"] as? Int == 300)
            return (200, Data(#"{"choices":[{"message":{"content":"ok"}}]}"#.utf8))
        })
        #expect(try await provider.complete([.user("Hello")], model: "gemma4:26b", maxTokens: 300).text == "ok")
    }
}
