import Foundation
import Logging
import Synchronization

// Phase 5 (M5.2): "Hey Mindora". Off unless you turn it on. While on, the microphone is open, but
// only speech is looked at: a voice detector finds where speech starts and ends, the warm dictation
// recognizer reads the first seconds of it, and anything that doesn't begin with the wake phrase
// is dropped: never kept, logged or sent anywhere. It doesn't listen at all during a meeting,
// while you dictate, while the screen is locked, or while another app uses the microphone.

/// Speech start and end in a stream of audio frames (Silero VAD on macOS).
public protocol WakeVoiceDetecting: Sendable {
    /// Samples per frame `process` takes.
    var frameLength: Int { get }
    /// Loads the detector; safe to call again.
    func prepare() async throws
    /// Starts afresh (a new microphone session).
    func reset() async throws
    func process(_ frame: [Float]) async throws -> VoiceEdge?
}

public enum VoiceEdge: Sendable, Equatable {
    case started
    case ended
}

/// The wake phrase, heard loosely: "hey Mindora", "hi Mindora", "okay Mindora" or "Mindora" alone,
/// as a recognizer may spell it ("hey minora", "hey mind ora", "हे माइंडोरा"), including the ways
/// recognizers really heard it in tests (2026-12-20): a greeting run into the name ("Amendora",
/// "Hamindor", "Haim Indora"), or one short misheard word before it ("A Mindora", "Him Mindora").
public enum WakePhrase {
    /// Not "a" as a word of its own: "a minor change" isn't for Mindora (review fix). Devanagari
    /// greetings as ICU writes them: हाय "haya", है "hai", हेलो "helo".
    static let greetings: Set<String> = ["hey", "hi", "hay", "he", "hei", "ok", "okay", "hello", "hai", "haya", "helo", "oke"]
    /// A greeting run into the name, longest first.
    static let prefixes = ["hello", "okay", "haya", "hey", "hay", "hai", "hei", "ok", "hi", "he", "ha", "ca", "ka", "a"]
    static let name = "mindora"

    /// What follows the wake phrase ("" when it's said alone), or nil when `text` doesn't start with it.
    public static func remainder(of text: String) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let plain = words.map(normalized)
        guard !plain.isEmpty else { return nil }
        // Where the name may start: after a greeting; after one short misheard word ("a", "him",
        // "haim"); or at the start.
        var starts: [(index: Int, greeted: Bool)] = []
        if greetings.contains(plain[0]) {
            starts.append((1, true))
        } else if plain[0].count <= 4 {
            starts.append((1, false))
        }
        starts.append((0, false))
        func rest(after count: Int) -> String {
            words.dropFirst(count).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        }
        for (start, greeted) in starts {
            // The name, in one word or split in two ("mind ora"). Two edits only for one word of six
            // letters or more after a greeting ("minora", "mandora"); one otherwise, so "minor" and
            // "minds a" aren't it (review fix).
            for count in [1, 2] where start + count <= plain.count {
                let candidate = plain[start..<(start + count)].joined()
                let allowed = greeted && count == 1 && candidate.count >= 6 ? 2 : 1
                if isName(candidate, allowed: allowed) { return rest(after: start + count) }
                // A greeting run into the name: "Amendora", "Hamindor", "Haim Indora".
                if start == 0, prefixes.contains(where: { candidate.hasPrefix($0) && isName(String(candidate.dropFirst($0.count)), allowed: 1) }) {
                    return rest(after: count)
                }
            }
        }
        return nil
    }

    /// The name, near enough: starts with "m", five letters or more, within `allowed` edits.
    static func isName(_ candidate: String, allowed: Int) -> Bool {
        candidate.count >= 5 && candidate.first == "m" && distance(candidate, name) <= allowed
    }

    /// Whether `text` could still become the wake phrase (a recognizer's first words so far).
    public static func mayStart(_ text: String) -> Bool {
        let plain = text.split(whereSeparator: \.isWhitespace).map(String.init).map(normalized).filter { !$0.isEmpty }
        guard let first = plain.first else { return true }
        if remainder(of: text) != nil { return true }
        let leads = greetings.contains(first) || first.count <= 4
        switch plain.count {
        case 1:
            // A greeting, the name begun, a short word, or a greeting running into the name.
            return leads || first.hasPrefix("m") || prefixes.contains { first.hasPrefix($0) && first.dropFirst($0.count).hasPrefix("m") }
        case 2:
            // "hey mind…", "a min…": the name still being said.
            return leads && plain[1].hasPrefix("m")
        default:
            return false
        }
    }

    /// Lowercase Latin letters only (Devanagari transliterated, accents dropped).
    static func normalized(_ word: String) -> String {
        let latin = word.applyingTransform(.toLatin, reverse: false) ?? word
        let plain = latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin
        return String(plain.lowercased().filter { $0.isASCII && $0.isLetter })
    }

    /// Levenshtein distance.
    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + Array(repeating: 0, count: b.count)
            for j in 1...max(1, b.count) where !b.isEmpty {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            previous = current
        }
        return previous[b.count]
    }
}

/// What the wake listener is doing, for Settings and the menu.
public enum WakeListenerState: Sendable, Equatable {
    case off
    /// Listening for "Hey Mindora".
    case listening
    /// Not listening for now, and why ("a meeting is recording").
    case paused(String)
    /// Heard the wake phrase alone: the next thing you say is the question.
    case awake
    case failed(String)
}

public actor WakeWordListener {
    public struct Settings: Sendable, Equatable {
        public var enabled: Bool
        public var language: String
        public var customWords: [String]
        /// Dictation's recognizer language: whether the listener shares dictation's warm recognizer
        /// depends on it, so a change prepares the listener again (review fix).
        public var dictationLanguage: String

        public init(enabled: Bool, language: String = "en", customWords: [String] = [], dictationLanguage: String = "") {
            self.enabled = enabled
            self.language = language
            self.customWords = customWords
            self.dictationLanguage = dictationLanguage
        }

        /// The language the listener hears in, from dictation's recognizer language: English stays
        /// English; anything else is the multilingual model ("auto"). Hindi alone (Nemotron hi-IN)
        /// heard "Hey Mindora" in 4 of 16 tests, "auto" in 11 (2026-12-20).
        public static func language(forDictation recognizerLanguage: String) -> String {
            recognizerLanguage == "en" ? "en" : "auto"
        }
    }

    /// How long the first words of speech are read for the wake phrase before it's dropped.
    static let checkSeconds = 2.5
    /// The longest question after the wake phrase.
    static let longestSeconds = 15.0
    /// After the wake phrase alone, how long it waits for the question.
    static let awakeSeconds = 6.0
    /// Audio kept from before a window starts: speech just before it was detected, or a phrase
    /// said in the gap between two windows of continuous speech.
    static let preRollSeconds = 1.0
    /// In speech that goes on without a pause (a TV, people talking), a new window starts this long
    /// after one was dropped or ended, so "Hey Mindora" said over it is still heard (review fix).
    static let recheckGap = 0.8

    let microphone: @Sendable () -> any AudioSource
    let detector: any WakeVoiceDetecting
    let recognizer: any DictationRecognizing
    let assistant: VoiceAssistant
    /// Why it mustn't listen now (a meeting, dictation, the screen locked, another app on the
    /// microphone), or nil.
    let blocked: @Sendable () async -> String?
    let settings: @Sendable () async -> Settings
    /// A short sound when it wakes without a question yet.
    let cue: @Sendable () -> Void
    /// Seconds on the clock audio chunks are stamped with.
    let now: @Sendable () -> Double

    public private(set) var state = WakeListenerState.off
    private let log = Logger(label: "wake")
    /// Speech windows dropped for not starting with the phrase, for the log (a count, never words).
    private var dropped = 0
    private var watchers: [UUID: AsyncStream<WakeListenerState>.Continuation] = [:]
    private var source: (any AudioSource)?
    private var reading: Task<Void, Never>?
    private var supervising: Task<Void, Never>?
    private var current: Settings?

    // The window of speech being heard.
    private var recent: [Float] = []
    private var pending: [Float] = []
    private var inSpeech = false
    private var speechStart = 0.0
    private var speechSamples = 0
    /// Whether a question was expected when this window began (awake, or a follow-up); kept for the
    /// whole window (review fix: the awake time could run out partway through the question).
    private var expected = false
    /// The detector's own view: in speech between its start and end edges.
    private var detectorInSpeech = false
    private var windowEndedAt = -Double.infinity
    /// Bumped whenever the microphone closes, so work begun before then is dropped (review fix).
    private var generation = 0
    /// Each window's own number: a late word from the window before isn't taken as this one's.
    private var window = 0
    /// The newest audio's time.
    private var lastFrameTime = 0.0
    private var feed: AsyncStream<AudioChunk>.Continuation?
    private var recognizing: Task<String, Never>?
    private var heardSoFar = ""
    private var awakeUntil: Double?
    /// When the assistant last finished an answer: a follow-up may start from a moment after it
    /// (not its own voice coming back) until `VoiceAssistantWindow.followUp` later, judged by when
    /// the speech began (review fix: it was judged by the lingering state, gone after 6 s).
    private var answeredAt: Double?
    /// Whether it has seen an answer finish, so a follow-up may come (tests).
    var followUpOpen: Bool { answeredAt != nil }
    private var assistantBusy = false
    /// The answer being said aloud, so the assistant's own voice saying "Mindora…" isn't taken as
    /// the wake phrase (review fix).
    private var speakingAnswer: String?
    private var answerWasSpoken = false
    /// The answer last said aloud and when it finished: a window that began while it was being
    /// said, or just after, is checked against it whenever the window ends (review fix).
    private var lastSpoken: (answer: String, endedAt: Double)?
    /// This window's answer to check for its own voice; fixed when the window begins.
    private var echoReference: String?
    private var followingAssistant: Task<Void, Never>?

    public init(
        microphone: @escaping @Sendable () -> any AudioSource, detector: any WakeVoiceDetecting, recognizer: any DictationRecognizing,
        assistant: VoiceAssistant, blocked: @escaping @Sendable () async -> String?, settings: @escaping @Sendable () async -> Settings,
        cue: @escaping @Sendable () -> Void = {}, now: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.microphone = microphone
        self.detector = detector
        self.recognizer = recognizer
        self.assistant = assistant
        self.blocked = blocked
        self.settings = settings
        self.cue = cue
        self.now = now
    }

    /// The state now and after every change.
    public func states() -> AsyncStream<WakeListenerState> {
        let (stream, continuation) = AsyncStream.makeStream(of: WakeListenerState.self, bufferingPolicy: .bufferingNewest(1))
        let key = UUID()
        watchers[key] = continuation
        continuation.yield(state)
        continuation.onTermination = { _ in Task { await self.drop(key) } }
        return stream
    }

    private func drop(_ key: UUID) { watchers[key] = nil }

    private func set(_ new: WakeListenerState) {
        guard new != state else { return }
        state = new
        // States and reasons only, never what was said (2026-12-20: it logged nothing, so a pause,
        // a failure and a miss all looked the same).
        switch new {
        case .off: log.info("Wake listener off")
        case .listening: log.info("Wake listener listening", metadata: ["language": "\(current?.language ?? "")"])
        case .paused(let reason): log.info("Wake listener paused", metadata: ["reason": "\(reason)"])
        case .awake: log.info("Wake listener awake")
        case .failed(let reason): log.error("Wake listener failed", metadata: ["reason": "\(reason)"])
        }
        for watcher in watchers.values { watcher.yield(new) }
    }

    /// Starts checking, every `interval`, whether it should listen.
    public func start(interval: Duration = .seconds(1)) {
        guard supervising == nil else { return }
        followingAssistant = Task { [assistant] in
            for await voice in await assistant.states() { self.assistantChanged(voice) }
        }
        supervising = Task {
            while !Task.isCancelled {
                await self.refresh()
                try? await Task.sleep(for: interval)
            }
        }
    }

    public func shutdown() {
        supervising?.cancel()
        supervising = nil
        followingAssistant?.cancel()
        followingAssistant = nil
        stopListening(.off)
    }

    private func assistantChanged(_ voice: VoiceAssistantState) {
        switch voice {
        case .thinking:
            assistantBusy = true
            answeredAt = nil
            answerWasSpoken = false
            speakingAnswer = nil
        case .speaking(_, let answer):
            assistantBusy = true
            answeredAt = nil
            answerWasSpoken = true
            speakingAnswer = answer
        case .answered:
            // A follow-up may come only after an answer that was said aloud.
            if assistantBusy, answerWasSpoken { answeredAt = now() }
            assistantBusy = false
            if let speakingAnswer { lastSpoken = (speakingAnswer, now()) }
            speakingAnswer = nil
        case .idle, .failed:
            assistantBusy = false
            if let speakingAnswer { lastSpoken = (speakingAnswer, now()) }
            speakingAnswer = nil
        }
    }

    /// Opens or closes the microphone as the settings and the moment allow.
    public func refresh() async {
        let wanted = await settings()
        guard wanted.enabled else { return stopListening(.off) }
        if let reason = await blocked() { return stopListening(.paused(reason)) }
        if source != nil, wanted == current { return }
        stopListening(.off)
        current = wanted
        do {
            try await detector.prepare()
            try await detector.reset()
            try? await recognizer.prepare(language: wanted.language, customWords: wanted.customWords)
            // Settings or a block may have changed while the models loaded.
            guard await settings() == wanted, await blocked() == nil, source == nil else { return }
            let mic = microphone()
            let chunks = try mic.start(recording: nil)
            source = mic
            set(awakeUntil != nil ? .awake : .listening)
            let session = generation
            reading = Task {
                for await chunk in chunks { await self.take(chunk, session: session) }
            }
        } catch {
            current = nil
            set(.failed("\(error)"))
        }
    }

    private func stopListening(_ next: WakeListenerState) {
        generation += 1
        detectorInSpeech = false
        windowEndedAt = -.infinity
        reading?.cancel()
        reading = nil
        source?.stop()
        source = nil
        current = nil
        endUtterance()
        recent = []
        pending = []
        awakeUntil = nil
        set(next)
    }

    /// One chunk from microphone session `session`.
    func take(_ chunk: AudioChunk, session: Int) async {
        guard source != nil, session == generation else { return }
        lastFrameTime = chunk.hostTime
        // Judged by the audio's own time, which is when the words were said.
        if let until = awakeUntil, chunk.hostTime > until {
            awakeUntil = nil
            set(.listening)
        }
        pending += chunk.samples
        let length = detector.frameLength
        while pending.count >= length {
            let frame = Array(pending.prefix(length))
            pending.removeFirst(length)
            await examine(frame, at: chunk.hostTime, session: session)
            guard source != nil, session == generation else { return }
        }
    }

    private func examine(_ frame: [Float], at time: Double, session: Int) async {
        let edge = try? await detector.process(frame)
        // The microphone may have closed (or reopened) while the detector ran (review fix).
        guard source != nil, session == generation else { return }
        if edge == .started { detectorInSpeech = true }
        if edge == .ended { detectorInSpeech = false }
        recent = Array((recent + frame).suffix(Int(Self.preRollSeconds * AudioChunk.sampleRate)))
        if !inSpeech {
            // A new window: speech starting, or speech still going a moment after the last window.
            guard edge == .started || detectorInSpeech && time - windowEndedAt >= Self.recheckGap else { return }
            beginUtterance(at: time)
            send(recent)
            return
        }
        speechSamples += frame.count
        send(frame)
        let seconds = Double(speechSamples) / AudioChunk.sampleRate
        // Not the wake phrase within its first seconds: this window isn't read further, unless a
        // question is expected. Words that may still become it ("hey…", the recognizer running
        // behind) get one more second.
        if !expected, seconds >= Self.checkSeconds, WakePhrase.remainder(of: heardSoFar) == nil,
            !WakePhrase.mayStart(heardSoFar) || seconds >= Self.checkSeconds + 1
        {
            // A count only: what was heard is dropped unread.
            dropped += 1
            if dropped == 1 || dropped % 20 == 0 { log.info("Wake listener dropped speech without the phrase", metadata: ["windows": "\(dropped)"]) }
            endUtterance()
            windowEndedAt = time
            return
        }
        if edge == .ended || seconds >= Self.longestSeconds {
            windowEndedAt = time
            await finishUtterance(session: session)
        }
    }

    /// Whether speech that began at `time` is a question even without the wake phrase: awake, or
    /// a follow-up soon after an answer (but not the answer's own voice coming back).
    private func expectingQuestion(at time: Double) -> Bool {
        if awakeUntil != nil { return true }
        guard let answeredAt, !assistantBusy else { return false }
        return time > answeredAt + 0.6 && time - answeredAt < VoiceAssistantWindow.followUp
    }

    private func beginUtterance(at time: Double) {
        inSpeech = true
        speechStart = time
        expected = expectingQuestion(at: time)
        echoReference = speakingAnswer ?? lastSpoken.flatMap { now() - $0.endedAt < 1.5 ? $0.answer : nil }
        speechSamples = 0
        heardSoFar = ""
        let (stream, continuation) = AsyncStream.makeStream(of: AudioChunk.self, bufferingPolicy: .bufferingNewest(400))
        feed = continuation
        let settings = current ?? Settings(enabled: true)
        let recognizer = recognizer
        window += 1
        let number = window
        recognizing = Task {
            var last = ""
            for await text in recognizer.recognize(stream, language: settings.language, customWords: settings.customWords) {
                last = text.text
                await self.heard(text.text, window: number)
            }
            return last
        }
    }

    private func heard(_ text: String, window number: Int) { if inSpeech, number == window { heardSoFar = text } }

    private func send(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        feed?.yield(AudioChunk(samples: samples, hostTime: now()))
    }

    private func endUtterance() {
        feed?.finish()
        feed = nil
        recognizing?.cancel()
        recognizing = nil
        inSpeech = false
        heardSoFar = ""
    }

    private func finishUtterance(session: Int) async {
        let wasExpected = expected
        // The answer being said, or just said, when the window ends, else when it began (review
        // fix: a window opened while it thought and ran on through its answer had none).
        let recent = lastSpoken.flatMap { now() - $0.endedAt < 1.5 ? $0.answer : nil }
        let echo = speakingAnswer ?? recent ?? echoReference
        let stillSpeaking = speakingAnswer != nil
        guard let recognizing else { return endUtterance() }
        feed?.finish()
        feed = nil
        inSpeech = false  // A new window may begin while the words are read.
        let text = await recognizing.value.trimmingCharacters(in: .whitespacesAndNewlines)
        if self.recognizing == recognizing { endUtterance() }
        guard source != nil, session == generation, !text.isEmpty else { return }
        await act(on: text, expected: wasExpected, echo: echo, stillSpeaking: stillSpeaking)
    }

    /// What was said: a question for the assistant, the wake phrase alone, or nothing for Mindora.
    private func act(on text: String, expected: Bool, echo: String?, stillSpeaking: Bool) async {
        let wake = WakePhrase.remainder(of: text)
        if let wake { log.info("Wake phrase heard", metadata: ["words after": "\(wake.split(whereSeparator: \.isWhitespace).count)"]) }
        // Its own voice coming back, while it spoke or just after: never a question. With the wake
        // phrase, only what follows it is checked, so "Hey Mindora, tell me about the second one"
        // isn't taken for an answer that said "the second one" (review fix).
        if Self.isEcho(wake ?? text, of: echo, whileSpeaking: stillSpeaking && wake == nil) { return }
        if assistantBusy {
            // While it thinks or speaks, only the wake phrase is heard (the rest is likely its own
            // voice): it stops, and anything after the phrase is the new question.
            guard let wake else { return }
            await assistant.interrupt()
            return wake.isEmpty ? wakeUp() : ask(wake)
        }
        if let wake {
            return wake.isEmpty ? wakeUp() : ask(wake)
        }
        if expected { ask(text) }
    }

    /// Whether `heard` is the answer coming back through the microphone: its first three words in a
    /// row are in the answer, or at least two runs of three among its first eight are (one misheard
    /// word doesn't hide it); a short reply such as "add it" isn't; a word alone only while the
    /// answer is still being said.
    static func isEcho(_ heard: String, of answer: String?, whileSpeaking: Bool = true) -> Bool {
        guard let answer else { return false }
        func words(_ text: String) -> [String] { text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init) }
        let said = Array(words(heard).prefix(8))
        let spoken = " \(words(answer).joined(separator: " ")) "
        switch said.count {
        case 0: return false
        case 1: return whileSpeaking && spoken.contains(" \(said[0]) ")
        case 2: return false
        default:
            let runs = (0...(said.count - 3)).filter { start in spoken.contains(" \(said[start..<(start + 3)].joined(separator: " ")) ") }
            return runs.first == 0 || runs.count >= 2
        }
    }

    private func wakeUp() {
        awakeUntil = lastFrameTime + Self.awakeSeconds
        set(.awake)
        cue()
    }

    private func ask(_ question: String) {
        awakeUntil = nil
        if source != nil { set(.listening) }
        let language = current?.language == "en" ? "en" : nil
        Task { await assistant.respond(to: question, language: language) }
    }
}

/// How long after an answer a follow-up needs no wake phrase.
public enum VoiceAssistantWindow {
    public static let followUp = 8.0
}
