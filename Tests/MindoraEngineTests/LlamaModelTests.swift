import Foundation
import MindoraCore
import Testing
@testable import MindoraEngine

/// The real llama.cpp path, in this process. Opt in with a model:
/// `MINDORA_TEST_GGUF=/path/to/model.gguf swift test --filter LlamaModelTests`
/// (`MINDORA_TEST_SNAPSHOTS=N` sets the rollback snapshots for hybrid models).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MINDORA_TEST_GGUF"] != nil, "set MINDORA_TEST_GGUF to a GGUF file"))
struct LlamaModelTests {
    let settings = CompletionModelLoad(
        path: ProcessInfo.processInfo.environment["MINDORA_TEST_GGUF"] ?? "",
        rollbackSnapshots: Int(ProcessInfo.processInfo.environment["MINDORA_TEST_SNAPSHOTS"] ?? "") ?? 0)

    @Test func tokensRoundTripThroughPieces() throws {
        let model = try LlamaModel.load(settings)
        let text = "Hello world, नमस्ते ❤"
        let tokens = model.tokenize(text)
        let body = model.addsBOS ? Array(tokens.dropFirst()) : tokens
        let bytes = body.flatMap { model.piece($0) }
        #expect(String(decoding: bytes, as: UTF8.self) == text)
    }

    @Test func typingReusesTheCache() throws {
        let model = try LlamaModel.load(settings)
        print("Loaded \(model.info.description), recurrent: \(model.info.recurrent), GPU: \(model.info.gpuOffload)")
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let text = "Thanks for sending the notes from yesterday's meeting. I will"
        var id: UInt64 = 0
        var replies: [CompletionReply] = []
        for end in stride(from: 30, through: text.count, by: 1) {
            id += 1
            let reply = try sessions.complete(
                CompletionRequest(requestID: id, sessionID: "field", textBeforeCaret: String(text.prefix(end))), isCancelled: { false })
            replies.append(reply)
            let t = reply.timings
            print(String(format: "%3d %@ %5.1f ms (prefill %.1f, gen %.1f) prompt %d reused %d decoded %d gen %d ⟨%@⟩",
                         end, reply.stopReason.rawValue.padding(toLength: 11, withPad: " ", startingAt: 0), t.totalMilliseconds,
                         t.prefillMilliseconds, t.generateMilliseconds, t.promptTokens, t.reusedTokens, t.decodedTokens,
                         t.generatedTokens, reply.text))
        }
        let modelReplies = replies.dropFirst().filter { $0.stopReason != .consumed }
        let reused = modelReplies.reduce(0) { $0 + $1.timings.reusedTokens }
        let prompt = modelReplies.reduce(0) { $0 + $1.timings.promptTokens }
        print(String(format: "KV reuse %.1f%%", prompt == 0 ? 0 : Double(reused) / Double(prompt) * 100))
        // Hybrid models (Qwen3.5) can't reliably cut their cache back in this llama.cpp (snapshots are experimental).
        if !model.info.recurrent {
            #expect(reused > prompt / 2)
        }
        #expect(replies.contains { !$0.text.isEmpty })
    }

    /// M3.4: a custom-instructions preamble and word-choice bias on every keystroke keep the cache
    /// reused (the preamble is the cached prefix; the bias only touches sampling), and a bias that's
    /// empty changes nothing.
    @Test func personalizationKeepsReuseHigh() throws {
        let model = try LlamaModel.load(settings)
        let text = "Thanks for sending the notes from yesterday's meeting. I will send the draft by Thursday and"
        let preamble = WriterPreamble.text(instructions: "I'm Sam, a product manager. I write short, friendly emails.", appName: "Mail")
        var counts = WordCounts()
        counts.add(String(repeating: "I will send the draft by Thursday afternoon. Thanks for the notes. ", count: 4))
        func run(preamble: String?, strength: Double) throws -> (reuse: Double, texts: [String], milliseconds: [Double]) {
            let sessions = CompletionSessions(model: model, maxSessions: 1)
            var id: UInt64 = 0
            var replies: [CompletionReply] = []
            for end in stride(from: 20, through: text.count, by: 1) {
                id += 1
                let typed = String(text.prefix(end))
                replies.append(try sessions.complete(
                    CompletionRequest(
                        requestID: id, sessionID: "field", textBeforeCaret: typed, maxTokens: 10, preamble: preamble,
                        bias: WordChoice.bias(before: typed, counts: counts, strength: strength)),
                    isCancelled: { false }))
            }
            let answered = replies.dropFirst().filter { $0.stopReason != .consumed }
            let reused = answered.reduce(0) { $0 + $1.timings.reusedTokens }
            let prompt = answered.reduce(0) { $0 + $1.timings.promptTokens }
            return (prompt == 0 ? 0 : Double(reused) / Double(prompt), replies.map(\.text), answered.map(\.timings.totalMilliseconds).sorted())
        }
        let plain = try run(preamble: nil, strength: 0)
        let personal = try run(preamble: preamble, strength: 0.5)
        let off = try run(preamble: nil, strength: 0)
        func p50(_ values: [Double]) -> Double { values.isEmpty ? 0 : values[values.count / 2] }
        print(String(format: "KV reuse: plain %.1f%% (p50 %.1f ms), preamble + word choice Medium %.1f%% (p50 %.1f ms)",
                     plain.reuse * 100, p50(plain.milliseconds), personal.reuse * 100, p50(personal.milliseconds)))
        for (a, b) in zip(plain.texts, personal.texts).prefix(80) where a != b { print("  ⟨\(a)⟩ → ⟨\(b)⟩") }
        #expect(off.texts == plain.texts)
        if !model.info.recurrent {
            #expect(personal.reuse > 0.9)
        }
    }
}

extension LlamaModelTests {
    /// Mid-word, a suggestion is only the rest of the word: it never repeats letters already typed
    /// (the user saw "tomor" + "tomorrow" = "tomortomorrow").
    @Test func midWordSuggestionsNeverRepeatTypedLetters() throws {
        let model = try LlamaModel.load(settings)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let sentences = [
            "I will see you tomorrow at the office",
            "Thanks for the update, I really appreciate your help with this",
            "Please find the attached document and let me know what you think",
            "Hello everyone, welcome to the weekly meeting",
            "Hi this is just a summary of my experience",
            "The committee approved the accommodation budget",
            "Let me summarize the occurrence quickly",
        ]
        var id: UInt64 = 0
        var bad: [String] = []
        for sentence in sentences {
            for end in 3...sentence.count {
                let typed = String(sentence.prefix(end))
                guard let last = typed.last, last.isLetter else { continue }
                id += 1
                let reply = try sessions.complete(
                    CompletionRequest(requestID: id, sessionID: "s\(sentence.count)", textBeforeCaret: typed), isCancelled: { false })
                let word = typed.split(separator: " ").last.map(String.init) ?? ""
                let rest = reply.text.prefix { $0.isLetter }
                print("⟨\(word)⟩ + ⟨\(reply.text)⟩ [\(reply.stopReason.rawValue)]")
                // A repeat: the suggestion starts by spelling out the whole word again.
                if word.count >= 2, rest.count >= 2, rest.lowercased().hasPrefix(word.lowercased()) {
                    bad.append("\(word)|\(reply.text)")
                }
            }
        }
        print("REPEATS:", bad)
        #expect(bad.isEmpty)
    }
}
