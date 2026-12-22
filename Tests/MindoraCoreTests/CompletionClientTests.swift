import Foundation
import Synchronization
import Testing
@testable import MindoraCore

@Suite struct CompletionClientTests {
    static func reply(_ request: CompletionRequest, _ text: String, reason: CompletionStopReason = .maxTokens,
                      prompt: Int = 10, reused: Int = 9) -> EngineReply {
        .completion(CompletionReply(
            requestID: request.requestID, sessionID: request.sessionID, text: text, stopReason: reason,
            timings: CompletionTimings(promptTokens: prompt, reusedTokens: reused, decodedTokens: prompt - reused)))
    }

    static let modelInfo = CompletionModelInfo(
        path: "/m.gguf", description: "fake", sizeBytes: 1, parameters: 1, trainedContextTokens: 1, contextTokens: 1024,
        gpuOffload: false, recurrent: false, loadMilliseconds: 1, alreadyLoaded: false)

    @Test func requestIDsRiseWithEveryCompletion() async throws {
        let seen = Mutex<[UInt64]>([])
        let client = CompletionClient(engine: EngineClient(transport: ScriptedTransport { request in
            guard case .complete(let completion) = request else { return .done }
            seen.withLock { $0.append(completion.requestID) }
            return Self.reply(completion, " x")
        }), firstRequestID: 100)
        _ = try await client.complete(session: "f", textBeforeCaret: "a")
        _ = try await client.complete(session: "f", textBeforeCaret: "ab")
        #expect(seen.withLock { $0 } == [100, 101])
    }

    @Test func aMissingModelIsLoadedAgainAndTheRequestRetried() async throws {
        let loaded = Mutex(false)
        let loads = Mutex(0)
        let client = CompletionClient(engine: EngineClient(transport: ScriptedTransport { request in
            switch request {
            case .loadModel:
                loads.withLock { $0 += 1 }
                loaded.withLock { $0 = true }
                return .modelLoaded(Self.modelInfo)
            case .complete(let completion):
                return loaded.withLock { $0 }
                    ? Self.reply(completion, " world") : .failure(EngineFailure(.modelNotLoaded, "idle unload"))
            default:
                return .done
            }
        }))
        try await client.load(CompletionModelLoad(path: "/m.gguf"))
        loaded.withLock { $0 = false }  // As if the helper restarted or unloaded it.
        let reply = try await client.complete(session: "f", textBeforeCaret: "Hello")
        #expect(reply.text == " world")
        #expect(loads.withLock { $0 } == 2)
    }

    @Test func withoutAModelToReloadTheFailureComesThrough() async {
        let client = CompletionClient(engine: EngineClient(transport: ScriptedTransport { _ in
            .failure(EngineFailure(.modelNotLoaded, "none"))
        }))
        await #expect(throws: EngineClientError.engine(EngineFailure(.modelNotLoaded, "none"))) {
            try await client.complete(session: "f", textBeforeCaret: "Hello")
        }
    }

    @Test func aReplacedRequestThrowsCancellation() async {
        let client = CompletionClient(engine: EngineClient(transport: ScriptedTransport { _ in
            .failure(EngineFailure(.cancelled, "newer"))
        }))
        await #expect(throws: CancellationError.self) {
            try await client.complete(session: "f", textBeforeCaret: "Hello")
        }
    }

    @Test func cancelAllCoversEveryRequestSent() async throws {
        let cancelled = Mutex<UInt64?>(nil)
        let client = CompletionClient(engine: EngineClient(transport: ScriptedTransport { request in
            switch request {
            case .complete(let completion): return Self.reply(completion, " x")
            case .cancelCompletions(let through):
                cancelled.withLock { $0 = through }
                return .done
            default: return .done
            }
        }), firstRequestID: 7)
        _ = try await client.complete(session: "f", textBeforeCaret: "a")
        _ = try await client.complete(session: "f", textBeforeCaret: "ab")
        await client.cancelAll()
        #expect(cancelled.withLock { $0 } == 8)
    }
}

@Suite struct CompletionBenchTests {
    @Test func percentilesAreNearestRank() {
        let values = (1...100).map(Double.init)
        #expect(CompletionBench.Report.percentile(50, values) == 50)
        #expect(CompletionBench.Report.percentile(95, values) == 95)
        #expect(CompletionBench.Report.percentile(99, values) == 99)
        #expect(CompletionBench.Report.percentile(50, [7]) == 7)
        #expect(CompletionBench.Report.percentile(50, []) == nil)
    }

    @Test func theBenchTypesEveryCharacterAndSumsReuse() async throws {
        let typed = Mutex<[String]>([])
        let ended = Mutex<[String]>([])
        let client = CompletionClient(engine: EngineClient(transport: ScriptedTransport { request in
            switch request {
            case .complete(let completion):
                typed.withLock { $0.append(completion.textBeforeCaret) }
                // Every other keystroke comes from the last suggestion.
                return completion.textBeforeCaret.count.isMultiple(of: 2)
                    ? CompletionClientTests.reply(completion, "rest", reason: .consumed, prompt: 0, reused: 0)
                    : CompletionClientTests.reply(completion, " next", prompt: 10, reused: 8)
            case .endSession(let id):
                ended.withLock { $0.append(id) }
                return .done
            default:
                return .done
            }
        }))
        let bench = CompletionBench(client: client, text: "Hi there", runs: 2, maxTokens: 8)
        let report = try await bench.run()
        #expect(report.samples.count == 16)
        #expect(typed.withLock { Array($0.prefix(3)) } == ["H", "Hi", "Hi "])
        #expect(report.consumedSamples.count == 8)
        #expect(report.modelSamples.count == 8)
        #expect(report.firstSamples.count == 2)
        #expect(abs(report.reuseRatio - 0.8) < 1e-9)
        #expect(ended.withLock { $0.count } == 2)
        #expect(report.summary.contains("every keystroke"))
        #expect(report.summary.contains("80.0% of prompt tokens"))
    }
}

/// Review fixes (M3.1 code review): unload during a reload, and request ids scoped per client.
@Suite struct CompletionClientReviewFixTests {
    /// Holds `loadModel` until `release()`, and counts what arrives.
    actor SlowLoadEngine: EngineTransport {
        private(set) var unloads = 0
        private(set) var loads = 0
        private(set) var loaded = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var hold = true

        func holdNext() { hold = true }

        func release() {
            hold = false
            waiting.forEach { $0.resume() }
            waiting = []
        }

        func send(_ request: EngineRequest, timeout: Duration) async throws -> EngineReply {
            switch request {
            case .loadModel:
                loads += 1
                if hold { await withCheckedContinuation { waiting.append($0) } }
                loaded = true
                return .modelLoaded(CompletionClientTests.modelInfo)
            case .unloadModel:
                unloads += 1
                loaded = false
                return .done
            case .complete(let completion):
                return loaded ? CompletionClientTests.reply(completion, " x") : .failure(EngineFailure(.modelNotLoaded, "none"))
            default:
                return .done
            }
        }
    }

    @Test func unloadDuringAReloadIsNotUndone() async throws {
        let engine = SlowLoadEngine()
        await engine.release()
        let client = CompletionClient(engine: EngineClient(transport: engine))
        try await client.load(CompletionModelLoad(path: "/m.gguf"))
        // The helper forgets the model (an idle unload), and the next load will stall.
        _ = try await engine.send(.unloadModel, timeout: .seconds(1))
        await engine.holdNext()
        let completion = Task { try await client.complete(session: "f", textBeforeCaret: "Hello") }
        while await engine.loads < 2 { try await Task.sleep(for: .milliseconds(5)) }
        // Unload while the completion's reload waits; then let the reload finish.
        try await client.unload()
        await engine.release()
        await #expect(throws: CancellationError.self) { try await completion.value }
        #expect(await client.loadedModel == nil)
        #expect(await engine.loaded == false)
    }

    @Test func requestIDsAreScopedPerClientAndNotFromTheClock() async throws {
        let seen = Mutex<[UInt64]>([])
        let transport = ScriptedTransport { request in
            guard case .complete(let completion) = request else { return .done }
            seen.withLock { $0.append(completion.requestID) }
            return CompletionClientTests.reply(completion, " x")
        }
        let first = CompletionClient(engine: EngineClient(transport: transport))
        let second = CompletionClient(engine: EngineClient(transport: transport))
        _ = try await first.complete(session: "f", textBeforeCaret: "a")
        _ = try await second.complete(session: "f", textBeforeCaret: "a")
        _ = try await first.complete(session: "f", textBeforeCaret: "ab")
        let ids = seen.withLock { $0 }
        #expect(ids[0] & 0xFFFF_FFFF == 1)
        #expect(ids[2] == ids[0] + 1)
        #expect(CompletionRequest.scope(of: ids[0]) != 0)
        #expect(CompletionRequest.scope(of: ids[0]) != CompletionRequest.scope(of: ids[1]))
    }
}

