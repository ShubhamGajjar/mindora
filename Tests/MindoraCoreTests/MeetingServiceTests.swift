import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// A summarizer that fails while "no model server is running".
final class FakeSummarizer: Sendable {
    private let serverUp = Mutex(false)
    private let declines: Bool
    /// What the last summary was written from.
    let lastInput = Mutex<MeetingSummarizer.Input?>(nil)

    init(declines: Bool = false) {
        self.declines = declines
    }

    func start() { serverUp.withLock { $0 = true } }

    var summarize: MeetingService.Summarizer {
        { input, _, _ in
            self.lastInput.withLock { $0 = input }
            if self.declines { throw ModelError.refused("claude-opus-5-5 declined (cyber)") }
            guard self.serverUp.withLock({ $0 }) else { throw ChatClientError.unreachable("no chat model on LM Studio or Ollama") }
            return (MeetingSummary(title: "Screen check", summary: "\(input.transcript.count) lines.", decisions: [], actionItems: ["Me: follow up [00:03]"],
                memories: ["Me runs the screen checks."], template: input.template.name, instruction: input.instruction), "test-model")
        }
    }
}

@Suite struct MeetingServiceTests {
    let words: [Float: String] = [1: "Can everyone see my screen?", 2: "Yes, I can see it."]

    func makeService(vault: URL, summarizer: FakeSummarizer, clock: TestClock) async throws -> MeetingService {
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await config.update { [path = vault.path] in $0.vault.path = path }
        let jobs = JobQueue(store: store, events: events, clock: { clock.date })
        let words = words
        let service = MeetingService(
            store: store, config: config, events: events, jobs: jobs,
            meetingsFolder: vault.appending(path: ".mindora-test/meetings"),
            makeRecorder: { config, _, folder, store, events in
                MeetingRecorder(
                    app: config.meetings.app, meetingsFolder: folder,
                    me: ScriptedSource([
                        AudioChunk(samples: [1] + Array(repeating: 0, count: 31_999), hostTime: 100.05),
                        AudioChunk(samples: [2] + Array(repeating: 0, count: 15_999), hostTime: 103),
                    ]),
                    them: ScriptedSource([AudioChunk(samples: [1] + Array(repeating: 0, count: 31_999), hostTime: 100)]),
                    transcriber: { ScriptedTranscriber(words: words) },
                    clock: { 100 }, store: store, events: events)
            },
            summarizer: summarizer.summarize)
        await service.registerJobs()
        return service
    }

    @Test func savesTheTranscriptNoteThenSummarizesOnceAModelIsUp() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let clock = TestClock()
        let summarizer = FakeSummarizer()
        let service = try await makeService(vault: vault, summarizer: summarizer, clock: clock)

        let (id, _) = try await service.start()
        let stopped = try #require(try await service.stop())
        #expect(stopped.id == id)
        #expect(stopped.status == .transcribed)
        let notePath = try #require(stopped.notePath)
        #expect(notePath.contains("/Mindora/Meetings/"))
        #expect(try String(contentsOfFile: notePath, encoding: .utf8).contains("status: transcribed"))
        #expect(try await service.store.segments(of: id).count == 2)  // The echo is stored but flagged.
        #expect(try await service.store.segments(of: id, includingEchoes: true).count == 3)

        // No model server yet: the job waits and retries.
        #expect(await service.jobs.runDueJobs() == 1)
        #expect(try await service.store.jobs(state: .queued).first?.attempts == 1)

        // You type into the note meanwhile, then a model server comes up.
        let edited = try String(contentsOfFile: notePath, encoding: .utf8)
            .replacingOccurrences(of: "## My notes\n", with: "## My notes\n- check the budget\n")
        try NoteWriter.write(edited, to: URL(fileURLWithPath: notePath))
        summarizer.start()
        clock.advance(31)
        #expect(await service.jobs.runDueJobs() == 1)

        let summarized = try #require(try await service.store.meeting(id: id))
        #expect(summarized.status == .summarized)
        #expect(summarized.title == "Screen check")
        let note = try String(contentsOfFile: notePath, encoding: .utf8)
        #expect(note.contains("- check the budget"))
        #expect(note.contains("2 lines."))
        #expect(note.contains("status: summarized"))
        // What you typed reached the model, and the summary's memories were kept (M1.6).
        #expect(summarizer.lastInput.withLock { $0?.notes } == ["- check the budget"])
        #expect(summarizer.lastInput.withLock { $0?.template.name } == "General")
        #expect(try await service.memories(of: id).map(\.text) == ["Me runs the screen checks."])

        // A rewrite with a template and an instruction gets the current summary too.
        try await service.summarizeAgain(meetingID: id, template: "Standup", instruction: " shorter ")
        #expect(await service.jobs.runDueJobs() == 1)
        let rewrite = try #require(summarizer.lastInput.withLock { $0 })
        #expect(rewrite.template.name == "Standup")
        #expect(rewrite.instruction == "shorter")
        #expect(rewrite.previous?.title == "Screen check")
        #expect(try await service.store.meeting(id: id)?.summary?.instruction == "shorter")
        #expect(try await service.memories(of: id).count == 1)  // Replaced, not added.

        // A second rewrite without a template keeps Standup.
        try await service.summarizeAgain(meetingID: id, instruction: "even shorter")
        #expect(await service.jobs.runDueJobs() == 1)
        #expect(summarizer.lastInput.withLock { $0?.template.name } == "Standup")

        // A plain Summarize Again drops the instruction.
        try await service.summarizeAgain(meetingID: id)
        #expect(await service.jobs.runDueJobs() == 1)
        #expect(summarizer.lastInput.withLock { $0?.instruction } == nil)
        #expect(summarizer.lastInput.withLock { $0?.previous } == nil)
    }

    @Test func quickNotesFromTheNotchLandInMyNotes() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let service = try await makeService(vault: vault, summarizer: FakeSummarizer(), clock: TestClock())
        _ = try await service.start()
        #expect(await service.addQuickNote("ask about the budget"))
        #expect(await service.addQuickNote("- already a bullet"))
        #expect(await service.addQuickNote("   ") == false)
        // Kept on disk as typed, so a crash or a failed note write can't lose them.
        let recording = try #require(try await service.store.meetings(status: .recording).last)
        let pending = URL(fileURLWithPath: recording.folder).appending(path: "quicknotes.md")
        #expect(try String(contentsOf: pending, encoding: .utf8) == "- ask about the budget\n- already a bullet\n")
        let stopped = try #require(try await service.stop())
        #expect(!FileManager.default.fileExists(atPath: pending.path))  // In the note now.
        let note = try String(contentsOfFile: try #require(stopped.notePath), encoding: .utf8)
        #expect(note.contains("## My notes\n\n- ask about the budget\n- already a bullet\n"))
        #expect(await service.addQuickNote("after") == false)
    }

    @Test func aDeclinedSummaryIsNotRetried() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let clock = TestClock()
        let service = try await makeService(vault: vault, summarizer: FakeSummarizer(declines: true), clock: clock)
        _ = try await service.start()
        _ = try await service.stop()
        #expect(await service.jobs.runDueJobs() == 1)
        clock.advance(3_600)
        #expect(await service.jobs.runDueJobs() == 0)
        let failed = try #require(try await service.store.jobs(state: .failed).first)
        #expect(failed.attempts == 1)
        #expect(failed.lastError?.contains("declined") == true)
    }

    @Test func aNoteThatCantBeWrittenStillGetsItsSummary() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let clock = TestClock()
        let summarizer = FakeSummarizer()
        let service = try await makeService(vault: vault, summarizer: summarizer, clock: clock)
        let gone = vault.appending(path: "renamed-away").path  // A vault folder that isn't there.
        try await service.config.update { $0.vault.path = gone }

        let (id, _) = try await service.start()
        let stopped = try #require(try await service.stop())
        #expect(stopped.notePath == nil)
        #expect(try await service.store.jobs(state: .queued).count == 1)  // Still queued.
        #expect(!FileManager.default.fileExists(atPath: gone))  // Not re-created.

        summarizer.start()
        #expect(await service.jobs.runDueJobs() == 1)
        let meeting = try #require(try await service.store.meeting(id: id))
        #expect(meeting.summary?.title == "Screen check")  // Kept, though the note couldn't be written.
        #expect(try await service.store.jobs(state: .done).count == 1)
    }

    @Test func withoutAVaultTheNoteStillKeepsYourEdits() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let summarizer = FakeSummarizer()
        let service = try await makeService(vault: vault, summarizer: summarizer, clock: TestClock())
        try await service.config.update { $0.vault.path = nil }
        _ = try await service.start()
        let stopped = try #require(try await service.stop())
        let notePath = try #require(stopped.notePath)
        #expect(notePath.hasSuffix("note.md"))
        let edited = try String(contentsOfFile: notePath, encoding: .utf8)
            .replacingOccurrences(of: "## My notes\n", with: "## My notes\n- ask about budget\n")
        try NoteWriter.write(edited, to: URL(fileURLWithPath: notePath))
        summarizer.start()
        #expect(await service.jobs.runDueJobs() == 1)
        let note = try String(contentsOfFile: notePath, encoding: .utf8)
        #expect(note.contains("- ask about budget") && note.contains("2 lines."))
    }

    @Test func refusesASecondRecordingAtOnce() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let service = try await makeService(vault: vault, summarizer: FakeSummarizer(), clock: TestClock())
        _ = try await service.start()
        await #expect(throws: MeetingServiceError.alreadyRecording) { _ = try await service.start() }
        _ = try await service.stop()
    }
}

@Suite struct MeetingRecoveryTests {
    @Test func savesAMeetingLeftOpenByACrash() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await config.update { [path = vault.path] in $0.vault.path = path }
        let jobs = JobQueue(store: store, events: events)
        // What a crash leaves behind: a meeting still "recording", with the lines stored so far.
        let folder = vault.appending(path: ".mindora-test/meetings/mtg_CRASH")
        try await store.save(StoredMeeting(id: "mtg_CRASH", app: "teams", start: Date(timeIntervalSince1970: 1_800_000_000), folder: folder.path))
        try await store.append(TranscriptSegment(speaker: .me, start: 1, end: 3, text: "Before the crash"), to: "mtg_CRASH")
        try await store.append(TranscriptSegment(speaker: .them, start: 4, end: 9, text: "Still here"), to: "mtg_CRASH")
        let service = MeetingService(
            store: store, config: config, events: events, jobs: jobs, meetingsFolder: folder.deletingLastPathComponent(),
            makeRecorder: { _, _, _, _, _ in fatalError("not recording") }, summarizer: { _, _, _ in throw ChatClientError.unreachable("none") },
            finalizeAudio: { _ in }, audioDuration: { _ in 12 })
        var stream = await events.subscribe().makeAsyncIterator()

        #expect(await service.recoverInterruptedMeetings() == ["mtg_CRASH"])
        let meeting = try #require(try await store.meeting(id: "mtg_CRASH"))
        #expect(meeting.status == .transcribed && meeting.duration == 12)  // The audio's length.
        let note = try String(contentsOfFile: try #require(meeting.notePath), encoding: .utf8)
        #expect(note.contains("Before the crash") && note.contains("Still here"))
        #expect(Set(try await store.jobs(state: .queued).map(\.kind)) == ["summarizeMeeting", "finalizeAudio"])
        var recovered = false
        while let event = await stream.next() {
            if case .meetingRecovered(let id, _) = event { recovered = id == "mtg_CRASH"; break }
        }
        #expect(recovered)
        #expect(await service.recoverInterruptedMeetings().isEmpty)  // Only once.
    }
}
