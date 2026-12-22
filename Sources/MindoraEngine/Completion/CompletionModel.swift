import MindoraCore

/// What the completion driver needs from a loaded model. `LlamaModel` is the real one; tests use a
/// fake, so the KV-reuse logic runs under `swift test` without a model file. Not thread-safe:
/// `CompletionService` uses it from one serial queue.
public protocol CompletionLanguageModel: AnyObject {
    /// What was loaded. The service fills in the load time.
    var info: CompletionModelInfo { get }
    /// Whether `tokenize` puts a beginning-of-text token first.
    var addsBOS: Bool { get }
    /// The text's tokens, with the model's leading special token if it uses one.
    func tokenize(_ text: String) -> [Int32]
    /// A token's text, as UTF-8 bytes (a token can end partway through a character).
    func piece(_ token: Int32) -> [UInt8]
    /// End of text, end of turn, or another token that ends generation.
    func isEndOfGeneration(_ token: Int32) -> Bool
    /// Tokens whose text starts with `prefix`: what a partial word's last token may turn into.
    func tokens(startingWith prefix: [UInt8]) -> [Int32]
    /// A new context with an empty KV cache, for one field.
    func makeContext() throws -> any CompletionContext
    /// For an instruct model whose chat format is known: the tokens that open a turn asking to
    /// continue the text, then the model's turn, which the field's text starts (prefill), with
    /// thinking left off. nil for a base model: it's given the text alone (R5a).
    /// At most `limit` tokens: the instructions are cut from the front, the turn's markers kept.
    func chatPrefix(instructions: String?, limit: Int) -> [Int32]?
    /// Tokens whose text has a line break: never a suggestion's first token (you press Return
    /// yourself), so after "." or "," it continues the line instead of ending it.
    var lineBreakTokens: [Int32] { get }
}

extension CompletionLanguageModel {
    public func chatPrefix(instructions: String?, limit: Int) -> [Int32]? { nil }
    public var lineBreakTokens: [Int32] { [] }
}

/// One field's context: its KV cache and the logits of the last decoded token (a llama_context).
public protocol CompletionContext: AnyObject {
    /// Tokens the cache holds at most.
    var capacity: Int { get }
    /// Tokens one `decode` call accepts at most.
    var batchSize: Int { get }
    /// Drops the cache from `position` to the end. False when the model can't, such as a recurrent
    /// state with no snapshot there; the caller then clears the cache and starts over.
    func removeTokens(from position: Int) -> Bool
    /// Empties the cache.
    func clear()
    /// Decodes `tokens` at positions starting from `position`, keeping the last one's logits for `sampleNext`.
    func decode(_ tokens: ArraySlice<Int32>, at position: Int) throws
    /// The most likely next token after the last decode (greedy).
    func sampleNext() -> Int32
    /// The most likely of `candidates` after the last decode.
    func sampleNext(among candidates: [Int32]) -> Int32
    /// `sampleNext()` with `bias` added to those tokens' logits first (M3.4's word choice). An empty
    /// bias must give exactly `sampleNext()`.
    func sampleNext(bias: [Int32: Float]) -> Int32
    /// `sampleNext(among:)` with `bias` added first.
    func sampleNext(among candidates: [Int32], bias: [Int32: Float]) -> Int32
    /// Waits for queued decodes to finish (the GPU runs them asynchronously), so timings split honestly.
    func synchronize()
    /// How likely `token` was after the last decode: its softmax over the raw logits (no bias), for
    /// the confidence gate (R5a). nil when it can't be told.
    func probability(of token: Int32) -> Double?
    /// The `k` likeliest next tokens after the last decode (only among `candidates` when given),
    /// with their softmax probabilities over the raw logits, likeliest first.
    func topTokens(_ k: Int, among candidates: [Int32]?) -> [(token: Int32, probability: Double)]
}

extension CompletionContext {
    public func synchronize() {}
    public func probability(of token: Int32) -> Double? { nil }
    public func topTokens(_ k: Int, among candidates: [Int32]?) -> [(token: Int32, probability: Double)] { [] }
}
