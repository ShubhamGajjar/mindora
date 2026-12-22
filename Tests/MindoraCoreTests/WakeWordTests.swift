import Foundation
import Synchronization
import Testing

@testable import MindoraCore

/// A microphone the test speaks into: each `send` is one 4,096-sample frame of `value`, stamped
/// with a clock that moves 0.256 s a frame.
final class FakeWakeMic: AudioSource, Sendable {
    private let continuation = Mutex<AsyncStream<AudioChunk>.Continuation?>(nil)
    let time = Mutex(0.0)
    let starts = Mutex(0)
    let stops = Mutex(0)
    var problem: CaptureProblem? { nil }

    func start(recording: URL?) throws -> AsyncStream<AudioChunk> {
        starts.withLock { $0 += 1 }
        let (stream, continuation) = AsyncStream.makeStream(of: AudioChunk.self)
        self.continuation.withLock { $0 = continuation }
        return stream
    }

    func stop() {
        stops.withLock { $0 += 1 }
        continuation.withLock {
            $0?.finish()
            $0 = nil
        }
    }

    func setPaused(_ paused: Bool) {}

    func send(_ value: Float, frames: Int = 1) {
        for _ in 0..<frames {
            let at = time.withLock { now in
                defer { now += 0.256 }
                return now
            }
            _ = continuation.withLock { $0?.yield(AudioChunk(samples: Array(repeating: value, count: 4_096), hostTime: at)) }
        }
    }
}

/// Speech starts on a frame of 1 and ends on a frame of 3.
final class FakeWakeDetector: WakeVoiceDetecting {
    let frameLength = 4_096
    func prepare() async throws {}
    func reset() async throws {}
    func process(_ frame: [Float]) async throws -> VoiceEdge? {
        switch frame.first {
        case 1: .started
        case 3: .ended
        default: nil
        }
    }
}

/// Hears each utterance as the next scripted line: the whole line as soon as audio arrives, then
/// final when the audio ends. Counts the frames it was given.
final class FakeWakeRecognizer: DictationRecognizing {
    let lines = Mutex<[String]>([])
    let framesHeard = Mutex(0)
    let finished = Mutex(0)
    /// Frames each session was given, in order.
    let sessions = Mutex<[Int]>([])

    func prepare(language: String, customWords: [String]) async throws {}

    func recognize(_ audio: AsyncStream<AudioChunk>, language: String, customWords: [String]) -> AsyncStream<DictationText> {
        let line = lines.withLock { $0.isEmpty ? "" : $0.removeFirst() }
        let session = sessions.withLock { sessions in
            sessions.append(0)
            return sessions.count - 1
        }
        return AsyncStream { continuation in
            let task = Task {
                var first = true
                for await _ in audio {
                    self.framesHeard.withLock { $0 += 1 }
                    self.sessions.withLock { $0[session] += 1 }
                    if first { continuation.yield(DictationText(text: line, isFinal: false)) }
                    first = false
                }
                self.finished.withLock { $0 += 1 }
                continuation.yield(DictationText(text: line, isFinal: true))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@Suite struct WakePhraseTests {
    @Test func heardLoosely() {
        #expect(WakePhrase.remainder(of: "Hey Mindora, what's the time?") == "what's the time")
        #expect(WakePhrase.remainder(of: "hey minora open teams") == "open teams")
        #expect(WakePhrase.remainder(of: "Hi Mandora.") == "")
        #expect(WakePhrase.remainder(of: "hey mind ora") == "")
        #expect(WakePhrase.remainder(of: "Okay Mindora set the volume to 20") == "set the volume to 20")
        #expect(WakePhrase.remainder(of: "Mindora") == "")
        #expect(WakePhrase.remainder(of: "हे माइंडोरा") == "")
        // "a minor…", "he minds a…" and "hey minor…" aren't it either (review fix).
        for other in [
            "hey pandora", "hey Minecraft", "the mandolin is out of tune", "okay so I think", "", "Hey", "mind your step",
            "A minor change to the report", "he minds a lot", "hey minor issue",
        ] {
            #expect(WakePhrase.remainder(of: other) == nil, "\(other)")
        }
    }

    /// What recognizers really heard for "Hey Mindora" in tests with synthesized voices (2026-12-20):
    /// a greeting run into the name, one short misheard word before it, Devanagari greetings.
    @Test func heardAsRecognizersReallyHeardIt() {
        for heard in [
            "Amendora, what's the weather today?", "Amandora.", "Hamindor", "Haim Indora, what's the weather today?",
            "A Mindora", "Him Mindora", "Camindora", "He Mendora.", "Hey Minara, what's the weather today?",
            "Hey Mindura, what's the weather", "हाय माइंडोरा", "है माइंडोरा",
        ] {
            #expect(WakePhrase.remainder(of: heard) != nil, "\(heard)")
        }
        #expect(WakePhrase.remainder(of: "Amendora, what's the weather today?") == "what's the weather today")
        #expect(WakePhrase.remainder(of: "Haim Indora, what's the weather today?") == "what's the weather today")
        #expect(WakePhrase.remainder(of: "A Mindora") == "")
        // Still refused: near misses and everyday speech.
        for speech in [
            "I mean Dora said", "Amanda Ray called", "um Medora", "a mandolin", "him in", "Hendora.", "Hey my Zara, what's the weather",
            "the minder is here", "am in Dover", "admin door", "hey Minecraft", "the mandolin is out of tune", "okay so I think",
        ] {
            #expect(WakePhrase.remainder(of: speech) == nil, "\(speech)")
        }
    }

    @Test func aNameStillBeingSaidKeepsListening() {
        #expect(WakePhrase.mayStart("hey mind"))
        #expect(WakePhrase.mayStart("a min"))
        #expect(WakePhrase.mayStart("amen"))
        #expect(WakePhrase.mayStart("hamin"))
        #expect(!WakePhrase.mayStart("the report is"))
        #expect(!WakePhrase.mayStart("hey there"))
    }

    @Test func theListenerHearsInEnglishOrEveryLanguage() {
        #expect(WakeWordListener.Settings.language(forDictation: "en") == "en")
        #expect(WakeWordListener.Settings.language(forDictation: "hi") == "auto")
        #expect(WakeWordListener.Settings.language(forDictation: "gu") == "auto")
        #expect(WakeWordListener.Settings.language(forDictation: "auto") == "auto")
    }

    @Test func theAssistantsOwnVoiceIsntTheWakePhrase() {
        let answer = "Mindora found three meetings today. The first is at ten."
        #expect(WakeWordListener.isEcho("Mindora found three meetings", of: answer))
        #expect(!WakeWordListener.isEcho("Hey Mindora stop", of: answer))
        #expect(!WakeWordListener.isEcho("Mindora found", of: nil))
        // A word alone counts while the answer says it, not after (review fix).
        #expect(WakeWordListener.isEcho("Mindora.", of: "Ask me, Mindora, any time."))
        #expect(!WakeWordListener.isEcho("Mindora.", of: "Ask me, Mindora, any time.", whileSpeaking: false))
        #expect(!WakeWordListener.isEcho("Mindora.", of: "Three meetings today."))
        // A short reply that reuses the answer's words is a reply (review fix).
        #expect(!WakeWordListener.isEcho("Add it", of: "Should I add it to your calendar?"))
        // One misheard word doesn't hide the echo (review fix).
        #expect(WakeWordListener.isEcho("the meeting with pria starts", of: "The meeting with Priya starts at three today."))
        // A real question that only shares a phrase with the answer isn't an echo (review fix).
        #expect(!WakeWordListener.isEcho("tell me about the second one", of: "The first is pricier; the second one is cheaper."))
    }

    @Test func mayStillBecomeIt() {
        #expect(WakePhrase.mayStart(""))
        #expect(WakePhrase.mayStart("hey"))
        #expect(WakePhrase.mayStart("Hey Mindora what"))
        #expect(!WakePhrase.mayStart("so anyway"))
        #expect(!WakePhrase.mayStart("hey there"))
    }
}

@Suite struct WakeWordListenerTests {
    final class Flags: Sendable {
        let asked = Mutex<[String]>([])
        let cues = Mutex(0)
        let enabled = Mutex(true)
        let blockedBy = Mutex<String?>(nil)
    }

    final class Rig: Sendable {
        let mic = FakeWakeMic()
        let recognizer = FakeWakeRecognizer()
        let flags = Flags()
        let assistant: VoiceAssistant
        let listener: WakeWordListener

        init() {
            let (flags, mic) = (flags, mic)
            assistant = VoiceAssistant(
                ask: { task in
                    flags.asked.withLock { $0.append(task) }
                    return (true, "Done.")
                }, voice: FakeVoice())
            listener = WakeWordListener(
                microphone: { mic }, detector: FakeWakeDetector(), recognizer: recognizer, assistant: assistant,
                blocked: { flags.blockedBy.withLock { $0 } }, settings: { WakeWordListener.Settings(enabled: flags.enabled.withLock { $0 }) },
                cue: { flags.cues.withLock { $0 += 1 } }, now: { mic.time.withLock { $0 } })
        }

        /// One utterance: a start frame, `frames` of speech, an end frame.
        func say(_ line: String, frames: Int = 2) {
            recognizer.lines.withLock { $0.append(line) }
            mic.send(1)
            mic.send(2, frames: frames)
            mic.send(3)
        }

        func waitUntil(_ condition: @Sendable () async -> Bool) async {
            for _ in 0..<300 where !(await condition()) { try? await Task.sleep(for: .milliseconds(10)) }
        }
    }

    @Test func theWakePhraseAndAQuestionGoToTheAssistant() async throws {
        let rig = Rig()
        await rig.listener.refresh()
        #expect(await rig.listener.state == .listening)
        #expect(rig.mic.starts.withLock { $0 } == 1)
        rig.say("Hey Mindora, what's on today?")
        await rig.waitUntil { rig.flags.asked.withLock { !$0.isEmpty } }
        #expect(rig.flags.asked.withLock { $0.first?.hasSuffix("what's on today") } == true)
    }

    @Test func otherSpeechIsDroppedUnread() async throws {
        let rig = Rig()
        await rig.listener.refresh()
        // Five seconds of someone talking: past the first seconds, that window isn't fed any more.
        rig.say("so anyway the meeting went long", frames: 20)
        await rig.waitUntil { rig.recognizer.finished.withLock { $0 } >= 1 }
        try await Task.sleep(for: .milliseconds(150))
        #expect(rig.flags.asked.withLock { $0.isEmpty })
        // The first window: at most the pre-roll and 3.5 s (14 frames), however late the words arrive.
        #expect((rig.recognizer.sessions.withLock { $0.first } ?? 99) <= 15)
    }

    @Test func theWakePhraseIsHeardOverSpeechThatDoesntPause() async throws {
        let rig = Rig()
        await rig.listener.refresh()
        // A TV that never pauses, then the phrase said over it: a new window starts a moment
        // after the first is dropped (review fix).
        rig.recognizer.lines.withLock { $0 = ["and in other news the weather", "Hey Mindora, what time is it?"] }
        rig.mic.send(1)
        rig.mic.send(2, frames: 30)
        rig.mic.send(3)
        await rig.waitUntil { rig.flags.asked.withLock { !$0.isEmpty } }
        #expect(rig.flags.asked.withLock { $0.first?.hasSuffix("what time is it") } == true)
        #expect(rig.recognizer.sessions.withLock { $0.count } >= 2)
    }

    @Test func aQuestionStartedWhileAwakeCountsEvenIfAwakeRunsOut() async throws {
        let rig = Rig()
        await rig.listener.refresh()
        rig.say("Hey Mindora")
        await rig.waitUntil { await rig.listener.state == .awake }
        // Quiet until just before the 6 s run out, then a question that goes past them (review fix).
        rig.mic.send(0, frames: 18)
        rig.say("what's the weather tomorrow", frames: 8)
        await rig.waitUntil { rig.flags.asked.withLock { !$0.isEmpty } }
        #expect(rig.flags.asked.withLock { $0.first?.hasSuffix("what's the weather tomorrow") } == true)
    }

    @Test func aFollowUpWithinTheWindowNeedsNoPhrase() async throws {
        let rig = Rig()
        await rig.listener.start(interval: .seconds(60))
        await rig.waitUntil { await rig.listener.state == .listening }
        rig.say("Hey Mindora what's on today")
        await rig.waitUntil { if case .answered = await rig.assistant.state { true } else { false } }
        await rig.waitUntil { await rig.listener.followUpOpen }
        // Seven seconds later (past the answer's 6 s in the notch, within the 8 s window).
        rig.mic.send(0, frames: 24)
        rig.say("and tomorrow")
        await rig.waitUntil { rig.flags.asked.withLock { $0.count } == 2 }
        #expect(rig.flags.asked.withLock { $0.last?.hasSuffix("and tomorrow") } == true)
        // A quiet answer (nothing said aloud) opens no follow-up window (review fix).
        _ = await rig.assistant.ask("what's the weather", speak: false)
        rig.mic.send(0, frames: 8)
        rig.say("so anyway")
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.flags.asked.withLock { $0.count } == 3)  // Only the quiet question itself.
        // Long after: it needs the phrase again.
        rig.mic.send(0, frames: 60)
        rig.say("and the day after")
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.flags.asked.withLock { $0.count } == 3)
        await rig.listener.shutdown()
    }

    @Test func theWakePhraseAloneWaitsForTheQuestion() async throws {
        let rig = Rig()
        await rig.listener.refresh()
        rig.say("Hey Mindora")
        await rig.waitUntil { await rig.listener.state == .awake }
        #expect(await rig.listener.state == .awake)
        #expect(rig.flags.cues.withLock { $0 } == 1)
        rig.say("open the calendar")
        await rig.waitUntil { rig.flags.asked.withLock { !$0.isEmpty } }
        #expect(rig.flags.asked.withLock { $0.first?.hasSuffix("open the calendar") } == true)
        #expect(await rig.listener.state == .listening)
    }

    @Test func itPausesAndTurnsOff() async throws {
        let rig = Rig()
        await rig.listener.refresh()
        rig.flags.blockedBy.withLock { $0 = "a meeting is recording" }
        await rig.listener.refresh()
        #expect(await rig.listener.state == .paused("a meeting is recording"))
        #expect(rig.mic.stops.withLock { $0 } == 1)
        rig.flags.blockedBy.withLock { $0 = nil }
        await rig.listener.refresh()
        #expect(await rig.listener.state == .listening && rig.mic.starts.withLock { $0 } == 2)
        rig.flags.enabled.withLock { $0 = false }
        await rig.listener.refresh()
        #expect(await rig.listener.state == .off)
        #expect(rig.mic.stops.withLock { $0 } == 2)
    }
}
