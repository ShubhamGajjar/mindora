import Foundation
import Testing
@testable import MindoraCore

/// Sends a caption ("partial") for each chunk, then its final line, as a streaming recognizer does.
struct CaptioningTranscriber: SpeechTranscriber {
    func transcribe(_ chunks: AsyncStream<AudioChunk>, speaker: Speaker, origin: Double) -> AsyncStream<TranscriptSegment> {
        AsyncStream { continuation in
            Task {
                for await chunk in chunks {
                    let start = chunk.hostTime - origin
                    continuation.yield(TranscriptSegment(speaker: speaker, start: start, end: start + 0.5, text: "Can every", isPartial: true))
                    continuation.yield(TranscriptSegment(speaker: speaker, start: start, end: start + chunk.duration, text: "Can everyone see my screen?"))
                }
                continuation.finish()
            }
        }
    }
}

/// A caption, then an empty one: a line that ended with no text.
struct ClearedCaptionTranscriber: SpeechTranscriber {
    func transcribe(_ chunks: AsyncStream<AudioChunk>, speaker: Speaker, origin: Double) -> AsyncStream<TranscriptSegment> {
        AsyncStream { continuation in
            Task {
                for await chunk in chunks {
                    let start = chunk.hostTime - origin
                    continuation.yield(TranscriptSegment(speaker: speaker, start: start, end: start + 0.5, text: "uh", isPartial: true))
                    continuation.yield(TranscriptSegment(speaker: speaker, start: start, end: start + 1, text: "", isPartial: true))
                }
                continuation.finish()
            }
        }
    }
}

/// Only captions, never a final line: what's left while someone is still talking.
struct CaptionOnlyTranscriber: SpeechTranscriber {
    func transcribe(_ chunks: AsyncStream<AudioChunk>, speaker: Speaker, origin: Double) -> AsyncStream<TranscriptSegment> {
        AsyncStream { continuation in
            Task {
                for await chunk in chunks {
                    let start = chunk.hostTime - origin
                    continuation.yield(TranscriptSegment(speaker: speaker, start: start, end: start + 1, text: "Still talk", isPartial: true))
                }
                continuation.finish()
            }
        }
    }
}

@Suite struct OpenAudioTests {
    func buffer() -> UtteranceBuffer {
        UtteranceBuffer(frameLength: 4, sampleRate: 16, preRoll: 0.25)
    }

    func chunk(from first: Int, count: Int, at time: Double) -> AudioChunk {
        AudioChunk(samples: (first..<(first + count)).map(Float.init), hostTime: time)
    }

    @Test func handsOutTheOpenUtteranceOnceUpToWhatTheDetectorSaw() {
        var buffer = buffer()
        #expect(buffer.takeOpenAudio() == nil)  // No utterance open.
        buffer.append(chunk(from: 0, count: 16, at: 100))
        _ = buffer.nextFrame()
        _ = buffer.nextFrame()  // The detector has seen 0..<8.
        buffer.speechStarted(at: 2)
        #expect(buffer.takeOpenAudio() == (2..<8).map(Float.init))
        #expect(buffer.openAudioTaken == 6 && buffer.openAudioEnd == 8)
        #expect(buffer.takeOpenAudio() == [])  // Nothing new yet.
        _ = buffer.nextFrame()
        #expect(buffer.takeOpenAudio() == (8..<12).map(Float.init))
        // The full utterance still comes out whole at the end, for the final pass.
        #expect(buffer.speechEnded(at: 12)?.samples == (2..<12).map(Float.init))
        #expect(buffer.openAudioTaken == 0)
        #expect(buffer.takeOpenAudio() == nil)
    }

    @Test func staysCorrectThroughCompactionWithALongBacklog() {
        // A long backlog (the after-call job reading faster than the models start) is trimmed
        // without moving the whole array each frame; every frame must still be the right audio.
        var buffer = UtteranceBuffer(frameLength: 4_096, sampleRate: 16_000, preRoll: 0.5)
        let total = 4_096 * 200
        buffer.append(AudioChunk(samples: (0..<total).map { Float($0 % 10_007) }, hostTime: 0))
        var frames = 0
        while let frame = buffer.nextFrame() {
            #expect(frame.first == Float((frames * 4_096) % 10_007))
            if frames == 150 { buffer.speechStarted(at: frames * 4_096) }
            if frames == 160 {
                let utterance = buffer.speechEnded(at: frames * 4_096)
                #expect(utterance?.samples.count == 10 * 4_096)
                #expect(utterance?.samples.first == Float((150 * 4_096) % 10_007))
            }
            buffer.trim()
            frames += 1
        }
        #expect(frames == 200)
    }

    @Test func aNewUtteranceStartsFeedingFromItsOwnStart() {
        var buffer = buffer()
        buffer.append(chunk(from: 0, count: 32, at: 0))
        for _ in 0..<4 { _ = buffer.nextFrame() }  // Seen 0..<16.
        buffer.speechStarted(at: 0)
        _ = buffer.takeOpenAudio()
        _ = buffer.speechEnded(at: 8)
        buffer.speechStarted(at: 12)
        #expect(buffer.takeOpenAudio() == (12..<16).map(Float.init))
    }
}

@Suite struct LiveCaptionTests {
    func folder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "mindora-live-\(UUID().uuidString)")
    }

    @Test func captionsAreShownButNeverStored() async throws {
        let base = folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = try Store.inMemory()
        let recorder = MeetingRecorder(
            app: "teams", meetingsFolder: base,
            me: ScriptedSource([]),
            them: ScriptedSource([AudioChunk(samples: Array(repeating: 0, count: 32_000), hostTime: 100)]),
            transcriber: { CaptioningTranscriber() }, clock: { 100 }, store: store)
        _ = try await recorder.start()
        let id = recorder.id
        let record = await recorder.stop()
        #expect(record.transcript.map(\.text) == ["Can everyone see my screen?"])
        #expect(try await store.segments(of: id, includingEchoes: true).map(\.text) == ["Can everyone see my screen?"])
        let log = try String(contentsOf: record.folder.appending(path: "transcript.jsonl"), encoding: .utf8)
        #expect(!log.contains("Can every\""))
        // The final line replaced its caption.
        #expect(await recorder.liveTranscript(now: 10).map(\.text) == ["Can everyone see my screen?"])
    }

    @Test func anOpenCaptionComesLastInTheLiveView() async throws {
        let base = folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let recorder = MeetingRecorder(
            app: "teams", meetingsFolder: base,
            me: ScriptedSource([AudioChunk(samples: Array(repeating: 0, count: 16_000), hostTime: 5)]),
            them: ScriptedSource([]),
            transcriber: { CaptionOnlyTranscriber() }, clock: { 0 })
        _ = try await recorder.start()
        let record = await recorder.stop()
        #expect(record.transcript.isEmpty)
        let live = await recorder.liveTranscript(now: 6)  // Captions skip the Me hold.
        #expect(live.map(\.text) == ["Still talk"] && live.first?.isPartial == true)
    }

    @Test func anEmptyCaptionClearsTheLineThatHadNoText() async throws {
        let base = folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let recorder = MeetingRecorder(
            app: "teams", meetingsFolder: base,
            me: ScriptedSource([]),
            them: ScriptedSource([AudioChunk(samples: Array(repeating: 0, count: 16_000), hostTime: 5)]),
            transcriber: { ClearedCaptionTranscriber() }, clock: { 0 })
        _ = try await recorder.start()
        _ = await recorder.stop()
        #expect(await recorder.liveTranscript(now: 10).isEmpty)
    }

    @Test func partialFlagIsOnlyEncodedWhenSet() throws {
        let final = TranscriptSegment(speaker: .me, start: 1, end: 2, text: "Hi")
        let finalJSON = String(decoding: try JSONEncoder().encode(final), as: UTF8.self)
        #expect(!finalJSON.contains("isPartial"))  // Old transcript.jsonl lines stay as they were.
        #expect(try JSONDecoder().decode(TranscriptSegment.self, from: Data(finalJSON.utf8)) == final)
        let caption = TranscriptSegment(speaker: .me, start: 1, end: 2, text: "H", isPartial: true)
        #expect(try JSONDecoder().decode(TranscriptSegment.self, from: try JSONEncoder().encode(caption)).isPartial)
    }

    @Test func silentTranscriberDrainsTheAudioAndSaysNothing() async {
        let (chunks, input) = AsyncStream.makeStream(of: AudioChunk.self)
        input.yield(AudioChunk(samples: [0, 0, 0], hostTime: 0))
        input.finish()
        var lines = 0
        for await _ in SilentTranscriber().transcribe(chunks, speaker: .me, origin: 0) { lines += 1 }
        #expect(lines == 0)
    }
}

@Suite struct TranscriptionSettingsTests {
    @Test func oldConfigsGetTheDefaults() throws {
        let meetings = try JSONDecoder().decode(MindoraConfig.Meetings.self, from: Data(#"{"app": "teams"}"#.utf8))
        #expect(meetings.language == "en" && meetings.customWords.isEmpty && meetings.transcription == .live)
    }

    @Test func readsTheNewSettingsAndSkipsUnknownTiming() throws {
        let json = #"{"language": "hi", "customWords": ["Mindora", "Parakeet"], "transcription": "afterCall"}"#
        let meetings = try JSONDecoder().decode(MindoraConfig.Meetings.self, from: Data(json.utf8))
        #expect(meetings.language == "hi" && meetings.customWords == ["Mindora", "Parakeet"] && meetings.transcription == .afterCall)
        let odd = try JSONDecoder().decode(MindoraConfig.Meetings.self, from: Data(#"{"transcription": "manual"}"#.utf8))
        #expect(odd.transcription == .live)
    }
}

/// Holds a job until the test lets it go (Q2's mid-job edits).
actor TestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var arrived = false

    func wait() async {
        arrived = true
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

@Suite struct AfterCallTranscriptionTests {
    func makeService(
        vault: URL, lines: [TranscriptSegment], clock: TestClock, gate: TestGate? = nil
    ) async throws -> MeetingService {
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await config.update { [path = vault.path] in
            $0.vault.path = path
            $0.meetings.transcription = .afterCall
        }
        let jobs = JobQueue(store: store, events: events, clock: { clock.date })
        let service = MeetingService(
            store: store, config: config, events: events, jobs: jobs,
            meetingsFolder: vault.appending(path: ".mindora-test/meetings"),
            makeRecorder: { config, _, folder, store, events in
                MeetingRecorder(
                    app: config.meetings.app, meetingsFolder: folder,
                    me: ScriptedSource([AudioChunk(samples: Array(repeating: 0, count: 16_000), hostTime: 100)]),
                    them: ScriptedSource([]),
                    transcriber: { SilentTranscriber() }, clock: { 100 }, store: store, events: events)
            },
            summarizer: { input, _, _ in
                (MeetingSummary(title: "Later", summary: "\(input.transcript.count) lines.", decisions: [], actionItems: []), "test-model")
            },
            finalizeAudio: { _ in }, audioDuration: { _ in 20 },
            transcribeRecording: { _, _ in
                await gate?.wait()
                return lines
            })
        await service.registerJobs()
        return service
    }

    /// Q2: a rename made while the after-call transcription runs survives the job's save.
    @Test func aRenameDuringTheTranscriptionStays() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let gate = TestGate()
        let service = try await makeService(
            vault: vault, lines: [TranscriptSegment(speaker: .me, start: 1, end: 2, text: "Hello")], clock: TestClock(), gate: gate)
        let (id, _) = try await service.start()
        _ = try await service.stop()
        let job = Task { try await service.runTranscribe(meetingID: id) }
        while !(await gate.arrived) { await Task.yield() }
        try await service.renameMeeting(id, to: "Budget review")
        await gate.open()
        try await job.value
        let meeting = try #require(try await service.store.meeting(id: id))
        #expect(meeting.title == "Budget review" && meeting.customTitle)
        #expect(meeting.status == .transcribed)
    }

    @Test func transcribesTheSavedAudioThenSummarizes() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let clock = TestClock()
        let lines = [
            TranscriptSegment(speaker: .them, start: 1, end: 4, text: "Can everyone see my screen?"),
            TranscriptSegment(speaker: .me, start: 1.05, end: 4, text: "Can everyone see my screen?"),  // Echo.
            TranscriptSegment(speaker: .me, start: 5, end: 7, text: "Yes, I can see it."),
        ]
        let service = try await makeService(vault: vault, lines: lines, clock: clock)
        let (id, _) = try await service.start()
        _ = try await service.stop()
        #expect(try await service.store.jobs(state: .queued).map(\.kind) == [MeetingService.transcribeJob])

        #expect(await service.jobs.runDueJobs() == 1)  // Transcribe.
        let meeting = try #require(try await service.store.meeting(id: id))
        #expect(try await service.store.segments(of: id).map(\.text) == ["Can everyone see my screen?", "Yes, I can see it."])
        #expect(meeting.status == .transcribed)
        let note = try String(contentsOfFile: try #require(meeting.notePath), encoding: .utf8)
        #expect(note.contains("Yes, I can see it."))
        #expect(Set(try await service.store.jobs(state: .queued).map(\.kind)) == ["summarizeMeeting", "finalizeAudio"])

        _ = await service.jobs.runDueJobs()
        #expect(try await service.store.meeting(id: id)?.summary?.summary == "2 lines.")
    }

    @Test func aTimingChangeMidMeetingAppliesFromTheNextOne() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let service = try await makeService(
            vault: vault, lines: [TranscriptSegment(speaker: .me, start: 1, end: 2, text: "Later")], clock: TestClock())
        _ = try await service.start()  // After the call, so nothing is transcribed live.
        try await service.config.update { $0.meetings.transcription = .live }
        _ = try await service.stop()
        #expect(await service.lastStopTranscribesLater)
        #expect(try await service.store.jobs(state: .queued).map(\.kind) == [MeetingService.transcribeJob])
    }

    @Test func aRetriedJobDoesntStoreTheLinesTwice() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let service = try await makeService(
            vault: vault, lines: [TranscriptSegment(speaker: .me, start: 1, end: 2, text: "Once")], clock: TestClock())
        let (id, _) = try await service.start()
        _ = try await service.stop()
        try await service.runTranscribe(meetingID: id)
        try await service.runTranscribe(meetingID: id)
        #expect(try await service.store.segments(of: id).count == 1)
    }

    @Test func aCrashedMeetingWithoutLinesIsTranscribedFromItsAudio() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let service = try await makeService(
            vault: vault, lines: [TranscriptSegment(speaker: .me, start: 1, end: 2, text: "Recovered")], clock: TestClock())
        let folder = vault.appending(path: ".mindora-test/meetings/mtg_CRASH")
        try await service.store.save(StoredMeeting(id: "mtg_CRASH", app: "teams", start: Date(timeIntervalSince1970: 1_800_000_000), folder: folder.path))
        #expect(await service.recoverInterruptedMeetings() == ["mtg_CRASH"])
        #expect(try await service.store.jobs(state: .queued).map(\.kind) == [MeetingService.transcribeJob])
        #expect(await service.jobs.runDueJobs() == 1)
        #expect(try await service.store.segments(of: "mtg_CRASH").map(\.text) == ["Recovered"])
    }
}

@Suite struct CustomWordsTests {
    @Test func parsesWordsAndAliases() {
        let words = CustomWords(["Mindora: Mind ora, Mendora", "  Parakeet ", "", ": nothing"])
        #expect(words.entries == [
            .init(word: "Mindora", aliases: ["Mind ora", "Mendora"]),
            .init(word: "Parakeet", aliases: []),
        ])
    }

    @Test func restoresTheSpellingAndMapsAliases() {
        let words = CustomWords(["Mindora: Mind ora, Mendora", "Parakeet", "API"])
        #expect(words.apply(to: "the parakeet integration for mind ora") == "the Parakeet integration for Mindora")
        #expect(words.apply(to: "Mendora's api is up") == "Mindora's API is up")
        #expect(words.apply(to: "parakeets rapid") == "parakeets rapid")  // Whole words only.
        #expect(CustomWords([]).apply(to: "unchanged") == "unchanged")
    }

    @Test func leavesDevanagariAlone() {
        #expect(CustomWords(["Mindora"]).apply(to: "क्या डेडलाइन अभी भी शुक्रवार है") == "क्या डेडलाइन अभी भी शुक्रवार है")
    }
}
