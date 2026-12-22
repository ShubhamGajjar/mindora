import Foundation

/// The wire protocol between Mindora and MindoraEngine, the helper process that
/// runs local models (PLAN.md D3, docs/adr/0001-engine-xpc-helper.md).
///
/// Messages are plain Codable values, so any transport can carry them.
public enum EngineProtocol {
    /// Bump on any change an older app or helper couldn't decode. The app
    /// refuses to talk to a helper on another version.
    /// 2: completions (M3.1): load, complete, cancel, end session, unload.
    /// 3: completions carry a writer preamble and a bounded word-choice bias (M3.4).
    public static let version = 5
}

/// A request from the app to the engine.
public enum EngineRequest: Codable, Sendable, Equatable {
    /// The cheapest round trip. The reply echoes `nonce`.
    case ping(nonce: UInt64)
    /// The engine's identity: protocol version, process, memory.
    case info
    /// Exit after replying. Honoured only in debug builds, where the self-test
    /// uses it to prove the app survives the helper dying.
    case terminate
    /// Loads a GGUF model for completions from where it sits on disk (M3.1).
    /// Asking again for the model that's loaded, with the same settings, costs nothing.
    case loadModel(CompletionModelLoad)
    /// Continues the text before the caret in one field (M3.1). A newer request
    /// cancels this one if it's still queued or running.
    case complete(CompletionRequest)
    /// Cancels every completion whose `requestID` is at most `through`, queued or running.
    case cancelCompletions(through: UInt64)
    /// Frees one field's context and its KV cache, such as when the field goes away.
    case endSession(id: String)
    /// Frees the completion model and every field's context.
    case unloadModel

    /// Whether sending the request twice is harmless, so a transport may resend
    /// it after the helper died mid-request.
    public var isIdempotent: Bool {
        switch self {
        case .ping, .info, .loadModel, .complete, .cancelCompletions, .endSession, .unloadModel: true
        case .terminate: false
        }
    }
}

/// The engine's answer to one `EngineRequest`.
public enum EngineReply: Codable, Sendable, Equatable {
    case pong(nonce: UInt64, pid: Int32)
    case info(EngineInfo)
    case terminating
    case failure(EngineFailure)
    /// The answer to `.loadModel`.
    case modelLoaded(CompletionModelInfo)
    /// The answer to `.complete`.
    case completion(CompletionReply)
    /// The answer to `.cancelCompletions`, `.endSession` and `.unloadModel`.
    case done
}

/// Who answered: enough to tell helper instances apart and to watch their memory.
public struct EngineInfo: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var engineVersion: String
    /// New every time the helper starts, so a restart shows even if the pid is reused.
    public var instanceID: UUID
    public var pid: Int32
    public var startedAt: Date
    /// Physical footprint: the number Activity Monitor shows as "Memory".
    public var memoryFootprintBytes: UInt64?
    /// Inference backends built into the helper, such as "llama.cpp" (from M3.1) or "mlx".
    public var backends: [String]

    public init(
        protocolVersion: Int,
        engineVersion: String,
        instanceID: UUID,
        pid: Int32,
        startedAt: Date,
        memoryFootprintBytes: UInt64?,
        backends: [String]
    ) {
        self.protocolVersion = protocolVersion
        self.engineVersion = engineVersion
        self.instanceID = instanceID
        self.pid = pid
        self.startedAt = startedAt
        self.memoryFootprintBytes = memoryFootprintBytes
        self.backends = backends
    }
}

/// An error the engine reports in its reply, as opposed to a transport failure.
public struct EngineFailure: Error, Codable, Sendable, Equatable {
    public enum Code: String, Codable, Sendable {
        case badRequest
        case notPermitted
        case internalError
        /// A completion asked for no model loaded, or after an idle unload: load it again.
        case modelNotLoaded
        /// The model file couldn't be loaded.
        case modelLoadFailed
        /// A newer request, or `.cancelCompletions`, replaced this one.
        case cancelled
    }

    public var code: Code
    public var message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }
}

// MARK: - Completions (M3.1, PLAN.md §8 "Engine")

/// How to load a completion model, and how much to keep in memory.
public struct CompletionModelLoad: Codable, Sendable, Equatable {
    /// A GGUF file, used where it is (an Ollama blob, an LM Studio file, Mindora's models folder).
    public var path: String
    /// Tokens each field's context holds: the prompt window plus the suggestion. The helper refuses
    /// values outside `contextRange` and clamps to the model's trained context.
    public var contextTokens: Int

    /// What `contextTokens` may be.
    public static let contextRange = 128...32_768
    /// Layers offloaded to the GPU (Metal): -1 for all, 0 for the CPU only.
    public var gpuLayers: Int
    /// Fields whose context (and KV cache) is kept at once; the least recently used goes first.
    public var maxSessions: Int
    /// Unload after this long without a request; nil keeps the model loaded.
    public var idleUnloadSeconds: Double?
    /// Recurrent-state snapshots per field, so hybrid models (Qwen3.5's linear attention) can roll back
    /// a few tokens instead of starting over. 0 turns it off; ignored for plain transformers.
    public var rollbackSnapshots: Int

    public init(
        path: String,
        contextTokens: Int = 1024,
        gpuLayers: Int = -1,
        maxSessions: Int = 3,
        idleUnloadSeconds: Double? = 900,
        rollbackSnapshots: Int = 0
    ) {
        self.path = path
        self.contextTokens = contextTokens
        self.gpuLayers = gpuLayers
        self.maxSessions = maxSessions
        self.idleUnloadSeconds = idleUnloadSeconds
        self.rollbackSnapshots = rollbackSnapshots
    }
}

/// What the engine loaded.
public struct CompletionModelInfo: Codable, Sendable, Equatable {
    public var path: String
    /// llama.cpp's description, such as "qwen35 0.8B Q4_0".
    public var description: String
    public var sizeBytes: UInt64
    public var parameters: UInt64
    public var trainedContextTokens: Int
    public var contextTokens: Int
    /// Whether layers run on the GPU.
    public var gpuOffload: Bool
    /// A hybrid or recurrent model, which can't drop tokens from the end of its cache without snapshots.
    public var recurrent: Bool
    public var loadMilliseconds: Double
    /// The same model and settings were already loaded, so nothing happened.
    public var alreadyLoaded: Bool

    public init(
        path: String, description: String, sizeBytes: UInt64, parameters: UInt64, trainedContextTokens: Int,
        contextTokens: Int, gpuOffload: Bool, recurrent: Bool, loadMilliseconds: Double, alreadyLoaded: Bool
    ) {
        self.path = path
        self.description = description
        self.sizeBytes = sizeBytes
        self.parameters = parameters
        self.trainedContextTokens = trainedContextTokens
        self.contextTokens = contextTokens
        self.gpuOffload = gpuOffload
        self.recurrent = recurrent
        self.loadMilliseconds = loadMilliseconds
        self.alreadyLoaded = alreadyLoaded
    }
}

/// One completion: the text before the caret in a field, continued by a few tokens.
public struct CompletionRequest: Codable, Sendable, Equatable {
    /// The high 32 bits are the client's scope (random per `CompletionClient`); the low 32 count up
    /// within it. A request is dropped once a higher id has arrived in its scope, or its scope was
    /// cancelled through it; other scopes never affect it (review fix: two clients, or a clock that
    /// went back, made everything `.cancelled`).
    public var requestID: UInt64
    /// The focused field. Each field keeps its own context, so its KV cache is reused as you type.
    public var sessionID: String
    public var textBeforeCaret: String
    /// Carried for fill-in-the-middle later; M3.1 continues the text before the caret only.
    public var textAfterCaret: String?
    /// Tokens to generate at most (8–15 is typical).
    public var maxTokens: Int
    public var stop: CompletionStopRules
    /// Custom instructions as a stable header before the field's text (M3.4): decoded once and kept
    /// at the start of the field's cache, so typing still reuses it. nil or empty for none.
    public var preamble: String?
    /// Small nudges toward your own words (M3.4), applied by the sampler only, so the prompt and its
    /// cache are untouched. Empty (the default, and "Off") changes nothing.
    public var bias: [CompletionBias]

    public init(
        requestID: UInt64,
        sessionID: String,
        textBeforeCaret: String,
        textAfterCaret: String? = nil,
        maxTokens: Int = 12,
        stop: CompletionStopRules = .phrase,
        preamble: String? = nil,
        bias: [CompletionBias] = []
    ) {
        self.requestID = requestID
        self.sessionID = sessionID
        self.textBeforeCaret = textBeforeCaret
        self.textAfterCaret = textAfterCaret
        self.maxTokens = maxTokens
        self.stop = stop
        self.preamble = preamble
        self.bias = bias
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestID = try c.decode(UInt64.self, forKey: .requestID)
        sessionID = try c.decode(String.self, forKey: .sessionID)
        textBeforeCaret = try c.decode(String.self, forKey: .textBeforeCaret)
        textAfterCaret = try c.decodeIfPresent(String.self, forKey: .textAfterCaret)
        maxTokens = try c.decode(Int.self, forKey: .maxTokens)
        stop = try c.decode(CompletionStopRules.self, forKey: .stop)
        preamble = try c.decodeIfPresent(String.self, forKey: .preamble)
        bias = try c.decodeIfPresent([CompletionBias].self, forKey: .bias) ?? []
    }
}

/// One word-choice nudge (M3.4): while the last word generated (or typed, for the first token) is
/// `after`, the first token of `text` gets `logit` added before sampling. `after` nil means the
/// first generated token, which continues the text before the caret. Bounded by the sender
/// (`WordChoice.maxLogit`, `WordChoice.maxEntries`), and clamped again by the engine.
public struct CompletionBias: Codable, Sendable, Equatable, Hashable {
    /// Lowercased word, or nil for the first token.
    public var after: String?
    /// The continuation, usually with its leading space (" meeting").
    public var text: String
    public var logit: Float

    public init(after: String?, text: String, logit: Float) {
        self.after = after
        self.text = text
        self.logit = logit
    }

    /// The most the engine adds to one token, whatever was sent.
    public static let engineLimit: Float = 3
    /// The most entries the engine reads.
    public static let engineMaxEntries = 64
}

extension CompletionRequest {
    /// A new random client scope, with the counter at 0: the first request is scope + 1.
    public static func newScope() -> UInt64 {
        UInt64(UInt32.random(in: 1...UInt32.max)) << 32
    }

    /// `id`'s client scope.
    public static func scope(of id: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: id >> 32) }
}

/// Where a suggestion ends.
public struct CompletionStopRules: Codable, Sendable, Equatable {
    /// Stop after the end of a sentence: . ! ? … (and । 。 ！ ？) followed by a space.
    public var sentenceEnd: Bool
    /// Stop before a line break.
    public var newline: Bool
    /// Stop at the last word break before this many characters.
    public var maxCharacters: Int?
    /// When the token limit cuts a word, drop the partial word.
    public var wholeWords: Bool
    /// Stop before any of these.
    public var stopStrings: [String]
    /// Say nothing when the first word's first token is less likely than this (R5a): a fresh bullet
    /// or an open-ended sentence start, where any guess is mostly wrong. The healed token (the one
    /// that finishes the fragment you typed) isn't gated: the first token after it is.
    public var minFirstProbability: Double?
    /// Stop before a later token less likely than this, at the last whole word.
    public var minProbability: Double?

    public init(
        sentenceEnd: Bool = true,
        newline: Bool = true,
        maxCharacters: Int? = 80,
        wholeWords: Bool = true,
        stopStrings: [String] = [],
        minFirstProbability: Double? = nil,
        minProbability: Double? = nil
    ) {
        self.sentenceEnd = sentenceEnd
        self.newline = newline
        self.maxCharacters = maxCharacters
        self.wholeWords = wholeWords
        self.stopStrings = stopStrings
        self.minFirstProbability = minFirstProbability
        self.minProbability = minProbability
    }

    /// A phrase: up to a sentence end or line break, 80 characters at most, whole words.
    public static let phrase = CompletionStopRules()

    /// Autocomplete's: a phrase, silent when unsure (R5a). A starting point, to be tuned against
    /// the first-token probabilities the trace records.
    public static let confidentPhrase = CompletionStopRules(minFirstProbability: 0.2, minProbability: 0.05)
}

/// Why a suggestion ended where it did.
public enum CompletionStopReason: String, Codable, Sendable {
    case sentenceEnd
    case newline
    case maxCharacters
    case stopString
    case maxTokens
    /// The model ended the text.
    case endOfText
    /// The field's context had no room left.
    case contextFull
    /// What you typed matched the start of the last suggestion, so the rest came back without the model.
    case consumed
    /// Nothing to continue: an empty field.
    case emptyPrompt
    /// The model wasn't sure enough of what came next (R5a).
    case lowConfidence
}

/// A suggestion, with what it cost.
public struct CompletionReply: Codable, Sendable, Equatable {
    public var requestID: UInt64
    public var sessionID: String
    /// What to show after the caret. Can be empty.
    public var text: String
    public var stopReason: CompletionStopReason
    public var timings: CompletionTimings
    /// Other likely suggestions, likeliest first: `text` up to one of its tokens, then a token the
    /// model nearly chose there. A typed letter that leaves `text` may still fit one of these, which
    /// is then shown at once while the model is asked again.
    public var alternatives: [String]

    public init(
        requestID: UInt64, sessionID: String, text: String, stopReason: CompletionStopReason, timings: CompletionTimings,
        alternatives: [String] = []
    ) {
        self.requestID = requestID
        self.sessionID = sessionID
        self.text = text
        self.stopReason = stopReason
        self.timings = timings
        self.alternatives = alternatives
    }
}

/// Where a completion's time went, measured in the engine.
public struct CompletionTimings: Codable, Sendable, Equatable {
    /// Tokens in the prompt window. A partial word's last token isn't counted: token healing
    /// leaves it out and generates it again.
    public var promptTokens: Int
    /// Prompt tokens already in the field's KV cache, kept.
    public var reusedTokens: Int
    /// Prompt tokens decoded for this request.
    public var decodedTokens: Int
    /// Tokens the model generated, not counting a healed one.
    public var generatedTokens: Int
    /// A new context was made for the field (first request, or after it was dropped).
    public var newContext: Bool
    /// Time spent waiting behind an earlier request.
    public var queueMilliseconds: Double
    /// Tokenizing and decoding the new prompt tokens.
    public var prefillMilliseconds: Double
    /// Generating the suggestion.
    public var generateMilliseconds: Double
    /// From arrival in the engine to the reply.
    public var totalMilliseconds: Double
    /// How likely the first freely chosen token was (R5a), for tuning the gate; nil when none was.
    public var firstProbability: Double?

    public init(
        promptTokens: Int = 0, reusedTokens: Int = 0, decodedTokens: Int = 0, generatedTokens: Int = 0,
        newContext: Bool = false, queueMilliseconds: Double = 0, prefillMilliseconds: Double = 0,
        generateMilliseconds: Double = 0, totalMilliseconds: Double = 0
    ) {
        self.promptTokens = promptTokens
        self.reusedTokens = reusedTokens
        self.decodedTokens = decodedTokens
        self.generatedTokens = generatedTokens
        self.newContext = newContext
        self.queueMilliseconds = queueMilliseconds
        self.prefillMilliseconds = prefillMilliseconds
        self.generateMilliseconds = generateMilliseconds
        self.totalMilliseconds = totalMilliseconds
    }
}
