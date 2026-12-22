import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// A switch the test flips: whether dictation is listening.
final class Flag: Sendable {
    private let value = Mutex(false)
    var isOn: Bool { value.withLock { $0 } }
    func set(_ on: Bool) { value.withLock { $0 = on } }
}

/// R3: background speech jobs (speakers, the after-call transcription) wait while a meeting
/// records or dictation runs, without using an attempt, and run once live speech is done.
@Suite struct SpeechDeferralTests {
    struct Fixture {
        let service: MeetingService
        let clock: TestClock
        let dictating: Flag
        let diarized: CallCounter
        let transcribed: CallCounter
    }

    func makeFixture(vault: URL) async throws -> Fixture {
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await config.update { [path = vault.path] in $0.vault.path = path }
        let clock = TestClock()
        let jobs = JobQueue(store: store, events: events, clock: { clock.date })
        let (diarized, transcribed) = (CallCounter(), CallCounter())
        let dictating = Flag()
        let service = MeetingService(
            store: store, config: config, events: events, jobs: jobs,
            meetingsFolder: vault.appending(path: ".mindora-test/meetings"),
            makeRecorder: { config, _, folder, store, events in
                MeetingRecorder(
                    app: config.meetings.app, meetingsFolder: folder,
                    me: ScriptedSource([]),
                    them: ScriptedSource([AudioChunk(samples: [1] + Array(repeating: 0, count: 47_999), hostTime: 100)]),
                    transcriber: { ScriptedTranscriber(words: [1: "Can everyone see my screen?"]) },
                    clock: { 100 }, store: store, events: events)
            },
            summarizer: { _, _, _ in throw ChatClientError.unreachable("none") },
            transcribeRecording: { _, _ in
                transcribed.add()
                return [TranscriptSegment(speaker: .them, start: 0, end: 3, text: "Can everyone see my screen?")]
            },
            diarize: { _, _ in
                diarized.add()
                return Diarization(turns: [VoiceTurn(label: "S1", start: 0, end: 3)], embeddings: [:])
            },
            speechBusy: { dictating.isOn })
        await service.registerJobs()
        return Fixture(service: service, clock: clock, dictating: dictating, diarized: diarized, transcribed: transcribed)
    }

    @Test func theSpeakerJobWaitsWhileTheNextMeetingRecords() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let fixture = try await makeFixture(vault: vault)
        let service = fixture.service
        _ = try await service.start()
        _ = try await service.stop()
        let speakers = try #require(try await service.store.jobs(kind: MeetingService.identifySpeakersJob).first?.id)

        _ = try await service.start()  // The next meeting starts at once.
        _ = await service.jobs.runDueJobs()
        var job = try #require(try await service.store.jobs().first { $0.id == speakers })
        #expect(job.state == .queued)
        #expect(job.attempts == 0)  // Not counted.
        #expect(job.runAfter == fixture.clock.date.addingTimeInterval(MeetingService.speechDeferral))
        #expect(fixture.diarized.value == 0)

        _ = try await service.stop()
        fixture.clock.advance(MeetingService.speechDeferral)
        _ = await service.jobs.runDueJobs()
        job = try #require(try await service.store.jobs().first { $0.id == speakers })
        #expect(job.state == .done && job.attempts == 1)
        #expect(fixture.diarized.value == 2)  // Both meetings' speakers, once live speech was done.
    }

    @Test func theTranscriptionJobWaitsWhileDictating() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let fixture = try await makeFixture(vault: vault)
        let service = fixture.service
        try await service.config.update { $0.meetings.transcription = .afterCall }
        _ = try await service.start()
        _ = try await service.stop()
        #expect(try await service.store.jobs(state: .queued).map(\.kind) == [MeetingService.transcribeJob])

        fixture.dictating.set(true)
        #expect(await service.jobs.runDueJobs() == 1)
        var job = try #require(try await service.store.jobs(kind: MeetingService.transcribeJob).first)
        #expect(job.state == .queued && job.attempts == 0)
        #expect(fixture.transcribed.value == 0)

        fixture.dictating.set(false)
        fixture.clock.advance(MeetingService.speechDeferral)
        #expect(await service.jobs.runDueJobs() == 1)
        job = try #require(try await service.store.jobs(kind: MeetingService.transcribeJob).first)
        #expect(job.state == .done && job.attempts == 1)
        #expect(fixture.transcribed.value == 1)
    }

    @Test func otherJobsDontWait() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let fixture = try await makeFixture(vault: vault)
        let service = fixture.service
        _ = try await service.start()
        _ = try await service.stop()
        _ = try await service.start()
        _ = await service.jobs.runDueJobs()
        // The summary isn't a speech job: it ran (and failed for want of a model), using an attempt.
        let summary = try #require(try await service.store.jobs(kind: MeetingService.summarizeJob).first)
        #expect(summary.attempts == 1)
        _ = try await service.stop()
    }
}
