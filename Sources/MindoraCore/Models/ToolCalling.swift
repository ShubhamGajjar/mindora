import Foundation

// M4.1: tool calling in the model layer. An agent's conversation carries the model's tool calls
// and their results; each backend gets them in its own wire format (OpenAI-compatible
// `tool_calls`, Anthropic `tool_use` / `tool_result`). See `docs/specs/M4.1.md`.

/// A tool as the model is told about it.
public struct ToolSpec: Sendable, Equatable {
    public var name: String
    public var description: String
    /// The JSON Schema of its arguments (an object schema).
    public var parameters: JSONValue

    public init(name: String, description: String, parameters: JSONValue) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }
}

/// One call the model asked for.
public struct ToolCall: Sendable, Equatable, Codable {
    public var id: String
    public var name: String
    /// Its arguments, an object (an empty one when the model sent nothing readable).
    public var arguments: JSONValue

    public init(id: String, name: String, arguments: JSONValue) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }
}

/// One message of an agent's conversation.
public struct AgentMessage: Sendable, Equatable {
    public enum Role: String, Sendable, Codable { case system, user, assistant, tool }

    public var role: Role
    public var text: String
    /// An assistant turn's tool calls.
    public var toolCalls: [ToolCall]
    /// A tool message's call id.
    public var toolCallID: String?
    /// The backend's own blocks for an assistant turn, sent back unchanged (Anthropic: thinking
    /// blocks must come back as they were for the next request to be accepted).
    public var raw: JSONValue?

    public init(role: Role, text: String, toolCalls: [ToolCall] = [], toolCallID: String? = nil, raw: JSONValue? = nil) {
        self.role = role
        self.text = text
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.raw = raw
    }

    public static func system(_ text: String) -> AgentMessage { AgentMessage(role: .system, text: text) }
    public static func user(_ text: String) -> AgentMessage { AgentMessage(role: .user, text: text) }
    public static func toolResult(_ text: String, for call: ToolCall) -> AgentMessage {
        AgentMessage(role: .tool, text: text, toolCallID: call.id)
    }
}

/// What the model answered: text, tool calls, or both.
public struct AgentTurn: Sendable, Equatable {
    public var text: String
    public var toolCalls: [ToolCall]
    public var provider: ProviderID
    public var model: String
    public var usage: TokenUsage
    public var stopReason: String?
    /// The assistant message to append to the conversation (with the backend's raw blocks).
    public var message: AgentMessage

    public init(text: String, toolCalls: [ToolCall], provider: ProviderID, model: String, usage: TokenUsage = TokenUsage(), stopReason: String? = nil, raw: JSONValue? = nil) {
        self.text = text
        self.toolCalls = toolCalls
        self.provider = provider
        self.model = model
        self.usage = usage
        self.stopReason = stopReason
        self.message = AgentMessage(role: .assistant, text: text, toolCalls: toolCalls, raw: raw)
    }
}

/// A backend that can call tools.
public protocol ToolCallingProvider: ModelProvider {
    func completeWithTools(_ messages: [AgentMessage], tools: [ToolSpec], model: String, maxTokens: Int) async throws -> AgentTurn
}

// MARK: - OpenAI-compatible wire format

public enum OpenAIToolFormat {
    /// `messages` for `chat/completions`.
    public static func messages(_ messages: [AgentMessage]) -> JSONValue {
        .array(messages.map { message in
            switch message.role {
            case .system, .user:
                return .object(["role": .string(message.role.rawValue), "content": .string(message.text)])
            case .assistant:
                var object: [String: JSONValue] = ["role": .string("assistant"), "content": message.text.isEmpty ? .null : .string(message.text)]
                if !message.toolCalls.isEmpty {
                    object["tool_calls"] = .array(message.toolCalls.map { call in
                        .object([
                            "id": .string(call.id), "type": .string("function"),
                            "function": .object(["name": .string(call.name), "arguments": .string(call.arguments.compactJSON)]),
                        ])
                    })
                }
                return .object(object)
            case .tool:
                return .object(["role": .string("tool"), "tool_call_id": .string(message.toolCallID ?? ""), "content": .string(message.text)])
            }
        })
    }

    /// `tools` for `chat/completions`.
    public static func tools(_ tools: [ToolSpec]) -> JSONValue {
        .array(tools.map { tool in
            .object([
                "type": .string("function"),
                "function": .object(["name": .string(tool.name), "description": .string(tool.description), "parameters": tool.parameters]),
            ])
        })
    }

    /// The tool calls in a reply's message. Arguments come as a JSON string (OpenAI) or an object
    /// (some Ollama versions); a call without an id gets one.
    public static func toolCalls(_ message: JSONValue?) -> [ToolCall] {
        guard case .array(let calls)? = message?["tool_calls"] else { return [] }
        // A server that leaves ids out gets ids unique to this turn (review fix: `call_0` every turn
        // repeated across the conversation, which Anthropic refuses after a failover).
        let turn = UUID().uuidString.prefix(8).lowercased()
        return calls.enumerated().compactMap { index, call in
            guard let function = call["function"], let name = function["name"]?.stringValue, !name.isEmpty else { return nil }
            let arguments: JSONValue
            switch function["arguments"] {
            case .string(let text)?: arguments = JSONValue.parse(text) ?? .object([:])
            case .object(let object)?: arguments = .object(object)
            default: arguments = .object([:])
            }
            let id = call["id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "call_\(turn)_\(index)"
            return ToolCall(id: id, name: name, arguments: arguments)
        }
    }
}

// MARK: - Anthropic wire format

public enum AnthropicToolFormat {
    /// The system text and the `messages` for the Messages API. Tool results go back as
    /// `tool_result` blocks in a user turn (several results in one turn); an assistant turn's raw
    /// blocks are sent back unchanged (its thinking blocks included).
    public static func request(_ messages: [AgentMessage]) -> (system: String?, messages: JSONValue) {
        let system = messages.filter { $0.role == .system }.map(\.text).joined(separator: "\n\n")
        var turns: [(role: String, blocks: [JSONValue])] = []
        func add(_ role: String, _ blocks: [JSONValue]) {
            guard !blocks.isEmpty else { return }
            if let last = turns.last, last.role == role {
                turns[turns.count - 1].blocks += blocks
            } else {
                turns.append((role, blocks))
            }
        }
        for message in messages where message.role != .system {
            switch message.role {
            case .user:
                if !message.text.isEmpty { add("user", [.object(["type": .string("text"), "text": .string(message.text)])]) }
            case .tool:
                add("user", [.object(["type": .string("tool_result"), "tool_use_id": .string(message.toolCallID ?? ""), "content": .string(message.text)])])
            case .assistant:
                if case .array(let raw)? = message.raw {
                    add("assistant", raw)
                } else {
                    var blocks: [JSONValue] = []
                    if !message.text.isEmpty { blocks.append(.object(["type": .string("text"), "text": .string(message.text)])) }
                    blocks += message.toolCalls.map { call in
                        .object([
                            "type": .string("tool_use"), "id": .string(call.id), "name": .string(call.name),
                            // Anthropic takes only an object as a call's input.
                            "input": { if case .object = call.arguments { call.arguments } else { .object([:]) } }(),
                        ])
                    }
                    add("assistant", blocks)
                }
            case .system:
                break
            }
        }
        if turns.first?.role == "assistant" { turns.insert(("user", [.object(["type": .string("text"), "text": .string("(continue)")])]), at: 0) }
        return (system.isEmpty ? nil : system, .array(turns.map { .object(["role": .string($0.role), "content": .array($0.blocks)]) }))
    }

    public static func tools(_ tools: [ToolSpec]) -> JSONValue {
        .array(tools.map { .object(["name": .string($0.name), "description": .string($0.description), "input_schema": $0.parameters]) })
    }

    /// The text and tool calls in a reply's `content` blocks.
    public static func reply(_ content: JSONValue?) -> (text: String, calls: [ToolCall]) {
        guard case .array(let blocks)? = content else { return ("", []) }
        var text = ""
        var calls: [ToolCall] = []
        for block in blocks {
            switch block["type"]?.stringValue {
            case "text": text += block["text"]?.stringValue ?? ""
            case "tool_use":
                if let id = block["id"]?.stringValue, let name = block["name"]?.stringValue {
                    calls.append(ToolCall(id: id, name: name, arguments: block["input"] ?? .object([:])))
                }
            default: break
            }
        }
        return (text.trimmingCharacters(in: .whitespacesAndNewlines), calls)
    }
}

extension JSONValue {
    /// An object's value for `key`; nil for anything else.
    public subscript(key: String) -> JSONValue? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    public var stringValue: String? {
        if case .string(let text) = self { return text }
        return nil
    }

    public var numberValue: Double? {
        if case .number(let number) = self { return number }
        return nil
    }

    /// The number as an Int within `range`; nil for anything but a finite number. Never traps,
    /// however large the number a model or server sends (review fix: `Int(1e20)` crashed the app).
    public func clampedInt(_ range: ClosedRange<Int> = -(1 << 52)...(1 << 52)) -> Int? {
        guard let number = numberValue, number.isFinite else { return nil }
        let bounded = Swift.min(Swift.max(number, Double(range.lowerBound)), Double(range.upperBound))
        return Int(bounded)
    }

    /// `text` read as JSON; nil when it isn't.
    public static func parse(_ text: String) -> JSONValue? {
        try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    /// As compact JSON text, keys sorted (stable for tests and prompts).
    public var compactJSON: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
