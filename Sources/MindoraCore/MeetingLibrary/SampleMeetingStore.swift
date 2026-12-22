import Foundation
import Synchronization

/// A `MeetingStore` over `SampleMeetings`, in memory. Recording plays `SampleMeetings.liveScript`,
/// one line every `lineInterval`, so the live view has something to show; stopping turns it into
/// a meeting at the top of the library. No audio, transcription or models are involved.
public final class SampleMeetingStore: MeetingStore {
    private struct State {
        var records: [MeetingDetail]
        var folders: [MeetingFolder] = []
        var live: LiveMeeting?
        var nextCue = 0
        var feed: Task<Void, Never>?
        var subscribers: [UUID: AsyncStream<MeetingStoreEvent>.Continuation] = [:]
        var recordings = 0
        var notes: [String] = []
        var trashed: [(detail: MeetingDetail, at: Date)] = []
    }

    private let state: Mutex<State>
    private let lineInterval: Duration
    private let clock: @Sendable () -> Date

    /// - Parameters:
    ///   - records: the library; the sample meetings by default, `[]` for the empty state.
    ///   - recording: start with a recording already running (previews of the live screens).
    ///   - lineInterval: how often a sample recording hears its next line.
    ///   - clock: the current time; fixed in tests.
    public init(
        records: [MeetingDetail]? = nil, recording: Bool = false, lineInterval: Duration = .seconds(4),
        clock: @escaping @Sendable () -> Date = { .now }
    ) {
        self.clock = clock
        self.lineInterval = lineInterval
        state = Mutex(State(records: records ?? SampleMeetings.records(now: clock())))
        if recording {
            state.withLock { begin(&$0, startedAt: clock().addingTimeInterval(-12 * 60 - 5), cues: 3) }
        }
    }

    deinit {
        state.withLock { state in
            state.feed?.cancel()
            for continuation in state.subscribers.values { continuation.finish() }
        }
    }

    // MARK: MeetingStore

    public func meetings(matching query: MeetingQuery) async throws -> [MeetingOverview] {
        let records = state.withLock { $0.records }
        return query.apply(to: records)
    }

    public func meeting(id: MeetingOverview.ID) async throws -> MeetingDetail? {
        state.withLock { state in state.records.first { $0.id == id } }
    }

    public func setActionItem(_ itemID: MeetingActionItem.ID, done: Bool, inMeeting meetingID: MeetingOverview.ID) async throws {
        let changed = state.withLock { state -> Bool in
            guard let r = state.records.firstIndex(where: { $0.id == meetingID }),
                let i = state.records[r].actionItems.firstIndex(where: { $0.id == itemID })
            else { return false }
            state.records[r].actionItems[i].isDone = done
            return true
        }
        if !changed { throw SampleMeetingStoreError.notFound }
    }

    public func startRecording() async throws {
        let live = state.withLock { state -> LiveMeeting? in
            guard state.live == nil else { return nil }
            begin(&state, startedAt: clock(), cues: 0)
            return state.live
        }
        if let live { send(.live(live)) }
    }

    @discardableResult
    public func stopRecording() async throws -> MeetingOverview? {
        let overview = state.withLock { state -> MeetingOverview? in
            guard let live = state.live else { return nil }
            state.feed?.cancel()
            state.feed = nil
            state.live = nil
            let duration = max(1, clock().timeIntervalSince(live.startedAt))
            let overview = MeetingOverview(
                id: live.id, title: live.title, start: live.startedAt, app: live.app, duration: duration,
                participants: live.participants, slideCount: live.slides.count)
            state.records.insert(
                MeetingDetail(
                    overview: overview,
                    summary: "Mindora writes the summary once the recording is processed.",
                    transcript: live.transcript, slides: live.slides, summaryState: .pending),
                at: 0)
            return overview
        }
        guard let overview else { return nil }
        send(.live(nil))
        send(.libraryChanged)
        return overview
    }

    public func events() -> AsyncStream<MeetingStoreEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: MeetingStoreEvent.self, bufferingPolicy: .bufferingNewest(16))
        let id = UUID()
        let live = state.withLock { state in
            state.subscribers[id] = continuation
            return state.live
        }
        continuation.yield(.live(live))
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { $0.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    public func setRecordingPaused(_ paused: Bool) async throws {
        let live = state.withLock { state -> LiveMeeting? in
            guard state.live != nil else { return nil }
            state.live?.isPaused = paused
            return state.live
        }
        if let live { send(.live(live)) }
    }

    /// No model in the sample: the lines that mention the question's words, cited by number.
    // MARK: My notes: kept while a recording runs.

    public func liveNotes() async -> [String] { state.withLock { $0.live == nil ? [] : $0.notes } }

    public func addLiveNote(_ text: String) async -> Bool {
        state.withLock { state in
            guard state.live != nil else { return false }
            state.notes.append(text)
            return true
        }
    }

    // MARK: Voices: each participant but you is a voice, labelled by their id.

    public func voices(inMeeting meetingID: MeetingOverview.ID) async throws -> [MeetingVoice] {
        guard let record = try await meeting(id: meetingID) else { throw SampleMeetingStoreError.notFound }
        return record.overview.participants.filter { !$0.isMe }.map { person in
            MeetingVoice(
                label: person.id, name: person.name, named: !person.name.hasPrefix("Speaker"), source: "app",
                lines: record.transcript.filter { $0.speakerID == person.id }.count)
        }
    }

    public func renameVoice(_ label: String, to name: String, inMeeting meetingID: MeetingOverview.ID) async throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let found = state.withLock { state -> Bool in
            guard let r = state.records.firstIndex(where: { $0.id == meetingID }),
                let p = state.records[r].overview.participants.firstIndex(where: { $0.id == label })
            else { return false }
            state.records[r].overview.participants[p].name = name
            return true
        }
        guard found else { throw SampleMeetingStoreError.notFound }
        send(.libraryChanged)
    }

    public func mergeVoice(_ label: String, into other: String, inMeeting meetingID: MeetingOverview.ID) async throws {
        guard label != other else { return }
        let found = state.withLock { state -> Bool in
            guard let r = state.records.firstIndex(where: { $0.id == meetingID }),
                state.records[r].overview.participants.contains(where: { $0.id == other })
            else { return false }
            for i in state.records[r].transcript.indices where state.records[r].transcript[i].speakerID == label {
                state.records[r].transcript[i].speakerID = other
            }
            state.records[r].overview.participants.removeAll { $0.id == label }
            return true
        }
        guard found else { throw SampleMeetingStoreError.notFound }
        send(.libraryChanged)
    }

    public func ask(_ question: String, aboutMeeting meetingID: MeetingOverview.ID) async throws -> MeetingAnswer {
        guard let record = try await meeting(id: meetingID) else { throw SampleMeetingStoreError.notFound }
        let words = MeetingAsk.keywords(question).map { MeetingQuery.fold($0) }
        let hits = record.transcript.filter { line in
            let text = MeetingQuery.fold(line.text)
            return words.contains { text.contains($0) }
        }.prefix(3)
        guard !hits.isEmpty else { return MeetingAnswer(text: MeetingAsk.noMatch) }
        let sources = hits.enumerated().map { index, line in
            MeetingAnswer.Source(
                number: index + 1, at: line.start,
                excerpt: "\(record.participant(line.speakerID)?.name ?? "Unknown"): \(line.text)")
        }
        let cites = sources.map { "[\($0.number)]" }.joined(separator: " ")
        return MeetingAnswer(text: "This came up \(sources.count == 1 ? "once" : "\(sources.count) times") in the meeting \(cites).", sources: sources)
    }

    // MARK: Folders

    public func folders() async throws -> [MeetingFolder] {
        state.withLock { state in
            state.folders.map { folder in
                var folder = folder
                folder.meetingCount = state.records.count { $0.overview.folderID == folder.id }
                return folder
            }
        }
    }

    @discardableResult
    public func createFolder(named name: String) async throws -> MeetingFolder {
        guard let clean = StoredMeetingFolder.cleanName(name) else { throw MeetingFolderError.emptyName }
        let folder = state.withLock { state in
            let folder = MeetingFolder(
                id: "fld_" + UUID().uuidString.lowercased(), name: clean, createdAt: clock(),
                sortOrder: (state.folders.map(\.sortOrder).max() ?? -1) + 1)
            state.folders.append(folder)
            return folder
        }
        send(.libraryChanged)
        return folder
    }

    public func renameFolder(_ folderID: MeetingFolder.ID, to name: String) async throws {
        guard let clean = StoredMeetingFolder.cleanName(name) else { throw MeetingFolderError.emptyName }
        try state.withLock { state in
            guard let index = state.folders.firstIndex(where: { $0.id == folderID }) else { throw MeetingFolderError.notFound }
            state.folders[index].name = clean
        }
        send(.libraryChanged)
    }

    public func deleteFolder(_ folderID: MeetingFolder.ID) async throws {
        try state.withLock { state in
            guard let index = state.folders.firstIndex(where: { $0.id == folderID }) else { throw MeetingFolderError.notFound }
            state.folders.remove(at: index)
            for r in state.records.indices where state.records[r].overview.folderID == folderID {
                state.records[r].overview.folderID = nil
            }
        }
        send(.libraryChanged)
    }

    public func moveMeetings(_ meetingIDs: [MeetingOverview.ID], toFolder folderID: MeetingFolder.ID?) async throws {
        let ids = Set(meetingIDs)
        try state.withLock { state in
            if let folderID, !state.folders.contains(where: { $0.id == folderID }) { throw MeetingFolderError.notFound }
            for r in state.records.indices where ids.contains(state.records[r].id) {
                state.records[r].overview.folderID = folderID
            }
        }
        send(.libraryChanged)
    }

    // MARK: Recording simulation

    /// Hears the next scripted line now instead of waiting (tests). Returns false when the script is done
    /// or nothing is recording.
    @discardableResult
    public func advanceLiveScript() -> Bool {
        let live = state.withLock { state -> LiveMeeting? in hear(&state) ? state.live : nil }
        if let live { send(.live(live)) }
        return live != nil
    }

    private func begin(_ state: inout State, startedAt: Date, cues: Int) {
        state.recordings += 1
        state.nextCue = 0
        state.live = LiveMeeting(
            id: "mtg_live_\(Int(startedAt.timeIntervalSince1970))_\(state.recordings)", title: "Export sheet review",
            app: .teams, startedAt: startedAt, participants: SampleMeetings.liveParticipants)
        for _ in 0..<cues { _ = hear(&state) }
        let interval = lineInterval
        state.feed = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self, self.advanceLiveScript() else { return }
            }
        }
    }

    /// Adds the next cue to the live meeting, timed from its start.
    private func hear(_ state: inout State) -> Bool {
        guard var live = state.live, state.nextCue < SampleMeetings.liveScript.count else { return false }
        let cue = SampleMeetings.liveScript[state.nextCue]
        // Before the recording's own clock catches up (a preview that starts mid-meeting), space lines out.
        let elapsed = max(clock().timeIntervalSince(live.startedAt), Double(state.nextCue) * 9)
        if var slide = cue.slide {
            slide.shownAt = max(0, elapsed - 1)
            live.slides.append(slide)
        }
        live.transcript.append(TranscriptLine(id: "\(live.id)-\(state.nextCue)", speakerID: cue.speaker.id, start: elapsed, text: cue.text))
        state.nextCue += 1
        state.live = live
        return true
    }

    // MARK: Trash (B5)

    public func trashedMeetings() async throws -> [TrashedMeeting] {
        state.withLock { state in
            state.trashed.sorted { $0.at > $1.at }.map {
                TrashedMeeting(
                    id: $0.detail.id, title: $0.detail.overview.title, start: $0.detail.overview.start, duration: $0.detail.overview.duration,
                    trashedAt: $0.at, keepsRecording: $0.detail.recordingURL != nil)
            }
        }
    }

    public func trash(_ meetingID: MeetingOverview.ID) async throws {
        let now = clock()
        try state.withLock { state in
            guard let index = state.records.firstIndex(where: { $0.id == meetingID }) else { throw SampleMeetingStoreError.notFound }
            state.trashed.append((state.records.remove(at: index), now))
        }
        send(.libraryChanged)
    }

    public func restore(_ meetingID: MeetingOverview.ID) async throws {
        try state.withLock { state in
            guard let index = state.trashed.firstIndex(where: { $0.detail.id == meetingID }) else { throw SampleMeetingStoreError.notFound }
            state.records.append(state.trashed.remove(at: index).detail)
        }
        send(.libraryChanged)
    }

    @discardableResult
    public func emptyTrash() async throws -> Int {
        let count = state.withLock { state in
            defer { state.trashed.removeAll() }
            return state.trashed.count
        }
        send(.libraryChanged)
        return count
    }

    public func summaryTemplates() async -> [String] { MeetingTemplate.builtIn.map(\.name) }

    public func rewrite(_ meetingID: MeetingOverview.ID, template: String?, instruction: String?) async throws {}

    private func send(_ event: MeetingStoreEvent) {
        let subscribers = state.withLock { Array($0.subscribers.values) }
        for continuation in subscribers { continuation.yield(event) }
    }
}

public enum SampleMeetingStoreError: Error, Sendable {
    case notFound
}
