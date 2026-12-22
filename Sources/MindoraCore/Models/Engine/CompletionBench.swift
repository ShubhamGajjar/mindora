import Foundation

/// The M3.1 latency harness: types a paragraph one character at a time, asking for a completion after
/// every keystroke and waiting for each reply, and measures the time each takes on the caller's side
/// (the XPC round trip included). `Mindora --complete-bench <gguf>` runs it against the real helper.
public struct CompletionBench: Sendable {
    public var client: CompletionClient
    public var text: String
    /// Text already in the field before the typed paragraph, such as the rest of a long document.
    public var leadingText: String
    public var runs: Int
    public var maxTokens: Int
    public var stop: CompletionStopRules
    /// M3.4: custom instructions' preamble on every request (nil for none).
    public var preamble: String?
    /// M3.4: word-choice nudges for each keystroke's text (none by default).
    public var bias: @Sendable (String) -> [CompletionBias]

    public init(
        client: CompletionClient, text: String = CompletionBench.paragraph, leadingText: String = "", runs: Int = 3,
        maxTokens: Int = 12, stop: CompletionStopRules = .phrase, preamble: String? = nil,
        bias: @escaping @Sendable (String) -> [CompletionBias] = { _ in [] }
    ) {
        self.preamble = preamble
        self.bias = bias
        self.client = client
        self.text = text
        self.leadingText = leadingText
        self.runs = runs
        self.maxTokens = maxTokens
        self.stop = stop
    }

    /// One keystroke's completion.
    public struct Sample: Sendable, Equatable {
        public var run: Int
        /// Characters typed so far.
        public var typed: Int
        /// Measured by the caller, round trip included.
        public var milliseconds: Double
        public var reply: CompletionReply

        public init(run: Int, typed: Int, milliseconds: Double, reply: CompletionReply) {
            self.run = run
            self.typed = typed
            self.milliseconds = milliseconds
            self.reply = reply
        }
    }

    /// Types the text `runs` times, each run in a new field. `progress` gets (keystrokes done, total).
    public func run(progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> Report {
        let characters = Array(text)
        let total = runs * characters.count
        var samples: [Sample] = []
        samples.reserveCapacity(total)
        let clock = ContinuousClock()
        for run in 1...max(1, runs) {
            let session = "bench-\(run)-\(UUID().uuidString.prefix(8))"
            var typed = leadingText
            for (index, character) in characters.enumerated() {
                typed.append(character)
                let started = clock.now
                let reply = try await client.complete(
                    session: session, textBeforeCaret: typed, maxTokens: maxTokens, stop: stop, preamble: preamble, bias: bias(typed))
                let elapsed = started.duration(to: clock.now)
                samples.append(Sample(run: run, typed: index + 1, milliseconds: elapsed.inMilliseconds, reply: reply))
                progress?(samples.count, total)
            }
            try? await client.endSession(session)
        }
        return Report(samples: samples, text: text)
    }

    /// What a bench measured.
    public struct Report: Sendable {
        public var samples: [Sample]
        public var text: String

        public init(samples: [Sample], text: String) {
            self.samples = samples
            self.text = text
        }

        /// Keystrokes the model answered (not served from the last suggestion).
        public var modelSamples: [Sample] { samples.filter { $0.reply.stopReason != .consumed } }
        public var consumedSamples: [Sample] { samples.filter { $0.reply.stopReason == .consumed } }
        /// The first keystroke of each run: a new field, so a new context and a cold prompt.
        public var firstSamples: [Sample] { samples.filter { $0.typed == 1 } }

        /// Share of prompt tokens kept from the KV cache, over the keystrokes the model answered.
        public var reuseRatio: Double {
            let model = modelSamples
            let prompt = model.reduce(0) { $0 + $1.reply.timings.promptTokens }
            let reused = model.reduce(0) { $0 + $1.reply.timings.reusedTokens }
            return prompt == 0 ? 0 : Double(reused) / Double(prompt)
        }

        /// Nearest-rank percentile (p in 0...100) of the caller-side latencies of `samples`.
        public static func percentile(_ p: Double, of samples: [Sample]) -> Double? {
            percentile(p, samples.map(\.milliseconds))
        }

        public static func percentile(_ p: Double, _ values: [Double]) -> Double? {
            guard !values.isEmpty else { return nil }
            let sorted = values.sorted()
            let rank = Int((p / 100 * Double(sorted.count)).rounded(.up))
            return sorted[min(max(rank, 1), sorted.count) - 1]
        }

        /// A few suggestions from the last run, at word breaks, to eyeball their quality.
        public func examples(limit: Int = 6) -> [(typed: String, suggestion: String)] {
            guard let lastRun = samples.last?.run else { return [] }
            let characters = Array(text)
            let candidates = samples.filter {
                $0.run == lastRun && $0.typed < characters.count && characters[$0.typed - 1] == " " && !$0.reply.text.isEmpty
            }
            guard !candidates.isEmpty else { return [] }
            let stride = max(1, candidates.count / limit)
            return candidates.enumerated().filter { $0.offset % stride == 0 }.prefix(limit).map { _, sample in
                let typed = String(characters[..<sample.typed]).suffix(40)
                return (String(typed), sample.reply.text)
            }
        }

        /// The summary `--complete-bench` prints.
        public var summary: String {
            func line(_ label: String, _ group: [Sample]) -> String {
                guard let p50 = Self.percentile(50, of: group), let p95 = Self.percentile(95, of: group),
                      let p99 = Self.percentile(99, of: group) else {
                    return "  \(label.padding(toLength: 18, withPad: " ", startingAt: 0))none"
                }
                let share = samples.isEmpty ? 0 : Double(group.count) / Double(samples.count) * 100
                return "  \(label.padding(toLength: 18, withPad: " ", startingAt: 0))"
                    + String(format: "p50 %6.1f ms · p95 %6.1f ms · p99 %6.1f ms  (n=%d, %.0f%%)", p50, p95, p99, group.count, share)
            }
            let model = modelSamples
            func mean(_ values: [Int]) -> Double { values.isEmpty ? 0 : Double(values.reduce(0, +)) / Double(values.count) }
            func p50(_ values: [Double]) -> Double { Self.percentile(50, values) ?? 0 }
            func p95(_ values: [Double]) -> Double { Self.percentile(95, values) ?? 0 }
            let prefill = model.map(\.reply.timings.prefillMilliseconds)
            let generate = model.map(\.reply.timings.generateMilliseconds)
            let engine = model.map(\.reply.timings.totalMilliseconds)
            var lines = [
                line("every keystroke", samples),
                line("model answered", model),
                line("from suggestion", consumedSamples),
                line("first keystroke", firstSamples),
                String(
                    format: "  KV reuse          %.1f%% of prompt tokens kept (prompt %.0f tokens on average, %.1f decoded, %.1f generated)",
                    reuseRatio * 100, mean(model.map(\.reply.timings.promptTokens)), mean(model.map(\.reply.timings.decodedTokens)),
                    mean(model.map(\.reply.timings.generatedTokens))),
                String(
                    format: "  in the engine     p50 %.1f ms (prefill %.1f, generate %.1f) · p95 %.1f ms (prefill %.1f, generate %.1f)",
                    p50(engine), p50(prefill), p50(generate), p95(engine), p95(prefill), p95(generate)),
            ]
            let examples = examples()
            if !examples.isEmpty {
                lines.append("  Suggestions from the last run:")
                for example in examples {
                    lines.append("    …\(example.typed)⟨\(example.suggestion)⟩")
                }
            }
            return lines.joined(separator: "\n")
        }
    }

    /// The default paragraph: an everyday email, about 600 characters, the kind of text autocomplete is for.
    public static let paragraph = """
        Hi Priya, thanks for sending the notes from yesterday's planning meeting. I went through the action \
        items this morning and most of them look good to me. I can take the onboarding checklist and the \
        pricing page review, and I'll have a first draft ready by Thursday afternoon. For the analytics \
        dashboard, I think we should wait until the data team confirms the new event names, otherwise we will \
        end up rebuilding the charts twice. Could you also check whether the customer interviews are still \
        scheduled for next week? Let me know if anything changes, and have a great weekend.
        """
}

extension Duration {
    /// The duration in milliseconds.
    public var inMilliseconds: Double {
        Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1e15
    }
}
