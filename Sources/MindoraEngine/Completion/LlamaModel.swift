import Foundation
import MindoraCore
import llama

/// A GGUF model loaded through llama.cpp's C API (MIT; release b13368, the build behind v1.2.0),
/// with every layer on the GPU through Metal by default. Not thread-safe: `CompletionService`
/// uses it from one serial queue.
public final class LlamaModel: CompletionLanguageModel {
    public enum LoadError: Error, CustomStringConvertible {
        case unreadable(String)
        case contextFailed(Int)

        public var description: String {
            switch self {
            case .unreadable(let path): "llama.cpp couldn't load \(path) (not a GGUF it supports?)"
            case .contextFailed(let tokens): "llama.cpp couldn't make a \(tokens)-token context"
            }
        }
    }

    private let model: OpaquePointer
    private let vocab: OpaquePointer
    private let settings: CompletionModelLoad
    public let info: CompletionModelInfo
    public let addsBOS: Bool
    /// Tokens in the vocabulary (the logit-bias sampler needs it).
    let vocabularySize: Int32
    /// Every token's text, and the tokens by their first one and two bytes, for token healing. (Most
    /// tokens start with a space, so one byte alone narrows it down little.)
    private var pieces: [[UInt8]] = []
    private var byFirstByte: [[Int32]] = Array(repeating: [], count: 256)
    private var byFirstTwoBytes: [Int: [Int32]] = [:]
    /// The instruct chat format, when the GGUF's template is one autocomplete knows (R5a).
    let chatFormat: ChatFormat?
    public private(set) var lineBreakTokens: [Int32] = []

    /// Instruct formats autocomplete can prefill.
    enum ChatFormat: Equatable {
        /// Gemma 4: `<|turn>user … <turn|>` then `<|turn>model`. Thinking is on only with `<|think|>`
        /// in a system turn, which is never sent.
        case gemma4

        static func from(template: String?) -> ChatFormat? {
            guard let template else { return nil }
            return template.contains("<|turn>") && template.contains("<turn|>") ? .gemma4 : nil
        }
    }

    /// What the chat turn asks for.
    static let continueInstruction = "Continue my text from exactly where it stops, in the same language and voice. Reply with the continuation only."

    /// Loads the model, reading the file where it is (mmap; nothing is copied).
    public static func load(_ settings: CompletionModelLoad) throws -> LlamaModel {
        LlamaBackend.start()
        var params = llama_model_default_params()
        params.n_gpu_layers = Int32(clamping: settings.gpuLayers)
        guard let model = llama_model_load_from_file(settings.path, params) else {
            throw LoadError.unreadable(settings.path)
        }
        return LlamaModel(model: model, settings: settings)
    }

    private init(model: OpaquePointer, settings: CompletionModelLoad) {
        self.model = model
        self.vocab = llama_model_get_vocab(model)
        self.settings = settings
        self.addsBOS = llama_vocab_get_add_bos(vocab)
        self.vocabularySize = llama_vocab_n_tokens(vocab)
        self.chatFormat = ChatFormat.from(template: llama_model_chat_template(model, nil).map { String(cString: $0) })
        var description = [CChar](repeating: 0, count: 256)
        let length = llama_model_desc(model, &description, description.count)
        let name = length > 0
            ? String(decoding: description.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self) : "unknown"
        self.info = CompletionModelInfo(
            path: settings.path, description: name, sizeBytes: llama_model_size(model), parameters: llama_model_n_params(model),
            trainedContextTokens: Int(llama_model_n_ctx_train(model)), contextTokens: settings.contextTokens,
            gpuOffload: llama_supports_gpu_offload() && settings.gpuLayers != 0,
            recurrent: llama_model_is_recurrent(model) || llama_model_is_hybrid(model), loadMilliseconds: 0, alreadyLoaded: false)
        let count = Int(max(0, llama_vocab_n_tokens(vocab)))
        pieces.reserveCapacity(count)
        for token in 0..<Int32(count) {
            let bytes = piece(token)
            pieces.append(bytes)
            if let first = bytes.first {
                byFirstByte[Int(first)].append(token)
            }
            if bytes.count >= 2 {
                byFirstTwoBytes[Int(bytes[0]) << 8 | Int(bytes[1]), default: []].append(token)
            }
            if bytes.contains(0x0A) || bytes.contains(0x0D) { lineBreakTokens.append(token) }
        }
    }

    deinit {
        llama_model_free(model)
    }

    /// Without llama.cpp's special tokens (review fix: a GGUF with `add_eos` would end every prompt
    /// with EOS), and BOS put first by hand when the model wants it.
    public func tokenize(_ text: String) -> [Int32] {
        let utf8 = Array(text.utf8)
        var tokens = [llama_token](repeating: 0, count: utf8.count + 8)
        var count = Self.tokenize(vocab, utf8, into: &tokens)
        if count < 0 {
            tokens = [llama_token](repeating: 0, count: Int(-count))
            count = Self.tokenize(vocab, utf8, into: &tokens)
        }
        let body = Array(tokens.prefix(Int(max(0, count))))
        let bos = llama_vocab_bos(vocab)
        guard addsBOS, bos >= 0 else { return body }
        return [bos] + body
    }

    private static func tokenize(
        _ vocab: OpaquePointer, _ utf8: [UInt8], into tokens: inout [llama_token], special: Bool = false
    ) -> Int32 {
        let capacity = Int32(clamping: tokens.count)
        return utf8.withUnsafeBufferPointer { bytes in
            bytes.withMemoryRebound(to: CChar.self) { text in
                llama_tokenize(vocab, text.baseAddress, Int32(clamping: text.count), &tokens, capacity, false, special)
            }
        }
    }

    public func chatPrefix(instructions: String?, limit: Int) -> [Int32]? {
        guard chatFormat == .gemma4 else { return nil }
        var ask = Self.continueInstruction
        if let instructions, instructions.contains(where: { !$0.isWhitespace }) {
            ask = instructions.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + ask
        }
        // Only the turn markers are special: the instructions are the user's text, read as text.
        let open = specialTokens("<|turn>user\n")
        let close = specialTokens("<turn|>\n<|turn>model\n")
        var body = tokenize(ask)
        if addsBOS, !body.isEmpty { body.removeFirst() }
        let bos = llama_vocab_bos(vocab)
        let lead = (addsBOS && bos >= 0 ? [bos] : []) + open
        // Too long: the instructions lose their start (the conversation's oldest lines), never the
        // markers that open the turn or put the model in its own (review fix).
        let room = max(0, limit - lead.count - close.count)
        return lead + Array(body.suffix(room)) + close
    }

    /// `text` with its special-token markup read as those tokens.
    private func specialTokens(_ text: String) -> [Int32] {
        let utf8 = Array(text.utf8)
        var tokens = [llama_token](repeating: 0, count: utf8.count + 8)
        let count = Self.tokenize(vocab, utf8, into: &tokens, special: true)
        return Array(tokens.prefix(Int(max(0, count))))
    }

    public func piece(_ token: Int32) -> [UInt8] {
        var buffer = [CChar](repeating: 0, count: 32)
        var length = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, false)
        if length < 0 {
            buffer = [CChar](repeating: 0, count: Int(-length))
            length = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, false)
        }
        return buffer.prefix(Int(max(0, length))).map { UInt8(bitPattern: $0) }
    }

    /// End of text or turn, or any other control token: a chat model opening a thinking channel
    /// (`<|channel>`) or a new turn ends the suggestion there, never shows as text (R5a).
    public func isEndOfGeneration(_ token: Int32) -> Bool {
        llama_vocab_is_eog(vocab, token) || llama_vocab_is_control(vocab, token)
    }

    public func tokens(startingWith prefix: [UInt8]) -> [Int32] {
        guard let first = prefix.first else { return [] }
        guard prefix.count >= 2 else { return byFirstByte[Int(first)] }
        let bucket = byFirstTwoBytes[Int(first) << 8 | Int(prefix[1])] ?? []
        return prefix.count == 2 ? bucket : bucket.filter { pieces[Int($0)].starts(with: prefix) }
    }

    /// A field's context size: `wanted`, clamped to 128 up to the trained context (when known).
    static func contextTokens(_ wanted: Int, trained: Int) -> Int {
        let ceiling = trained > 0 ? max(trained, CompletionModelLoad.contextRange.lowerBound) : CompletionModelLoad.contextRange.upperBound
        return min(max(wanted, CompletionModelLoad.contextRange.lowerBound), ceiling)
    }

    public func makeContext() throws -> any CompletionContext {
        var params = llama_context_default_params()
        // Never 0 (llama.cpp's "the whole trained context", gigabytes per field) and never past what
        // the model was trained on; `CompletionService.load` already refused nonsense.
        let tokens = Self.contextTokens(settings.contextTokens, trained: info.trainedContextTokens)
        params.n_ctx = UInt32(clamping: tokens)
        params.n_batch = UInt32(clamping: min(512, tokens))
        params.n_ubatch = params.n_batch
        params.n_seq_max = 1
        // Sliding-window models (Gemma) keep every position, so the cache can be cut back anywhere.
        params.swa_full = true
        // Hybrid models (Qwen3.5) can only roll back to a recurrent-state snapshot.
        params.n_rs_seq = UInt32(clamping: max(0, settings.rollbackSnapshots))
        params.no_perf = true
        guard let context = llama_init_from_model(model, params) else {
            throw LoadError.contextFailed(settings.contextTokens)
        }
        return LlamaContext(context: context, model: self)
    }
}

/// One field's llama_context: its KV cache, a reusable batch and a greedy sampler.
final class LlamaContext: CompletionContext {
    private let context: OpaquePointer
    private let batch: OpaquePointer
    private let sampler: UnsafeMutablePointer<llama_sampler>
    /// Keeps the model alive while its context is.
    private let model: LlamaModel
    let capacity: Int
    let batchSize: Int

    struct DecodeError: Error, CustomStringConvertible {
        var code: Int32
        var description: String { "llama_process failed (\(code))" }
    }

    init(context: OpaquePointer, model: LlamaModel) {
        self.context = context
        self.model = model
        self.batch = llama_batch_ext_init(context)
        let chain = llama_sampler_chain_init(llama_sampler_chain_default_params())!
        llama_sampler_chain_add(chain, llama_sampler_init_greedy())
        self.sampler = chain
        self.capacity = Int(llama_n_ctx(context))
        self.batchSize = Int(llama_n_batch(context))
    }

    deinit {
        llama_sampler_free(sampler)
        llama_batch_ext_free(batch)
        llama_free(context)
    }

    func removeTokens(from position: Int) -> Bool {
        // Every position is still there (swa_full), so only a recurrent state can refuse: it can go
        // back only to one of its snapshots.
        llama_memory_seq_rm(llama_get_memory(context), 0, llama_pos(position), -1)
    }

    func synchronize() {
        llama_synchronize(context)
    }

    /// The `k` likeliest next tokens after the last decode, with their softmax probabilities over
    /// the raw logits (diagnostics now; candidates to snap to later).
    func topTokens(_ k: Int, among candidates: [Int32]? = nil) -> [(token: Int32, probability: Double)] {
        let count = Int(model.vocabularySize)
        guard k > 0, let logits = llama_get_logits_ith(context, -1) else { return [] }
        var largest = -Float.infinity
        for index in 0..<count where logits[index] > largest { largest = logits[index] }
        var sum = 0.0
        for index in 0..<count { sum += exp(Double(logits[index] - largest)) }
        guard sum > 0 else { return [] }
        var best: [(token: Int32, logit: Float)] = []
        func consider(_ index: Int) {
            let logit = logits[index]
            if best.count < k || logit > best[best.count - 1].logit {
                best.append((Int32(index), logit))
                best.sort { $0.logit > $1.logit }
                if best.count > k { best.removeLast() }
            }
        }
        if let candidates {
            for token in candidates where token >= 0 && Int(token) < count { consider(Int(token)) }
        } else {
            for index in 0..<count { consider(index) }
        }
        return best.map { ($0.token, exp(Double($0.logit - largest)) / sum) }
    }

    func probability(of token: Int32) -> Double? {
        let count = Int(model.vocabularySize)
        guard token >= 0, Int(token) < count, let logits = llama_get_logits_ith(context, -1) else { return nil }
        var largest = -Float.infinity
        for index in 0..<count where logits[index] > largest { largest = logits[index] }
        guard largest.isFinite else { return nil }
        var sum = 0.0
        for index in 0..<count { sum += exp(Double(logits[index] - largest)) }
        return sum > 0 ? exp(Double(logits[Int(token)] - largest)) / sum : nil
    }

    func clear() {
        llama_memory_clear(llama_get_memory(context), true)
    }

    func decode(_ tokens: ArraySlice<Int32>, at position: Int) throws {
        llama_batch_ext_clear(batch)
        let last = tokens.count - 1
        for (offset, token) in tokens.enumerated() {
            let index = llama_batch_ext_add_token(batch, 0, token)
            guard index >= 0 else { throw DecodeError(code: index) }
            var pos = llama_pos(position + offset)
            llama_batch_ext_set_pos(batch, index, &pos)
            llama_batch_ext_set_output_logits(batch, index, offset == last)
        }
        let result = llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch)
        guard result == 0 else { throw DecodeError(code: result) }
    }

    func sampleNext() -> Int32 {
        llama_sampler_sample(sampler, context, -1)
    }

    func sampleNext(among candidates: [Int32]) -> Int32 {
        sampleNext(among: candidates, bias: [:])
    }

    /// Word choice (M3.4) through llama.cpp's own logit-bias sampler, ahead of the greedy one in a
    /// chain made for this step (the bias changes with the last word). Sampling only: the prompt
    /// and the KV cache are untouched. No bias: the usual greedy chain, exactly as before.
    func sampleNext(bias: [Int32: Float]) -> Int32 {
        guard !bias.isEmpty else { return sampleNext() }
        var entries = bias.filter { $0.key >= 0 && $0.key < model.vocabularySize }.map { llama_logit_bias(token: $0.key, bias: $0.value) }
        guard !entries.isEmpty, let chain = llama_sampler_chain_init(llama_sampler_chain_default_params()) else { return sampleNext() }
        defer { llama_sampler_free(chain) }
        let count = Int32(entries.count)
        let biasSampler = entries.withUnsafeMutableBufferPointer {
            llama_sampler_init_logit_bias(model.vocabularySize, count, $0.baseAddress)
        }
        llama_sampler_chain_add(chain, biasSampler)
        llama_sampler_chain_add(chain, llama_sampler_init_greedy())
        return llama_sampler_sample(chain, context, -1)
    }

    /// Token healing's pick among a partial word's candidates, read from the logits directly, with
    /// any word-choice bias added the same way the logit-bias sampler adds it.
    func sampleNext(among candidates: [Int32], bias: [Int32: Float]) -> Int32 {
        guard let logits = llama_get_logits_ith(context, -1), var best = candidates.first else { return sampleNext(bias: bias) }
        var bestLogit = -Float.infinity
        for candidate in candidates {
            let logit = logits[Int(candidate)] + (bias[candidate] ?? 0)
            if logit > bestLogit {
                best = candidate
                bestLogit = logit
            }
        }
        return best
    }
}

/// llama.cpp's process-wide setup, once.
enum LlamaBackend {
    private static let started: Void = {
        // Only errors: llama.cpp's info lines would flood the helper's stderr. Set before anything
        // else, so the Metal device's start-up lines are quiet too.
        llama_log_set({ level, text, _ in
            if level.rawValue >= GGML_LOG_LEVEL_ERROR.rawValue, level != GGML_LOG_LEVEL_CONT, let text {
                fputs(text, stderr)
            }
        }, nil)
        llama_backend_init()
    }()

    static func start() {
        _ = started
    }
}
