import Foundation
import MindoraCore
import Synchronization
import Testing
@testable import MindoraEngine

/// A model without weights: one token per Unicode scalar, and a "language model" that continues the
/// decoded text the way `corpus` does (the character after the longest matching suffix). Its contexts
/// check positions like llama.cpp does, so the driver's bookkeeping is tested for real.
final class FakeLanguageModel: CompletionLanguageModel {
    static let bos: Int32 = 1_000_000
    static let eog: Int32 = 0

    let corpus: [Int32]
    let addsBOS: Bool
    let capacity: Int
    let batchSize: Int
    /// False acts like a recurrent model: the cache can't be cut back.
    let canRemove: Bool
    /// Slows every decode call, for cancellation tests.
    let decodeDelay: Duration
    let stats: Stats
    /// The bias of every biased sampling step.
    let biasSteps = Mutex<[[Int32: Float]]>([])
    /// Each character's probability for the confidence gate (R5a); nil: none told.
    var probabilities: [Character: Double]?
    /// An instruct model's chat prefix (R5a); nil: a base model.
    var chat: [Int32]?
    /// A runner-up for some characters: offered as the second likeliest token where the greedy pick is the key.
    var runnerUp: [Character: Character] = [:]

    func chatPrefix(instructions: String?, limit: Int) -> [Int32]? { chat.map { Array($0.suffix(limit)) } }
    var lineBreakTokens: [Int32] { [10] }

    final class Stats: Sendable {
        private let state = Mutex((decoded: 0, decodeCalls: 0, contexts: 0))
        var decoded: Int { state.withLock { $0.decoded } }
        var decodeCalls: Int { state.withLock { $0.decodeCalls } }
        var contexts: Int { state.withLock { $0.contexts } }
        func decode(_ count: Int) { state.withLock { $0.decoded += count; $0.decodeCalls += 1 } }
        func context() { state.withLock { $0.contexts += 1 } }
    }

    init(
        corpus: String, addsBOS: Bool = false, capacity: Int = 256, batchSize: Int = 64, canRemove: Bool = true,
        decodeDelay: Duration = .zero, stats: Stats = Stats()
    ) {
        self.corpus = corpus.unicodeScalars.map { Int32($0.value) }
        self.addsBOS = addsBOS
        self.capacity = capacity
        self.batchSize = batchSize
        self.canRemove = canRemove
        self.decodeDelay = decodeDelay
        self.stats = stats
    }

    var info: CompletionModelInfo {
        CompletionModelInfo(
            path: "/fake.gguf", description: "fake", sizeBytes: 0, parameters: 0, trainedContextTokens: capacity,
            contextTokens: capacity, gpuOffload: false, recurrent: !canRemove, loadMilliseconds: 0, alreadyLoaded: false)
    }

    func tokenize(_ text: String) -> [Int32] {
        (addsBOS ? [Self.bos] : []) + text.unicodeScalars.map { Int32($0.value) }
    }

    func piece(_ token: Int32) -> [UInt8] {
        Unicode.Scalar(UInt32(token)).map { Array(String($0).utf8) } ?? []
    }

    func isEndOfGeneration(_ token: Int32) -> Bool { token == Self.eog }

    /// One token per character, so only the character itself starts with its own text.
    func tokens(startingWith prefix: [UInt8]) -> [Int32] {
        let scalars = Array(String(decoding: prefix, as: UTF8.self).unicodeScalars)
        return scalars.count == 1 ? [Int32(scalars[0].value)] : []
    }

    func makeContext() throws -> any CompletionContext {
        stats.context()
        return Context(model: self)
    }

    /// The character after the longest suffix of `history` found in the corpus.
    func next(after history: [Int32]) -> Int32 {
        let text = history.filter { $0 != Self.bos }
        for length in stride(from: min(16, text.count), through: 1, by: -1) {
            let suffix = Array(text.suffix(length))
            var start = 0
            while start + length < corpus.count {
                if Array(corpus[start..<(start + length)]) == suffix {
                    return corpus[start + length]
                }
                start += 1
            }
        }
        return Self.eog
    }

    final class Context: CompletionContext {
        let model: FakeLanguageModel
        private(set) var kv: [Int32] = []
        var capacity: Int { model.capacity }
        var batchSize: Int { model.batchSize }

        init(model: FakeLanguageModel) {
            self.model = model
        }

        func removeTokens(from position: Int) -> Bool {
            guard model.canRemove else { return false }
            kv.removeSubrange(min(position, kv.count)...)
            return true
        }

        func clear() { kv = [] }

        struct PositionError: Error {}

        func decode(_ tokens: ArraySlice<Int32>, at position: Int) throws {
            guard position == kv.count, tokens.count <= batchSize, kv.count + tokens.count <= capacity else { throw PositionError() }
            if model.decodeDelay > .zero {
                Thread.sleep(forTimeInterval: Double(model.decodeDelay.components.attoseconds) / 1e18)
            }
            kv.append(contentsOf: tokens)
            model.stats.decode(tokens.count)
        }

        func sampleNext() -> Int32 { model.next(after: kv) }

        func topTokens(_ k: Int, among candidates: [Int32]?) -> [(token: Int32, probability: Double)] {
            let next = model.next(after: kv)
            guard let scalar = Unicode.Scalar(UInt32(next)), let other = model.runnerUp[Character(scalar)],
                let otherScalar = other.unicodeScalars.first
            else { return [(next, 0.9)] }
            return [(next, 0.6), (Int32(otherScalar.value), 0.3)]
        }

        func probability(of token: Int32) -> Double? {
            guard let table = model.probabilities, let scalar = Unicode.Scalar(UInt32(token)) else { return nil }
            return table[Character(scalar)] ?? 0.9
        }

        func sampleNext(among candidates: [Int32]) -> Int32 {
            let next = model.next(after: kv)
            return candidates.contains(next) ? next : candidates[0]
        }

        /// No logits here: a bias of at least 1 wins outright (the strongest), smaller ones don't
        /// change the pick, and a ban (−100 or less) on the greedy pick gives its runner-up. Every
        /// biased step is recorded.
        func sampleNext(bias: [Int32: Float]) -> Int32 {
            model.biasSteps.withLock { $0.append(bias) }
            if let (token, logit) = bias.max(by: { $0.value < $1.value }), logit >= 1 { return token }
            let next = sampleNext()
            if let ban = bias[next], ban <= -100, let scalar = Unicode.Scalar(UInt32(next)), let other = model.runnerUp[Character(scalar)],
                let otherScalar = other.unicodeScalars.first
            {
                return Int32(otherScalar.value)
            }
            return next
        }

        func sampleNext(among candidates: [Int32], bias: [Int32: Float]) -> Int32 {
            model.biasSteps.withLock { $0.append(bias) }
            if let (token, logit) = bias.filter({ candidates.contains($0.key) }).max(by: { $0.value < $1.value }), logit >= 1 { return token }
            return sampleNext(among: candidates)
        }
    }
}

let fakeCorpus = "Thanks for the notes from yesterday. I will send the draft by Thursday afternoon.\nBest, Sam"

private func request(_ id: UInt64, _ text: String, session: String = "field", maxTokens: Int = 40) -> CompletionRequest {
    CompletionRequest(requestID: id, sessionID: session, textBeforeCaret: text, maxTokens: maxTokens)
}

@Suite struct CompletionSessionsTests {
    @Test func theFirstRequestDecodesThePromptAndGenerates() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let reply = try sessions.complete(request(1, "Thanks for the no"), isCancelled: { false })
        #expect(reply.text == "tes from yesterday.")
        #expect(reply.stopReason == .sentenceEnd)
        // The partial word's last token ("o") is healed: generated again, not part of the prompt.
        #expect(reply.timings.promptTokens == 16)
        #expect(reply.timings.reusedTokens == 0)
        #expect(reply.timings.decodedTokens == 16)
        #expect(reply.timings.newContext)
    }

    @Test func aNewCharacterDecodesOnlyWhatChanged() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        _ = try sessions.complete(request(1, "I will send the dr"), isCancelled: { false })
        let before = model.stats.decoded
        // "x" doesn't continue the suggestion "aft by Thursday afternoon.", so the model runs again
        // (and the fake has nothing to say after an "x").
        let reply = try sessions.complete(request(2, "I will send the drx"), isCancelled: { false })
        #expect(reply.stopReason == .endOfText)
        // The prompt is "I will send the dr" (the "x" is healed): its last token is decoded again.
        #expect(reply.timings.reusedTokens == 17)
        #expect(reply.timings.decodedTokens == 1)
        #expect(!reply.timings.newContext)
        #expect(model.stats.decoded - before == 2)  // That token, then the healed "x".
    }

    @Test func typingTheSuggestionServesTheRestWithoutTheModel() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let first = try sessions.complete(request(1, "I will send the dr"), isCancelled: { false })
        #expect(first.text.hasPrefix("aft"))
        let decodes = model.stats.decodeCalls
        let second = try sessions.complete(request(2, "I will send the dra"), isCancelled: { false })
        #expect(second.stopReason == .consumed)
        #expect(second.text == String(first.text.dropFirst()))
        let third = try sessions.complete(request(3, "I will send the draf"), isCancelled: { false })
        #expect(third.text == String(first.text.dropFirst(2)))
        #expect(model.stats.decodeCalls == decodes)
    }

    @Test func backspaceKeepsTheSharedPrefix() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        _ = try sessions.complete(request(1, "Thanks for the notes"), isCancelled: { false })
        let reply = try sessions.complete(request(2, "Thanks for the note"), isCancelled: { false })
        // The prompt is "Thanks for the not" ("e" is healed); its last token is always decoded again.
        #expect(reply.timings.reusedTokens == 17)
        #expect(reply.timings.decodedTokens == 1)
        #expect(sessions.cachedTokens("field")?.starts(with: model.tokenize("Thanks for the note")) == true)
    }

    @Test func aModelThatCantCutItsCacheStartsOver() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus, canRemove: false)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        _ = try sessions.complete(request(1, "Thanks for the no"), isCancelled: { false })
        let reply = try sessions.complete(request(2, "Thanks for the nox"), isCancelled: { false })
        #expect(reply.timings.reusedTokens == 0)
        #expect(reply.timings.decodedTokens == 17)
    }

    @Test func aTrailingSpaceIsTakenOffTheSuggestion() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let reply = try sessions.complete(request(1, "I will send the "), isCancelled: { false })
        #expect(reply.text == "draft by Thursday afternoon.")
        // The prompt was "I will send the", 15 tokens, not 16.
        #expect(reply.timings.promptTokens == 15)
    }

    @Test func theTokenLimitKeepsWholeWords() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        // 10 characters of " by Thursday" is " by Thurs": cut back to " by".
        let reply = try sessions.complete(request(1, "I will send the draft", maxTokens: 10), isCancelled: { false })
        #expect(reply.text == " by")
        #expect(reply.stopReason == .maxTokens)
        // 12 characters is exactly " by Thursday"; the peek sees a space next, so the word stays.
        let whole = try sessions.complete(request(2, "I will send the draft", session: "other", maxTokens: 12), isCancelled: { false })
        #expect(whole.text == " by Thursday")
    }

    @Test func aLineBreakStopsTheSuggestion() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let reply = try sessions.complete(request(1, "the draft by Thursday aftern", maxTokens: 30), isCancelled: { false })
        #expect(reply.text == "oon.")
        let next = try sessions.complete(request(2, "Thursday afternoon.", maxTokens: 30), isCancelled: { false })
        #expect(next.text == "")
        #expect(next.stopReason == .newline)
    }

    @Test func aPartialWordIsHealedNotTreatedAsWhole() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        // A word-ending letter is left out of the prompt and generated first, then taken off.
        let reply = try sessions.complete(request(1, "I will send the dra"), isCancelled: { false })
        #expect(reply.text == "ft by Thursday afternoon.")
        #expect(reply.timings.promptTokens == 18)
        #expect(sessions.cachedTokens("field")?.starts(with: model.tokenize("I will send the draft")) == true)
        // After a space, nothing is healed.
        let spaced = try sessions.complete(request(2, "I will send the draft ", session: "b"), isCancelled: { false })
        #expect(spaced.timings.promptTokens == 21)
        #expect(spaced.text == "by Thursday afternoon.")
    }

    @Test func anEmptyFieldGetsNothing() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus, addsBOS: true)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let reply = try sessions.complete(request(1, "  "), isCancelled: { false })
        #expect(reply.stopReason == .emptyPrompt)
        #expect(model.stats.contexts == 0)
    }

    @Test func aLongFieldIsWindowedToTheContext() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus, addsBOS: true, capacity: 64, batchSize: 16)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let long = String(repeating: "Thanks for the notes from yesterday. ", count: 5) + "I will se"
        let reply = try sessions.complete(request(1, long, maxTokens: 8), isCancelled: { false })
        #expect(reply.timings.promptTokens <= 64 - 8 - 2 + 1)
        #expect(sessions.cachedTokens("field")?.first == FakeLanguageModel.bos)
        #expect(reply.text.hasPrefix("nd"))
    }

    @Test func theLeastRecentlyUsedFieldIsDropped() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        _ = try sessions.complete(request(1, "Thanks", session: "a"), isCancelled: { false })
        _ = try sessions.complete(request(2, "Thanks", session: "b"), isCancelled: { false })
        _ = try sessions.complete(request(3, "Thanks f", session: "a"), isCancelled: { false })
        _ = try sessions.complete(request(4, "Thanks", session: "c"), isCancelled: { false })
        #expect(sessions.count == 2)
        #expect(sessions.cachedTokens("b") == nil)
        #expect(sessions.cachedTokens("a") != nil)
    }

    @Test func cancellingStopsBetweenTokensAndLeavesTheCacheConsistent() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        var checks = 0
        #expect(throws: CompletionSessions.Cancelled.self) {
            try sessions.complete(request(1, "Thanks for the no"), isCancelled: {
                checks += 1
                return checks > 3
            })
        }
        // The next request carries on from whatever was decoded.
        let reply = try sessions.complete(request(2, "Thanks for the not"), isCancelled: { false })
        #expect(reply.timings.reusedTokens == 16)
        #expect(reply.text == "es from yesterday.")
    }
}

@Suite struct CompletionServiceTests {
    static func service(_ model: @escaping @Sendable () -> FakeLanguageModel) -> CompletionService {
        CompletionService(loader: { _ in model() })
    }

    static func load(_ service: CompletionService, idle: Double? = nil) async throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "fake-\(UUID()).gguf")
        try Data("GGUF".utf8).write(to: path)
        let reply = await service.load(CompletionModelLoad(path: path.path, idleUnloadSeconds: idle))
        guard case .modelLoaded = reply else {
            Issue.record("load failed: \(reply)")
            return
        }
    }

    @Test func withoutAModelCompletionsSaySo() async {
        let service = Self.service { FakeLanguageModel(corpus: fakeCorpus) }
        let reply = await service.complete(request(1, "Hi"))
        #expect(reply == .failure(EngineFailure(.modelNotLoaded, "no completion model is loaded")))
    }

    @Test func aMissingFileIsABadRequest() async {
        let service = Self.service { FakeLanguageModel(corpus: fakeCorpus) }
        guard case .failure(let failure) = await service.load(CompletionModelLoad(path: "/nowhere/model.gguf")) else {
            Issue.record("expected a failure")
            return
        }
        #expect(failure.code == .badRequest)
    }

    @Test func loadingTheSameModelAgainCostsNothing() async throws {
        let stats = FakeLanguageModel.Stats()
        let loads = Mutex(0)
        let service = CompletionService(loader: { _ in
            loads.withLock { $0 += 1 }
            return FakeLanguageModel(corpus: fakeCorpus, stats: stats)
        })
        let path = FileManager.default.temporaryDirectory.appending(path: "fake-\(UUID()).gguf")
        try Data("GGUF".utf8).write(to: path)
        let settings = CompletionModelLoad(path: path.path)
        _ = await service.load(settings)
        guard case .modelLoaded(let again) = await service.load(settings) else {
            Issue.record("expected modelLoaded")
            return
        }
        #expect(again.alreadyLoaded)
        #expect(loads.withLock { $0 } == 1)
    }

    @Test func aNewerRequestCancelsTheOneRunning() async throws {
        let service = Self.service { FakeLanguageModel(corpus: fakeCorpus, decodeDelay: .milliseconds(15)) }
        try await Self.load(service)
        async let first = service.complete(request(10, "Thanks for the no", maxTokens: 20))
        try await Task.sleep(for: .milliseconds(40))
        let second = await service.complete(request(11, "Thanks for the not", maxTokens: 4))
        let firstReply = await first
        guard case .failure(let failure) = firstReply else {
            Issue.record("the older request should have been cancelled, got \(firstReply)")
            return
        }
        #expect(failure.code == .cancelled)
        guard case .completion(let reply) = second else {
            Issue.record("expected a completion, got \(second)")
            return
        }
        #expect(reply.requestID == 11)
    }

    @Test func anOlderRequestArrivingLateIsDropped() async throws {
        let service = Self.service { FakeLanguageModel(corpus: fakeCorpus) }
        try await Self.load(service)
        _ = await service.complete(request(5, "Thanks"))
        let late = await service.complete(request(4, "Thank"))
        #expect(late == .failure(EngineFailure(.cancelled, "request 4 was replaced by a newer one")))
    }

    @Test func cancelCompletionsStopsTheRunningOne() async throws {
        let service = Self.service { FakeLanguageModel(corpus: fakeCorpus, decodeDelay: .milliseconds(15)) }
        try await Self.load(service)
        async let running = service.complete(request(3, "Thanks for the no", maxTokens: 20))
        try await Task.sleep(for: .milliseconds(40))
        #expect(service.cancel(through: 3) == .done)
        guard case .failure(let failure) = await running else {
            Issue.record("expected cancellation")
            return
        }
        #expect(failure.code == .cancelled)
    }

    @Test func anIdleModelIsUnloaded() async throws {
        let service = Self.service { FakeLanguageModel(corpus: fakeCorpus) }
        try await Self.load(service, idle: 0.05)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await service.loadedModel() == nil)
        guard case .failure(let failure) = await service.complete(request(1, "Thanks")) else {
            Issue.record("expected modelNotLoaded")
            return
        }
        #expect(failure.code == .modelNotLoaded)
    }

    @Test func theClientReloadsAfterAnIdleUnload() async throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "fake-\(UUID()).gguf")
        try Data("GGUF".utf8).write(to: path)
        let transport = InProcessEngineTransport(completions: { Self.service { FakeLanguageModel(corpus: fakeCorpus) } })
        let client = CompletionClient(engine: EngineClient(transport: transport))
        try await client.load(CompletionModelLoad(path: path.path))
        try await client.engine.unloadModel()  // As an idle unload would.
        let reply = try await client.complete(session: "f", textBeforeCaret: "I will send the dr", maxTokens: 40)
        #expect(reply.text == "aft by Thursday afternoon.")
    }

    @Test func theRouterAnswersPingsWhileACompletionRuns() async throws {
        let service = Self.service { FakeLanguageModel(corpus: fakeCorpus, decodeDelay: .milliseconds(10)) }
        let router = EngineRouter(policy: .init(allowsTerminate: false), completions: service)
        try await Self.load(service)
        async let completion = router.handle(.complete(request(1, "Thanks for the no", maxTokens: 20)))
        try await Task.sleep(for: .milliseconds(20))
        let clock = ContinuousClock()
        let started = clock.now
        let pong = await router.handle(.ping(nonce: 3))
        #expect(started.duration(to: clock.now) < .milliseconds(50))
        #expect(pong == .pong(nonce: 3, pid: ProcessInfo.processInfo.processIdentifier))
        guard case .completion = await completion else {
            Issue.record("expected a completion")
            return
        }
    }
}

// MARK: - Review fixes (S2, M3.1, M3.2 code review)

@Suite struct CompletionReviewFixTests {
    @Test func aContextTooSmallForAnyPromptAnswersContextFull() throws {
        // 20 tokens, 8 for the suggestion: 10 left, under the minimum. It used to decode past n_ctx.
        let model = FakeLanguageModel(corpus: fakeCorpus, capacity: 20, batchSize: 16)
        let sessions = CompletionSessions(model: model, maxSessions: 1)
        let reply = try sessions.complete(request(1, "Thanks for the notes from yesterday. I will se", maxTokens: 8), isCancelled: { false })
        #expect(reply.stopReason == .contextFull)
        #expect(reply.text.isEmpty)
    }

    @Test func aZeroOrTinyContextIsRefusedAtLoad() async throws {
        let service = CompletionServiceTests.service { FakeLanguageModel(corpus: fakeCorpus) }
        let path = FileManager.default.temporaryDirectory.appending(path: "fake-\(UUID()).gguf")
        try Data("GGUF".utf8).write(to: path)
        for tokens in [0, 64, 1_000_000] {
            guard case .failure(let failure) = await service.load(CompletionModelLoad(path: path.path, contextTokens: tokens)) else {
                Issue.record("\(tokens) tokens should be refused")
                continue
            }
            #expect(failure.code == .badRequest)
        }
    }

    @Test func llamaContextSizeIsClampedToTheTrainedContext() {
        #expect(LlamaModel.contextTokens(0, trained: 8192) == 128)
        #expect(LlamaModel.contextTokens(1024, trained: 8192) == 1024)
        #expect(LlamaModel.contextTokens(16_384, trained: 8192) == 8192)
        #expect(LlamaModel.contextTokens(4096, trained: 0) == 4096)
    }

    @Test func anotherClientsRequestsNeverLookStale() async throws {
        let service = CompletionServiceTests.service { FakeLanguageModel(corpus: fakeCorpus) }
        try await CompletionServiceTests.load(service)
        let app: UInt64 = 0x9000_0000 << 32
        let bench: UInt64 = 0x1000_0000 << 32
        _ = await service.complete(request(app + 50, "Thanks"))
        _ = service.cancel(through: app + 50)
        // A lower scope (another client, or an app restarted with a smaller random scope) still runs.
        guard case .completion = await service.complete(request(bench + 1, "Thanks for")) else {
            Issue.record("another client's request was treated as stale")
            return
        }
        // Within one scope, older ids are still dropped.
        guard case .failure(let failure) = await service.complete(request(app + 10, "Thank")) else {
            Issue.record("an older request in the same scope should be dropped")
            return
        }
        #expect(failure.code == .cancelled)
    }
}


// MARK: - Personalization (M3.4)

@Suite struct CompletionPersonalizationTests {
    let preamble = "Notes about the writer:\nSam writes short, friendly emails.\n\n"

    @Test func thePreambleLeadsAndStaysCachedAsYouType() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus, addsBOS: true)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let head = model.tokenize(preamble)
        let first = try sessions.complete(
            CompletionRequest(requestID: 1, sessionID: "f", textBeforeCaret: "I will send", maxTokens: 4, preamble: preamble), isCancelled: { false })
        #expect(sessions.cachedTokens("f")?.starts(with: head) == true)
        #expect(first.timings.promptTokens == head.count + "I will send".count - 1)  // "d" is healed.
        // The next keystroke keeps the preamble and the field's shared start: one token decoded again.
        let next = try sessions.complete(
            CompletionRequest(requestID: 2, sessionID: "f", textBeforeCaret: "I will send x", maxTokens: 4, preamble: preamble), isCancelled: { false })
        #expect(next.timings.reusedTokens >= head.count + "I will send".count - 1)
        #expect(Double(next.timings.reusedTokens) / Double(next.timings.promptTokens) > 0.9)
    }

    @Test func aLongFieldIsWindowedButThePreambleStays() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus, addsBOS: true, capacity: 256)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let long = String(repeating: "Thanks for the notes from yesterday. ", count: 20) + "I will send"
        _ = try sessions.complete(
            CompletionRequest(requestID: 1, sessionID: "f", textBeforeCaret: long, maxTokens: 4, preamble: preamble), isCancelled: { false })
        let cached = try #require(sessions.cachedTokens("f"))
        #expect(cached.starts(with: model.tokenize(preamble)))
        #expect(cached.count <= 256)
    }

    @Test func aChangedPreambleIsntConsumedInto() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        _ = try sessions.complete(request(1, "I will send the dr"), isCancelled: { false })
        let changed = try sessions.complete(
            CompletionRequest(requestID: 2, sessionID: "field", textBeforeCaret: "I will send the dra", preamble: "Notes: hi"), isCancelled: { false })
        #expect(changed.stopReason != .consumed)
    }

    @Test func noBiasNeverTouchesTheBiasedSampler() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let reply = try sessions.complete(request(1, "I will send the "), isCancelled: { false })
        #expect(reply.text == "draft by Thursday afternoon.")
        // After a typed space the first token is healed (never a line break), so no step needs the
        // line-break ban, and with no bias nothing goes through the biased sampler.
        #expect(model.biasSteps.withLock { $0 }.isEmpty)
    }

    @Test func theFirstTokenTakesTheFirstNudgesAndLaterOnesFollowTheLastWord() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        // One token per character: " r" nudges the first token to " ", then "r" after... the fake
        // takes any bias of 1 or more, so the first step goes to "q" outright.
        let bias = [CompletionBias(after: nil, text: "q", logit: 1.5)]
        let reply = try sessions.complete(
            CompletionRequest(requestID: 1, sessionID: "f", textBeforeCaret: "I will send the ", maxTokens: 3, bias: bias), isCancelled: { false })
        let steps = model.biasSteps.withLock { $0 }
        // The typed space is healed at the first step, which takes the first nudges (no line-break ban there).
        #expect(steps.first == [Int32(Character("q").unicodeScalars.first!.value): 1.5])
        #expect(reply.text.isEmpty || !reply.text.hasPrefix("draft"))
        // A small nudge doesn't change the pick.
        let gentle = FakeLanguageModel(corpus: fakeCorpus)
        let calm = try CompletionSessions(model: gentle, maxSessions: 1).complete(
            CompletionRequest(requestID: 1, sessionID: "f", textBeforeCaret: "I will send the ", maxTokens: 40,
                              bias: [CompletionBias(after: nil, text: "q", logit: 0.5)]), isCancelled: { false })
        #expect(calm.text == "draft by Thursday afternoon.")
    }

    @Test func biasIsClampedAndBoundedByTheEngine() {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 1)
        var entries = [CompletionBias(after: nil, text: "a", logit: 50), CompletionBias(after: "the", text: "b", logit: 1)]
        entries += (0..<200).map { CompletionBias(after: "w\($0)", text: "c", logit: 1) }
        let resolved = sessions.resolve(entries)
        #expect(resolved.first.values.allSatisfy { $0 <= CompletionBias.engineLimit })
        #expect(resolved.after.count <= CompletionBias.engineMaxEntries)
        #expect(resolved.after["the"] != nil)
        #expect(CompletionSessions.ResolvedBias.lastWord(" by the") == "the")
        // Review fix: split as the counts split it, so a hyphenated word is one head on both sides.
        #expect(CompletionSessions.ResolvedBias.lastWord(" the follow-up") == "follow-up")
        #expect(CompletionSessions.ResolvedBias.lastWord(" the follow-up") == WordCounts.lastWord(" the follow-up"))
        #expect(CompletionSessions.ResolvedBias.lastWord("Done. ") == nil)
    }
}

@Suite struct ConfidenceGateTests {
    private func gated(_ text: String, _ probabilities: [Character: Double], chat: [Int32]? = nil) throws -> CompletionReply {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        model.probabilities = probabilities
        model.chat = chat
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        var request = CompletionRequest(requestID: 1, sessionID: "field", textBeforeCaret: text, maxTokens: 40)
        request.stop = CompletionStopRules(minFirstProbability: 0.2, minProbability: 0.05)
        return try sessions.complete(request, isCancelled: { false })
    }

    @Test func anUnsureFirstTokenSaysNothing() throws {
        // "the" heals its "e"; the space after it is the first free token, and it's unsure.
        let reply = try gated("Thanks for the", [" ": 0.1])
        #expect(reply.text.isEmpty && reply.stopReason == .lowConfidence)
        #expect(reply.timings.firstProbability == 0.1)
    }

    @Test func aSureFirstTokenGoesOn() throws {
        let reply = try gated("Thanks for the ", [:])
        #expect(reply.text == "notes from yesterday.")
        #expect(reply.timings.firstProbability == 0.9)
    }

    @Test func theHealedTokenIsntGated() throws {
        // "no": its last token "o" is healed, so the first gate (0.2) never sees it; "t" is the first
        // free token. (0.1 passes the later gate, 0.05, where "from" has an "o" too.)
        let reply = try gated("Thanks for the no", ["o": 0.1])
        #expect(reply.text == "tes from yesterday.")
        let unsure = try gated("Thanks for the no", ["t": 0.1])
        #expect(unsure.text.isEmpty && unsure.stopReason == .lowConfidence)
    }

    @Test func aLaterUnsureTokenEndsAtTheLastWholeWord() throws {
        // "y" of "yesterday" is unsure: the suggestion stops after "from".
        let reply = try gated("Thanks for the ", ["y": 0.01])
        #expect(reply.text == "notes from" && reply.stopReason == .lowConfidence)
    }

    @Test func anInstructModelsChatPrefixLeadsAndStaysCached() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        model.chat = [7, 8, 9]
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let first = try sessions.complete(request(1, "Thanks for the n"), isCancelled: { false })
        #expect(first.timings.promptTokens == 3 + 15)
        let second = try sessions.complete(request(2, "Thanks for the ze"), isCancelled: { false })
        // The prefix and the shared text are reused.
        #expect(second.timings.reusedTokens >= 3 + 15)
    }
}

@Suite struct AlternativesTests {
    @Test func theTokensNearlyChosenComeBackAsAlternatives() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        // Where the model writes "f" of "from", it nearly wrote "w".
        model.runnerUp = ["f": "w"]
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let reply = try sessions.complete(request(1, "Thanks for the "), isCancelled: { false })
        #expect(reply.text == "notes from yesterday.")
        #expect(reply.alternatives.contains("notes w"))
    }
}

@Suite struct LineBreakTests {
    @Test func aSuggestionNeverStartsWithALineBreak() throws {
        // After "afternoon." the corpus breaks the line; its runner-up there is a space.
        let model = FakeLanguageModel(corpus: fakeCorpus)
        model.runnerUp = ["\n": " "]
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let reply = try sessions.complete(request(1, "I will send the draft by Thursday afternoon."), isCancelled: { false })
        #expect(reply.stopReason != .newline || !reply.text.isEmpty)
        #expect(reply.text.first != "\n")
        // A line break later in the suggestion still ends it there.
        let later = try sessions.complete(request(2, "I will send the draft by Thursday after"), isCancelled: { false })
        #expect(later.text == "noon.")
    }
}

@Suite struct TrailingSpaceTests {
    @Test func afterATypedSpaceTheReplyIsntThrownAwayForStartingWithPunctuation() throws {
        // After "yesterday" the corpus goes on with ".": with a space typed, the first token must
        // start with a space instead, and something is suggested.
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let reply = try sessions.complete(request(1, "Thanks for the notes from yesterday "), isCancelled: { false })
        #expect(!reply.text.isEmpty)
        #expect(reply.text.first.map { !$0.isWhitespace && $0 != "." } ?? false)
    }
}

@Suite struct ReviewFixTests {
    @Test func aWarmUpsOneTokenIsntTheNextSuggestion() throws {
        let sessions = CompletionSessions(model: FakeLanguageModel(corpus: fakeCorpus), maxSessions: 2)
        _ = try sessions.complete(request(1, "Thanks for the no", maxTokens: 1), isCancelled: { false })
        let real = try sessions.complete(request(2, "Thanks for the no"), isCancelled: { false })
        #expect(real.stopReason != .consumed)
        #expect(real.text == "tes from yesterday.")
    }

    @Test func atAnOpenStartAfterASpaceAWeakFirstWordSaysNothing() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        model.probabilities = [" ": 0.1]
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        var gated = CompletionRequest(requestID: 1, sessionID: "f", textBeforeCaret: "Thanks for the ", maxTokens: 40)
        gated.stop = CompletionStopRules(minFirstProbability: 0.2, minProbability: 0.05)
        let reply = try sessions.complete(gated, isCancelled: { false })
        #expect(reply.text.isEmpty && reply.stopReason == .lowConfidence)
        #expect(reply.timings.firstProbability == 0.1)
    }

    @Test func aLongPreambleLosesItsStartNotItsEnd() throws {
        let model = FakeLanguageModel(corpus: fakeCorpus)
        let sessions = CompletionSessions(model: model, maxSessions: 2)
        let preamble = String(repeating: "old line of the chat\n", count: 20) + "Priya: the newest message\n\nMy reply:\n\n"
        var asked = CompletionRequest(requestID: 1, sessionID: "f", textBeforeCaret: "Thanks for the no", maxTokens: 40)
        asked.preamble = preamble
        _ = try sessions.complete(asked, isCancelled: { false })
        let cached = sessions.cachedTokens("f") ?? []
        let text = String(String.UnicodeScalarView(cached.compactMap { Unicode.Scalar(UInt32($0)) }))
        #expect(text.contains("Priya: the newest message\n\nMy reply:\n\nThanks for the"))
        #expect(!text.hasPrefix(String(preamble.prefix(40))))
    }
}

