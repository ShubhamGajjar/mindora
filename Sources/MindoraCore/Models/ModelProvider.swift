import Foundation

/// Names a model backend: a built-in one, or `custom:<name>` for an extra OpenAI-compatible server.
public struct ProviderID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    public static let lmStudio = ProviderID(rawValue: "lmStudio")
    public static let ollama = ProviderID(rawValue: "ollama")
    public static let anthropic = ProviderID(rawValue: "anthropic")
    public static let openAI = ProviderID(rawValue: "openAI")
    public static let gemini = ProviderID(rawValue: "gemini")
    public static let openRouter = ProviderID(rawValue: "openRouter")
    public static let groq = ProviderID(rawValue: "groq")
    public static let mistral = ProviderID(rawValue: "mistral")

    public static func custom(_ name: String) -> ProviderID { ProviderID(rawValue: "custom:\(name)") }
}

/// Local backends run on this Mac; cloud backends send data out (PLAN.md §5.4).
public enum ProviderKind: String, Codable, Sendable {
    case local, cloud
}

/// A specific model on a specific backend, written "provider/model" in the API.
public struct ModelChoice: Codable, Sendable, Hashable, CustomStringConvertible {
    public var provider: ProviderID
    public var model: String

    public init(provider: ProviderID, model: String) {
        self.provider = provider
        self.model = model
    }

    /// Parses "provider/model"; the model part may itself contain slashes ("lmStudio/qwen/qwen3.6-35b-a3b").
    public init?(_ text: String) {
        guard let slash = text.firstIndex(of: "/"), slash != text.startIndex, text.index(after: slash) != text.endIndex else {
            return nil
        }
        provider = ProviderID(rawValue: String(text[..<slash]))
        model = String(text[text.index(after: slash)...])
    }

    public var description: String { "\(provider.rawValue)/\(model)" }

    enum CodingKeys: String, CodingKey { case provider, model }

    /// Reads "provider/model" (how you'd write it by hand) or `{"provider": …, "model": …}`.
    public init(from decoder: any Decoder) throws {
        if let text = try? decoder.singleValueContainer().decode(String.self) {
            guard let choice = ModelChoice(text) else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: decoder.codingPath, debugDescription: #"expected "provider/model", got "\#(text)""#))
            }
            self = choice
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decode(ProviderID.self, forKey: .provider)
        model = try c.decode(String.self, forKey: .model)
    }

    /// Writes "provider/model", unless a custom server's name has a slash that would make it ambiguous.
    public func encode(to encoder: any Encoder) throws {
        if provider.rawValue.contains("/") {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(provider, forKey: .provider)
            try c.encode(model, forKey: .model)
        } else {
            var c = encoder.singleValueContainer()
            try c.encode(description)
        }
    }
}

/// What a request is for; recorded in the usage log and used by routing defaults.
public enum ChatPurpose: String, Codable, Sendable {
    case chat, summary, test
    /// Transcript clean-up during and after meetings, such as Hinglish romanization (M1.3).
    case transcript
    /// Dictation clean-up and command mode (M2.2); routed like `transcript`.
    case dictation
}

/// `local` data never leaves the Mac, whatever the routing mode (PLAN.md §5.4, privacy labels).
public enum ChatPrivacy: String, Codable, Sendable {
    case normal, local
}

public struct ChatRequest: Sendable {
    public var messages: [ChatMessage]
    public var purpose: ChatPurpose
    public var privacy: ChatPrivacy
    public var maxTokens: Int
    /// Ask for one exact model; the routing mode still decides whether it's allowed.
    public var model: ModelChoice?
    /// False for short mechanical tasks: reasoning models answer straight away (on Ollama about
    /// 0.2 s instead of 3–10 s). Servers that don't know the setting ignore it.
    public var thinking: Bool
    /// False for warm-ups (Q4): they keep a model loaded, and each wrote a usage row (seven after
    /// every dictation), skewing the usage numbers.
    public var logsUsage = true

    public init(
        messages: [ChatMessage], purpose: ChatPurpose = .chat, privacy: ChatPrivacy = .normal, maxTokens: Int = 16_000,
        model: ModelChoice? = nil, thinking: Bool = true
    ) {
        self.messages = messages
        self.purpose = purpose
        self.privacy = privacy
        self.maxTokens = maxTokens
        self.model = model
        self.thinking = thinking
    }
}

public struct TokenUsage: Codable, Sendable, Equatable {
    public var inputTokens: Int?
    public var outputTokens: Int?

    public init(inputTokens: Int? = nil, outputTokens: Int? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

public struct ChatReply: Codable, Sendable, Equatable {
    public var text: String
    public var provider: ProviderID
    /// The model that actually answered (a fallback may differ from the one asked for).
    public var model: String
    public var usage: TokenUsage
    public var stopReason: String?

    public init(text: String, provider: ProviderID, model: String, usage: TokenUsage = TokenUsage(), stopReason: String? = nil) {
        self.text = text
        self.provider = provider
        self.model = model
        self.usage = usage
        self.stopReason = stopReason
    }
}

/// A model backend: LM Studio, Ollama, a cloud API, later the built-in engine.
public protocol ModelProvider: Sendable {
    var id: ProviderID { get }
    var name: String { get }
    var kind: ProviderKind { get }
    /// The model IDs it offers. Cheap: no tokens are spent.
    func models() async throws -> [String]
    func complete(_ messages: [ChatMessage], model: String, maxTokens: Int) async throws -> ChatReply
    /// The same, with reasoning off when `thinking` is false, where the backend supports it.
    func complete(_ messages: [ChatMessage], model: String, maxTokens: Int, thinking: Bool) async throws -> ChatReply
    /// The reply as it's written: text chunks, then the whole reply with its usage.
    func stream(_ messages: [ChatMessage], model: String, maxTokens: Int) -> AsyncThrowingStream<ChatStreamEvent, any Error>
}

extension ModelProvider {
    public func complete(_ messages: [ChatMessage], model: String, maxTokens: Int, thinking: Bool) async throws -> ChatReply {
        try await complete(messages, model: model, maxTokens: maxTokens)
    }

    /// Backends without streaming send their whole reply as one chunk.
    public func stream(_ messages: [ChatMessage], model: String, maxTokens: Int) -> AsyncThrowingStream<ChatStreamEvent, any Error> {
        completeAsStream(self, messages, model: model, maxTokens: maxTokens)
    }
}

/// Why the router or a provider couldn't produce an answer.
public enum ModelError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The routing mode or the request's privacy forbids this provider.
    case blocked(String)
    case noModelAvailable(String)
    /// The model declined (a safety classifier on Claude, for instance).
    case refused(String)

    public var description: String {
        switch self {
        case .blocked(let reason): "Blocked: \(reason)"
        case .noModelAvailable(let reason): "No model available: \(reason)"
        case .refused(let reason): "The model declined: \(reason)"
        }
    }
}
