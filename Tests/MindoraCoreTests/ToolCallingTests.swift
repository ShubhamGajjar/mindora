import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// M4.1 part A: tool calls in each backend's wire format.
@Suite struct ToolCallingFormatTests {
    let call = ToolCall(id: "call_1", name: "vault_search", arguments: .object(["query": .string("budget")]))
    var conversation: [AgentMessage] {
        [.system("You help."), .user("Find the budget note."), AgentTurn(text: "", toolCalls: [call], provider: .ollama, model: "m").message,
         .toolResult("Budget 2027.md", for: call)]
    }

    @Test func openAIMessagesCarryToolCallsAndResults() {
        guard case .array(let messages) = OpenAIToolFormat.messages(conversation) else { Issue.record("not an array"); return }
        #expect(messages.count == 4)
        #expect(messages[2]["role"]?.stringValue == "assistant" && messages[2]["content"] == .null)
        #expect(messages[2]["tool_calls"]?.compactJSON.contains(#""arguments":"{\"query\":\"budget\"}""#) == true)
        #expect(messages[3]["role"]?.stringValue == "tool" && messages[3]["tool_call_id"]?.stringValue == "call_1")
        let tools = OpenAIToolFormat.tools([ToolSpec(name: "vault_search", description: "Search notes", parameters: .object(["type": .string("object")]))])
        #expect(tools.compactJSON == #"[{"function":{"description":"Search notes","name":"vault_search","parameters":{"type":"object"}},"type":"function"}]"#)
    }

    @Test func openAIToolCallsParseFromStringsOrObjects() {
        let message = JSONValue.parse(#"{"tool_calls":[{"id":"a","function":{"name":"x","arguments":"{\"n\":1}"}},{"function":{"name":"y","arguments":{"m":"2"}}},{"function":{"name":"z","arguments":"not json"}}]}"#)
        let calls = OpenAIToolFormat.toolCalls(message)
        #expect(calls.map(\.name) == ["x", "y", "z"])
        #expect(calls[0].arguments["n"]?.numberValue == 1)
        // No id from the server: one unique to this turn (review fix).
        #expect(calls[1].id.hasPrefix("call_") && calls[1].id.hasSuffix("_1") && calls[1].arguments["m"]?.stringValue == "2")
        #expect(calls[2].arguments == .object([:]))
    }

    @Test func anthropicGroupsToolResultsAndKeepsRawBlocks() {
        let raw = JSONValue.parse(#"[{"type":"thinking","thinking":"","signature":"sig"},{"type":"tool_use","id":"call_1","name":"vault_search","input":{"query":"budget"}}]"#)!
        var messages = conversation
        messages[2] = AgentTurn(text: "", toolCalls: [call], provider: .anthropic, model: "m", raw: raw).message
        messages.append(.toolResult("Second result", for: ToolCall(id: "call_2", name: "vault_read", arguments: .object([:]))))
        let (system, turns) = AnthropicToolFormat.request(messages)
        #expect(system == "You help.")
        guard case .array(let list) = turns else { Issue.record("not an array"); return }
        #expect(list.map { $0["role"]?.stringValue } == ["user", "assistant", "user"])
        // The thinking block goes back unchanged, and both results share one user turn.
        #expect(list[1]["content"] == raw)
        guard case .array(let results)? = list[2]["content"] else { Issue.record("no results"); return }
        #expect(results.map { $0["tool_use_id"]?.stringValue } == ["call_1", "call_2"])
        let (text, calls) = AnthropicToolFormat.reply(JSONValue.parse(#"[{"type":"text","text":"Looking "},{"type":"tool_use","id":"t","name":"vault_read","input":{"path":"a.md"}}]"#))
        #expect(text == "Looking" && calls == [ToolCall(id: "t", name: "vault_read", arguments: .object(["path": .string("a.md")]))])
    }
}

extension ChatClientTests {
    @Test func openAICompatibleSendsToolsAndReadsCalls() async throws {
        let provider = OpenAICompatibleProvider(
            id: .ollama, name: "Ollama", kind: .local, baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            session: session { request, body in
                let json = Self.json(body)
                #expect((json["tools"] as? [[String: Any]])?.first?["type"] as? String == "function")
                return (200, Data(#"{"model":"gemma4:26b","choices":[{"finish_reason":"tool_calls","message":{"content":"","tool_calls":[{"id":"c1","type":"function","function":{"name":"vault_search","arguments":"{\"query\":\"budget\"}"}}]}}],"usage":{"prompt_tokens":40,"completion_tokens":9}}"#.utf8))
            })
        let turn = try await provider.completeWithTools(
            [.user("Find the budget note.")], tools: [ToolSpec(name: "vault_search", description: "Search", parameters: .object(["type": .string("object")]))],
            model: "gemma4:26b", maxTokens: 500)
        #expect(turn.toolCalls == [ToolCall(id: "c1", name: "vault_search", arguments: .object(["query": .string("budget")]))])
        #expect(turn.usage == TokenUsage(inputTokens: 40, outputTokens: 9) && turn.stopReason == "tool_calls")
    }

    @Test func anthropicSendsToolsAndKeepsTheContentBlocks() async throws {
        let provider = AnthropicProvider(apiKey: "sk-test", session: session { request, body in
            let json = Self.json(body)
            #expect((json["tools"] as? [[String: Any]])?.first?["input_schema"] != nil)
            #expect(json["tool_choice"] == nil)  // automatic: current models refuse a forced choice
            #expect(json["fallbacks"] as? String == "default")
            return (200, Data(#"{"model":"claude-opus-5-5","stop_reason":"tool_use","content":[{"type":"thinking","thinking":"","signature":"s"},{"type":"tool_use","id":"t1","name":"vault_search","input":{"query":"budget"}}],"usage":{"input_tokens":50,"output_tokens":12}}"#.utf8))
        })
        let turn = try await provider.completeWithTools(
            [.system("You help."), .user("Find the budget note.")], tools: [ToolSpec(name: "vault_search", description: "Search", parameters: .object(["type": .string("object")]))],
            model: "claude-opus-5-5", maxTokens: 2_000)
        #expect(turn.toolCalls.map(\.name) == ["vault_search"])
        guard case .array(let raw)? = turn.message.raw else { Issue.record("no raw blocks"); return }
        #expect(raw.first?["type"]?.stringValue == "thinking")
    }
}
