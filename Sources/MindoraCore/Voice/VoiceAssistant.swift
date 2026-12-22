import Foundation
import Logging
import Synchronization

// Phase 5 (M5.1): the voice assistant. You hold its hotkey and speak; what you said goes to a fast
// path for simple commands ("open Teams", "what time is it") or to the agent, told to answer in a
// few spoken sentences; the answer is spoken sentence by sentence and shown in the notch. Pressing
// the hotkey again while it speaks stops it (barge-in).

/// Speaks text (the platform's synthesizer; a fake in tests).
public protocol SpeechSynthesizing: Sendable {
    /// Speaks `text` in `language` ("en", "hi", or nil to tell from the text) and returns when it's
    /// done or stopped.
    func speak(_ text: String, language: String?) async
    func stop() async
}

/// What the assistant is doing, for the notch.
public enum VoiceAssistantState: Sendable, Equatable {
    case idle
    /// Working on what you said.
    case thinking(heard: String)
    /// Saying its answer (the whole of it, shown while spoken).
    case speaking(heard: String, answer: String)
    /// Done: the answer stays in view a moment.
    case answered(heard: String, answer: String)
    case failed(heard: String, reason: String)
}

public actor VoiceAssistant {
    /// Runs a task with the agent: whether it finished, and its answer.
    public typealias Ask = @Sendable (_ task: String) async -> (ok: Bool, text: String)
    /// Simple commands done straight away (no model): nil when it isn't one.
    public typealias FastPath = @Sendable (_ said: String) async -> String?

    let askAgent: Ask
    let fast: FastPath
    let voice: any SpeechSynthesizing
    private(set) var state = VoiceAssistantState.idle
    private var work: Task<Outcome, Never>?

    /// How a question ended, and how long it took.
    public struct Outcome: Sendable, Equatable {
        public var state: VoiceAssistantState
        public var timing: VoiceTiming?
    }
    private var linger: Task<Void, Never>?
    /// How long the last question took (M5.3): to its answer, and to the first sentence spoken.
    public private(set) var lastTiming: VoiceTiming?
    private let log = Logger(label: "voice")
    private let clock: @Sendable () -> Double
    private var watchers: [UUID: AsyncStream<VoiceAssistantState>.Continuation] = [:]

    public init(
        ask: @escaping Ask, fast: @escaping FastPath = { _ in nil }, voice: any SpeechSynthesizing,
        clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.askAgent = ask
        self.fast = fast
        self.voice = voice
        self.clock = clock
    }

    /// The instruction a spoken question carries.
    public static let instruction = """
        You're answering by voice. Reply in at most three short sentences of plain spoken words: no lists, \
        headings, tables, code or links. Answer in the language the person used (Hinglish in, Hinglish out). \
        If you used tools, say what you did in a few words.
        """

    /// The state now and after every change.
    public func states() -> AsyncStream<VoiceAssistantState> {
        // Each state, not only the newest: the wake listener needs to see `.speaking` before
        // `.answered` to know the answer was said aloud.
        let (stream, continuation) = AsyncStream.makeStream(of: VoiceAssistantState.self, bufferingPolicy: .bufferingNewest(16))
        let key = UUID()
        watchers[key] = continuation
        continuation.yield(state)
        continuation.onTermination = { _ in Task { await self.drop(key) } }
        return stream
    }

    private func drop(_ key: UUID) { watchers[key] = nil }

    private func set(_ new: VoiceAssistantState) {
        state = new
        for watcher in watchers.values { watcher.yield(new) }
    }

    /// Answers what you said (a new question stops the one before).
    public func respond(to heard: String, language: String? = nil) async {
        await start(heard, language: language, speak: true)
    }

    /// Answers `heard` and returns once it's done (`assistant.ask`, tests): how this question ended
    /// (review fix: not the state of whatever question came after it).
    public func ask(_ heard: String, language: String? = nil, speak: Bool = true) async -> VoiceAssistantState {
        await askTimed(heard, language: language, speak: speak).state
    }

    /// `ask`, with how long this question took.
    public func askTimed(_ heard: String, language: String? = nil, speak: Bool = true) async -> Outcome {
        guard let task = await start(heard, language: language, speak: speak) else { return Outcome(state: .idle) }
        return await task.value
    }

    @discardableResult
    private func start(_ heard: String, language: String?, speak: Bool) async -> Task<Outcome, Never>? {
        let heard = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !heard.isEmpty else { return nil }
        let previous = work
        previous?.cancel()
        linger?.cancel()
        // The new question is `work` before anything waits, so a question asked meanwhile cancels
        // this one, not the old one again (review fix). The answer before stops speaking first.
        let task = Task {
            if previous != nil { await self.voice.stop() }
            if Task.isCancelled { return Outcome(state: .idle) }
            return await self.answer(heard, language: language, speak: speak)
        }
        work = task
        return task
    }

    /// Barge-in: stops the answer being worked on or spoken.
    public func interrupt() async {
        work?.cancel()
        work = nil
        linger?.cancel()
        await voice.stop()
        if case .idle = state {} else { set(.idle) }
    }

    /// Whether it's busy (thinking or speaking): the hotkey interrupts first.
    public var isBusy: Bool {
        switch state {
        case .thinking, .speaking: true
        default: false
        }
    }

    /// One question to its end; a stopped one ends `.idle`.
    private func answer(_ heard: String, language: String?, speak: Bool) async -> Outcome {
        set(.thinking(heard: heard))
        let started = clock()
        let answer: String
        var ok = true
        var quickPath = false
        if let quick = await fast(heard) {
            answer = quick
            quickPath = true
        } else {
            let result = await askAgent("\(Self.instruction)\n\n\(heard)")
            ok = result.ok
            answer = result.text
        }
        guard !Task.isCancelled else { return Outcome(state: .idle) }
        let answered = clock()
        let spoken = Self.speakable(answer)
        guard !spoken.isEmpty else { return Outcome(state: finish(.failed(heard: heard, reason: "No answer"))) }
        // Only an answer said aloud is `.speaking`; the wake listener opens its follow-up window
        // only after one (review fix).
        if speak { set(.speaking(heard: heard, answer: spoken)) }
        var timing = VoiceTiming(answerMs: Int((answered - started) * 1_000), firstAudioMs: nil, fastPath: quickPath)
        for (index, sentence) in Self.sentences(spoken).enumerated() where speak {
            if Task.isCancelled { return Outcome(state: .idle) }
            if index == 0 { timing.firstAudioMs = Int((clock() - started) * 1_000) }
            await voice.speak(sentence, language: language)
        }
        // Numbers only, never what was said.
        lastTiming = timing
        log.info("voice answer", metadata: ["answer_ms": "\(timing.answerMs)", "first_audio_ms": "\(timing.firstAudioMs.map(String.init) ?? "-")", "fast": "\(quickPath)"])
        guard !Task.isCancelled else { return Outcome(state: .idle, timing: timing) }
        return Outcome(state: finish(ok ? .answered(heard: heard, answer: spoken) : .failed(heard: heard, reason: spoken)), timing: timing)
    }

    /// The answer stays in view a moment, then the notch closes (unless something new began).
    @discardableResult
    private func finish(_ end: VoiceAssistantState) -> VoiceAssistantState {
        defer { lingerThenIdle(end) }
        set(end)
        return end
    }

    private func lingerThenIdle(_ end: VoiceAssistantState) {
        linger = Task {
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, self.state == end else { return }
            self.set(.idle)
        }
    }

    /// Text as it should be said: Markdown marks, citations ([1]) and links taken out.
    public static func speakable(_ text: String) -> String {
        var result = text
        // [label](url) → label; [1] → nothing.
        result = result.replacing(/\[([^\]]+)\]\([^)]*\)/) { String($0.1) }
        result = result.replacing(/\s*\[\d+\]/, with: "")
        result = result.replacing(/https?:\/\/\S+/, with: "")
        for mark in ["**", "__", "`", "#", "> "] { result = result.replacingOccurrences(of: mark, with: "") }
        result = result.split(separator: "\n").map { line in
            var line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("- ") || line.hasPrefix("* ") { line.removeFirst(2) }
            return line
        }.filter { !$0.isEmpty }.joined(separator: " ")
        result = result.replacing(/\s+([.,!?;:])/) { String($0.1) }
        return result.replacing(/\s{2,}/, with: " ").trimmingCharacters(in: .whitespaces)
    }

    /// Sentences, for speaking one at a time (so it can be stopped between them).
    public static func sentences(_ text: String) -> [String] {
        var sentences: [String] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .bySentences) { sentence, _, _, _ in
            if let sentence = sentence?.trimmingCharacters(in: .whitespacesAndNewlines), !sentence.isEmpty { sentences.append(sentence) }
        }
        return sentences.isEmpty ? [text] : sentences
    }
}

/// The fast path (L0): simple commands done without a model, in well under a second.
public struct VoiceCommands: Sendable {
    let system: (any AgentSystemServices)?
    let clock: @Sendable () -> Date

    public init(system: (any AgentSystemServices)?, clock: @escaping @Sendable () -> Date = Date.init) {
        self.system = system
        self.clock = clock
    }

    /// The spoken reply, or nil when `said` isn't one of these.
    public func handle(_ said: String) async -> String? {
        let text = said.lowercased().trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: .punctuationCharacters)
        if ["what time is it", "what's the time", "whats the time", "time"].contains(text) {
            let formatter = DateFormatter()
            formatter.timeStyle = .short
            formatter.dateStyle = .none
            return "It's \(formatter.string(from: clock()))."
        }
        guard let system else { return nil }
        if let match = text.firstMatch(of: /^(?:please )?(?:open|launch|start) (.+)$/) {
            let app = String(match.1).replacingOccurrences(of: " app", with: "")
            // Only an app with exactly that name (review fix: "open it" opened iTerm); anything else
            // goes to the agent, with its rules and approvals.
            guard let name = try? await system.openApp(exactly: app) else { return nil }
            return "Opened \(name)."
        }
        if let match = text.firstMatch(of: /^(?:set )?(?:the )?volume (?:to )?(\d{1,3})(?: percent| %)?$/), let percent = Int(match.1), percent <= 100 {
            guard (try? await system.setVolume(percent)) != nil else { return nil }
            return "Volume at \(percent) percent."
        }
        return nil
    }
}

/// How long a voice question took, in milliseconds (M5.3).
public struct VoiceTiming: Sendable, Equatable, Codable {
    /// From the question to its answer (the fast path or the agent).
    public var answerMs: Int
    /// From the question to the first sentence starting to play; nil when not spoken.
    public var firstAudioMs: Int?
    public var fastPath: Bool
}
