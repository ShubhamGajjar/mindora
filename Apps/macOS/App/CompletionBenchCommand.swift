import Foundation
import MindoraCore

/// `Mindora --complete-bench <model.gguf> [--runs N] [--max-tokens N] [--text <file>] [--context <file>] [--ctx N] [--snapshots N] [--cpu]`:
/// the M3.1 latency harness. Loads the model in the engine helper (the real XPC service, where autocomplete
/// will run), types a paragraph one character at a time asking for a completion after every keystroke, and
/// prints p50/p95/p99 latency, measured here so the round trip counts, and how much of the KV cache was reused.
/// `--context` puts a file's text in the field first, untimed, as when writing at the end of a long document.
/// `--instructions "…"` sends custom instructions as the preamble on every request (M3.4), and
/// `--word-choice 0…1` adds word-choice nudges learned from the typed paragraph itself, so the KV
/// reuse ratio can be checked with both on.
/// `CompletionBench` in MindoraCore does the typing and the sums.
enum CompletionBenchCommand {
    static func run(_ arguments: [String]) -> Never {
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        }
        guard let path = value("--complete-bench"), !path.hasPrefix("--") else {
            print(
                "Usage: Mindora --complete-bench <model.gguf> [--runs N] [--max-tokens N] [--text <file>] [--context <file>] "
                    + "[--ctx N] [--snapshots N] [--cpu] [--instructions \"…\"] [--word-choice 0…1]")
            exit(2)
        }
        let runs = value("--runs").flatMap(Int.init) ?? 3
        let maxTokens = value("--max-tokens").flatMap(Int.init) ?? 12
        var text = CompletionBench.paragraph
        if let file = value("--text") {
            guard let contents = try? String(contentsOfFile: file, encoding: .utf8) else {
                print("Can't read \(file)")
                exit(2)
            }
            text = contents
        }
        var leading = ""
        if let file = value("--context") {
            guard let contents = try? String(contentsOfFile: file, encoding: .utf8) else {
                print("Can't read \(file)")
                exit(2)
            }
            leading = contents.hasSuffix("\n") ? contents : contents + "\n\n"
        }
        let preamble = value("--instructions").flatMap { WriterPreamble.text(instructions: $0, appName: "Mail") }
        let strength = value("--word-choice").flatMap(Double.init) ?? 0
        var counts = WordCounts()
        counts.add(String(repeating: text + "\n", count: 3))
        let learned = counts
        let load = CompletionModelLoad(
            path: (path as NSString).expandingTildeInPath,
            contextTokens: value("--ctx").flatMap(Int.init) ?? 1024,
            gpuLayers: arguments.contains("--cpu") ? 0 : -1,
            idleUnloadSeconds: nil,
            rollbackSnapshots: value("--snapshots").flatMap(Int.init) ?? 0)

        Task {
            do {
                let engine = MindoraApp.engineClient()
                let helper = try await engine.info()
                let client = CompletionClient(engine: engine)
                let info = try await client.load(load)
                print(
                    "Model: \(info.description) · \(String(format: "%.2f", Double(info.sizeBytes) / 1e9)) GB · "
                        + "\(String(format: "%.2f", Double(info.parameters) / 1e9))B parameters"
                        + (info.recurrent ? " · hybrid/recurrent" + (load.rollbackSnapshots > 0 ? " (\(load.rollbackSnapshots) snapshots)" : " (no snapshots)") : "")
                        + " · \(info.gpuOffload ? "Metal" : "CPU") · loaded in \(String(format: "%.0f", info.loadMilliseconds)) ms")
                print(
                    "Engine helper pid \(helper.pid) (\(helper.backends.joined(separator: ", "))) · \(runs) run(s) × \(text.count) keystrokes · "
                        + "up to \(maxTokens) tokens · \(info.contextTokens)-token context")
                if !leading.isEmpty {
                    print("Field starts with \(leading.count) characters of context (--context)")
                }
                if let preamble { print("Preamble: \(preamble.count) characters of custom instructions (--instructions)") }
                // `--samples <file>`: each line a prompt ("\\n" for a line break), answered with autocomplete's
                // own stop rules and confidence gate (R5a); prints the suggestion, why it stopped and p.
                // `--conversation <file>`: that text as the conversation above the field (R5b), as in a chat app.
                let conversation = value("--conversation").flatMap { try? String(contentsOfFile: ($0 as NSString).expandingTildeInPath, encoding: .utf8) }
                let samplePreamble = conversation.map { WriterPreamble.text(instructions: "", appName: "Slack", conversation: $0) } ?? preamble
                // `--eval <file.jsonl>`: R5's offline eval. Each case through autocomplete's own stop rules,
                // gate, trimming and conversation preamble; scored on first word, overlap and empty rate.
                if let file = value("--eval") {
                    guard let text = try? String(contentsOfFile: (file as NSString).expandingTildeInPath, encoding: .utf8),
                        let cases = try? AutocompleteEval.cases(jsonLines: text)
                    else {
                        print("Can't read \(file)")
                        exit(1)
                    }
                    var scores: [(kind: String, score: AutocompleteEval.Score)] = []
                    var times: [Double] = []
                    let length = CompletionLength.medium
                    for (index, item) in cases.enumerated() {
                        let started = ContinuousClock.now
                        let reply = try await client.complete(
                            session: "eval-\(index)", textBeforeCaret: item.before, textAfterCaret: nil, maxTokens: length.maxTokens,
                            stop: AutocompleteController.stopRules(length, before: item.before),
                            preamble: WriterPreamble.text(instructions: "", appName: item.conversation == nil ? nil : "Slack", conversation: item.conversation),
                            bias: [])
                        times.append(Double((ContinuousClock.now - started).components.attoseconds) / 1e15 + Double((ContinuousClock.now - started).components.seconds) * 1000)
                        let shown = length.trim(reply.text, midWord: SuggestionText.endsMidWord(item.before))
                        let score = AutocompleteEval.score(shown, for: item)
                        scores.append((item.kind, score))
                        let mark = score.firstWord ? "✓" : score.empty ? "∅" : "✗"
                        print("\(mark) [\(item.kind)] \(item.before.suffix(40).debugDescription) → \(shown.debugDescription)")
                    }
                    print("\nAll  " + AutocompleteEval.Summary(scores.map(\.score)).line)
                    for kind in Array(Set(scores.map(\.kind))).sorted() {
                        print(String(kind.padding(toLength: 13, withPad: " ", startingAt: 0)) + AutocompleteEval.Summary(scores.filter { $0.kind == kind }.map(\.score)).line)
                    }
                    let sorted = times.sorted()
                    print(String(format: "latency p50 %.0f ms · p90 %.0f ms (a fresh cache each case)", sorted[sorted.count / 2], sorted[Int(Double(sorted.count - 1) * 0.9)]))
                    try? await client.unload()
                    exit(0)
                }
                if let file = value("--samples") {
                    guard let lines = try? String(contentsOfFile: (file as NSString).expandingTildeInPath, encoding: .utf8) else {
                        print("Can't read \(file)")
                        exit(1)
                    }
                    for (index, line) in lines.split(separator: "\n").enumerated() {
                        let prompt = line.replacingOccurrences(of: "\\n", with: "\n")
                        let reply = try await client.complete(
                            session: "sample-\(index)", textBeforeCaret: prompt, textAfterCaret: nil, maxTokens: CompletionLength.medium.maxTokens,
                            stop: AutocompleteController.stopRules(.medium, before: prompt), preamble: samplePreamble, bias: [])
                        let p = reply.timings.firstProbability.map { String(format: "%.2f", $0) } ?? "-"
                        print("\(prompt.debugDescription) → \(reply.text.debugDescription)  [\(reply.stopReason.rawValue), p \(p), \(Int(reply.timings.totalMilliseconds)) ms]")
                        if !reply.alternatives.isEmpty {
                            print("    alternatives: " + reply.alternatives.prefix(8).map(\.debugDescription).joined(separator: " · "))
                        }
                    }
                    try? await client.unload()
                    exit(0)
                }
                if strength > 0 { print("Word choice: \(WordChoice.label(strength)) (--word-choice)") }
                let bench = CompletionBench(
                    client: client, text: text, leadingText: leading, runs: runs, maxTokens: maxTokens, preamble: preamble,
                    bias: { WordChoice.bias(before: $0, counts: learned, strength: strength) })
                let report = try await bench.run { done, total in
                    if done % 100 == 0 || done == total {
                        FileHandle.standardError.write(Data("\r  \(done)/\(total) keystrokes".utf8))
                    }
                }
                FileHandle.standardError.write(Data("\n".utf8))
                print(report.summary)
                if let footprint = try? await engine.info().memoryFootprintBytes {
                    print(String(format: "  helper memory     %.2f GB", Double(footprint) / 1e9))
                }
                try? await client.unload()
                exit(0)
            } catch {
                print("Failed: \(error)")
                exit(1)
            }
        }
        dispatchMain()
    }
}
