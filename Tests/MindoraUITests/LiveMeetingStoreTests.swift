import Foundation
import MindoraCore
import Synchronization
import Testing
@testable import MindoraUI

/// Plays back fixed chunks, then ends (a copy of the core tests' fake: test targets don't share code).
nonisolated final class UIScriptedSource: AudioSource, @unchecked Sendable {
    let chunks: [AudioChunk]
    init(_ chunks: [AudioChunk]) { self.chunks = chunks }

    func start(recording: URL?) throws -> AsyncStream<AudioChunk> {
        AsyncStream { continuation in
            for chunk in chunks { continuation.yield(chunk) }
            continuation.finish()
        }
    }

    func stop() {}
    func setPaused(_ paused: Bool) {}
}

/// "Transcribes" each chunk as the text its first sample stands for.
nonisolated struct UIScriptedTranscriber: SpeechTranscriber {
    let words: [Float: String]

    func transcribe(_ chunks: AsyncStream<AudioChunk>, speaker: Speaker, origin: Double) -> AsyncStream<TranscriptSegment> {
        AsyncStream { continuation in
            Task {
                for await chunk in chunks {
                    let start = chunk.hostTime - origin
                    continuation.yield(TranscriptSegment(
                        speaker: speaker, start: start, end: start + chunk.duration, text: words[chunk.samples.first ?? 0] ?? "?"))
                }
                continuation.finish()
            }
        }
    }
}

/// Collects a store's events so tests can wait for one.
@MainActor final class EventLog {
    private(set) var events: [MeetingStoreEvent] = []
    private var task: Task<Void, Never>?

    init(_ store: any MeetingStore) {
        let stream = store.events()
        task = Task { [weak self] in
            for await event in stream { self?.events.append(event) }
        }
    }

    deinit { task?.cancel() }

    func wait(_ condition: ([MeetingStoreEvent]) -> Bool) async -> Bool {
        for _ in 0..<400 {
            if condition(events) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition(events)
    }

    var lastLive: LiveMeeting?? {
        for event in events.reversed() { if case .live(let live) = event { return .some(live) } }
        return nil
    }
}

@MainActor
@Suite("Live meeting store")
struct LiveMeetingStoreTests {
    let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-ui-\(UUID().uuidString)")

    func service(recording: Bool = false) async throws -> MeetingService {
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await config.update { [path = vault.path] in $0.vault.path = path }
        return MeetingService(
            store: store, config: config, events: events, jobs: JobQueue(store: store, events: events),
            meetingsFolder: vault.appending(path: ".mindora-test/meetings"),
            makeRecorder: { config, _, folder, store, events in
                MeetingRecorder(
                    app: config.meetings.app, meetingsFolder: folder,
                    me: UIScriptedSource([AudioChunk(samples: [2] + Array(repeating: 0, count: 15_999), hostTime: 103)]),
                    them: UIScriptedSource([AudioChunk(samples: [1] + Array(repeating: 0, count: 31_999), hostTime: 100)]),
                    transcriber: { UIScriptedTranscriber(words: [1: "Review ko Thursday pe shift karte hain.", 2: "Theek hai."]) },
                    clock: { 100 }, store: store, events: events)
            },
            summarizer: { _, _, _ in throw ChatClientError.unreachable("none") })
    }

    @Test func snapshotsBecomeLiveEventsAndEndingReloadsTheLibrary() async throws {
        defer { try? FileManager.default.removeItem(at: vault) }
        let service = try await service()
        try await service.store.save(StoredMeeting(
            id: "mtg_LIVE", app: "teams", title: "Weekly sync", start: Date(), status: .recording, folder: vault.path,
            attendees: ["Priya Sharma"]))
        let store = LiveMeetingStore(library: StoredMeetingLibrary(service: service), recorder: nil)
        let log = EventLog(store)
        #expect(await log.wait { $0.first == .live(nil) })

        let started = Date(timeIntervalSinceNow: -30)
        await store.apply(RecorderSnapshot(
            meetingID: "mtg_LIVE", startedAt: started, isPaused: true,
            transcript: [TranscriptSegment(speaker: .them, start: 3, end: 5, text: "Hello", name: "Arjun Mehta")]))
        #expect(await log.wait { _ in log.lastLive??.id == "mtg_LIVE" })
        let live = try #require(log.lastLive ?? nil)
        #expect(live.title == "Weekly sync" && live.isPaused && live.startedAt == started)
        #expect(live.participants.map(\.name) == ["Priya Sharma", "Arjun Mehta", "You"])
        #expect(live.transcript.map(\.text) == ["Hello"])

        await store.apply(RecorderSnapshot(meetingID: nil, startedAt: nil))
        #expect(await log.wait { events in
            guard let end = events.lastIndex(of: .live(nil)), end > 0 else { return false }
            return events[end...].contains(.libraryChanged)
        })
    }

    @Test func aNewRecordingDropsTheLastOnesTitleAndAttendees() async throws {
        defer { try? FileManager.default.removeItem(at: vault) }
        let service = try await service()
        try await service.store.save(StoredMeeting(
            id: "mtg_A", app: "teams", title: "Weekly sync", start: Date(), status: .recording, folder: vault.path,
            attendees: ["Priya Sharma"]))
        let store = LiveMeetingStore(library: StoredMeetingLibrary(service: service), recorder: nil)
        let log = EventLog(store)
        await store.apply(RecorderSnapshot(meetingID: "mtg_A", startedAt: Date()))
        #expect(await log.wait { _ in log.lastLive??.title == "Weekly sync" })
        // Straight into the next one, whose row isn't readable yet.
        await store.apply(RecorderSnapshot(meetingID: "mtg_B", startedAt: Date()))
        #expect(await log.wait { _ in log.lastLive??.id == "mtg_B" })
        let live = try #require(log.lastLive ?? nil)
        #expect(live.title == "Teams call")
        #expect(!live.participants.map(\.name).contains("Priya Sharma"))
    }

    @Test func renamesAndAttendeesReachTheLiveMeeting() async throws {
        defer { try? FileManager.default.removeItem(at: vault) }
        let service = try await service()
        var meeting = StoredMeeting(
            id: "mtg_LIVE", app: "teams", title: "Teams call", start: Date(), status: .recording, folder: vault.path)
        try await service.store.save(meeting)
        let store = LiveMeetingStore(library: StoredMeetingLibrary(service: service), recorder: nil)
        let log = EventLog(store)
        let snapshot = RecorderSnapshot(meetingID: "mtg_LIVE", startedAt: Date())
        await store.apply(snapshot)
        #expect(await log.wait { _ in log.lastLive??.id == "mtg_LIVE" })

        meeting.title = "Design review"
        meeting.attendees = ["Priya Sharma"]
        try await service.store.save(meeting)
        await store.refreshInfo()
        #expect(await log.wait { _ in log.lastLive??.title == "Design review" })
        #expect((log.lastLive ?? nil)?.participants.map(\.name).contains("Priya Sharma") == true)
        // Later snapshots keep the fresh info rather than an older copy.
        await store.apply(snapshot)
        #expect((log.lastLive ?? nil)?.title == "Design review")
    }

    @Test func recordingWhileTheLastMeetingSavesSaysSo() async throws {
        defer { try? FileManager.default.removeItem(at: vault) }
        let service = try await service()
        let recorder = MeetingModel(service: service)
        let store = LiveMeetingStore(library: StoredMeetingLibrary(service: service), recorder: recorder)
        try await store.startRecording()
        let stopping = Task { await recorder.stop() }
        while recorder.phase != .finishing { await Task.yield() }
        let error = await #expect(throws: MeetingStoreError.self) { try await store.startRecording() }
        #expect(error?.errorDescription == LiveMeetingStore.finishingMessage)
        await stopping.value
    }

    @Test func databaseChangesReachTheWindow() async throws {
        defer { try? FileManager.default.removeItem(at: vault) }
        let service = try await service()
        let store = LiveMeetingStore(library: StoredMeetingLibrary(service: service), recorder: nil)
        let log = EventLog(store)
        #expect(await log.wait { !$0.isEmpty })
        _ = try await service.importMeeting(ImportedMeeting(
            title: "Imported sync", start: Date(), lines: [TranscriptSegment(speaker: .me, start: 1, end: 2, text: "Hi")],
            summary: "Done.", source: "test", sourceID: "1"))
        #expect(await log.wait { $0.contains(.libraryChanged) })
        #expect(try await store.meetings(matching: MeetingQuery()).map(\.title) == ["Imported sync"])
    }

    @Test func recordingGoesThroughTheMenusController() async throws {
        defer { try? FileManager.default.removeItem(at: vault) }
        let service = try await service()
        let recorder = MeetingModel(service: service)
        let store = LiveMeetingStore(library: StoredMeetingLibrary(service: service), recorder: recorder)
        let log = EventLog(store)

        try await store.startRecording()
        #expect(recorder.isRecording)  // The menu and notch see the same recording.
        #expect(await log.wait { _ in (log.lastLive ?? nil)?.transcript.isEmpty == false })
        #expect((log.lastLive ?? nil)?.id == recorder.meetingID)

        try await store.setRecordingPaused(true)
        #expect(recorder.isPaused)
        #expect(await log.wait { _ in (log.lastLive ?? nil)?.isPaused == true })
        try await store.setRecordingPaused(false)

        let finished = try #require(try await store.stopRecording())
        #expect(!recorder.isRecording)
        #expect(finished.id == recorder.meetingID)
        #expect(await log.wait { _ in log.lastLive == .some(nil) })
        let detail = try #require(try await store.meeting(id: finished.id))
        #expect(detail.transcript.map(\.text).contains("Review ko Thursday pe shift karte hain."))
        #expect(detail.summaryState == .pending)
        #expect(try await store.stopRecording() == nil)  // Nothing records now.
    }

    @Test func askShowsBusyThenTheAnswer() async throws {
        let store = SampleMeetingStore(lineInterval: .seconds(3_600))
        let detail = MeetingDetailModel(id: SampleMeetings.weeklySyncID, store: store)
        await detail.load()
        detail.question = "When is the review?"
        detail.ask()
        #expect(detail.isAsking)
        for _ in 0..<200 where detail.isAsking { try? await Task.sleep(for: .milliseconds(5)) }
        let exchange = try #require(detail.exchanges.last)
        #expect(exchange.question == "When is the review?")
        let answer = try #require(exchange.answer)
        #expect(!answer.sources.isEmpty)
        // A source jumps to its moment in the transcript.
        detail.jump(toTime: answer.sources[0].at)
        #expect(detail.highlightedLineID != nil)
        detail.dismiss(exchange.id)
        #expect(detail.exchanges.isEmpty)
    }

    @Test func askFailuresReadPlainly() async throws {
        defer { try? FileManager.default.removeItem(at: vault) }
        let service = try await service()
        let id = try await service.importMeeting(ImportedMeeting(
            title: "Sync", start: Date(), lines: [TranscriptSegment(speaker: .me, start: 1, end: 2, text: "Budget")],
            summary: "Budget.", source: "test", sourceID: "2"))
        let store = LiveMeetingStore(library: StoredMeetingLibrary(service: service), recorder: nil)
        let detail = MeetingDetailModel(id: id, store: store)
        await detail.load()
        detail.question = "Budget?"
        detail.ask()
        for _ in 0..<200 where detail.isAsking { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(detail.exchanges.last?.failure == "Mindora has no model to answer with.")
    }
}
