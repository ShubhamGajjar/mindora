import Foundation
import MindoraCore
import Observation
import Synchronization

/// What the live view needs from the menu's recording controller, read on the main actor.
nonisolated struct RecorderSnapshot: Sendable, Equatable {
    var meetingID: String?
    /// When the recording started; nil when nothing is recording.
    var startedAt: Date?
    var isPaused: Bool
    var transcript: [TranscriptSegment]
    var slideCount: Int
    /// The app recordings tap by default, for the title until the meeting row is read.
    var app: String
    /// What's wrong with the capture now, for the banner (UI3).
    var problem: CaptureProblem?

    @MainActor init(_ recorder: MeetingModel) {
        if case .recording(let since) = recorder.phase {
            startedAt = since
        } else {
            startedAt = nil
        }
        meetingID = recorder.meetingID
        isPaused = recorder.isPaused
        transcript = recorder.transcript
        slideCount = recorder.slideCount
        app = recorder.recordingCallAppID ?? "other"
        problem = recorder.captureProblem
    }

    init(meetingID: String?, startedAt: Date?, isPaused: Bool = false, transcript: [TranscriptSegment] = [], slideCount: Int = 0, app: String = "teams") {
        self.meetingID = meetingID
        self.startedAt = startedAt
        self.isPaused = isPaused
        self.transcript = transcript
        self.slideCount = slideCount
        self.app = app
    }
}

/// The main window's meetings over Mindora's real data (README: "Main window"): the library and
/// details from the database and notes (`StoredMeetingLibrary`), and recording through the menu's
/// `MeetingModel`, so the menu, the notch and the window always agree on what's recording.
nonisolated public final class LiveMeetingStore: MeetingStore {
    private struct State {
        var live: LiveMeeting?
        /// The recording the cached title and slides belong to.
        var recordingID: String?
        var info: (title: String, app: String, attendees: [String])?
        /// The recorder's latest snapshot while recording, to redraw the live row when its info changes.
        var snapshot: RecorderSnapshot?
        var slides: [CapturedSlide] = []
        var slideCount = 0
        var subscribers: [UUID: AsyncStream<MeetingStoreEvent>.Continuation] = [:]
        var watchers: [UUID: Task<Void, Never>] = [:]
        /// `live` is behind `snapshot`: changes came while nobody watched (Q3).
        var stale = false
    }

    public let library: StoredMeetingLibrary
    private let recorder: MeetingModel?
    private let state = Mutex(State())
    private let following = Mutex<Task<Void, Never>?>(nil)
    /// Re-reads the recording's title and attendees whenever the library changes (a rename, new
    /// attendees, a calendar event linked after the start).
    private let watchingLibrary = Mutex<Task<Void, Never>?>(nil)

    /// - Parameters:
    ///   - library: the database and notes, through `MeetingService`.
    ///   - recorder: the menu's recording controller; nil for a read-only store (tests).
    @MainActor public init(library: StoredMeetingLibrary, recorder: MeetingModel?) {
        self.library = library
        self.recorder = recorder
        if let recorder {
            following.withLock { $0 = Self.follow(recorder, into: self) }
            let changes = library.changes()
            watchingLibrary.withLock {
                $0 = Task { [weak self] in
                    for await _ in changes { await self?.refreshInfo() }
                }
            }
        }
    }

    deinit {
        following.withLock { $0?.cancel() }
        watchingLibrary.withLock { $0?.cancel() }
        state.withLock { state in
            for task in state.watchers.values { task.cancel() }
            for continuation in state.subscribers.values { continuation.finish() }
        }
    }

    // MARK: MeetingStore

    public func meetings(matching query: MeetingQuery) async throws -> [MeetingOverview] {
        try await library.meetings(matching: query)
    }

    public func meeting(id: MeetingOverview.ID) async throws -> MeetingDetail? {
        try await library.meeting(id: id)
    }

    public func setActionItem(_ itemID: MeetingActionItem.ID, done: Bool, inMeeting meetingID: MeetingOverview.ID) async throws {
        try await library.setActionItem(itemID, done: done, inMeeting: meetingID)
    }

    public func ask(_ question: String, aboutMeeting meetingID: MeetingOverview.ID) async throws -> MeetingAnswer {
        try await library.ask(question, aboutMeeting: meetingID)
    }

    public func voices(inMeeting meetingID: MeetingOverview.ID) async throws -> [MeetingVoice] {
        try await library.voices(inMeeting: meetingID)
    }

    public func liveNotes() async -> [String] { await library.service.quickNotes() }

    public func addLiveNote(_ text: String) async -> Bool {
        guard let recorder else { return false }
        return await recorder.addQuickNote(text)
    }

    public func renameVoice(_ label: String, to name: String, inMeeting meetingID: MeetingOverview.ID) async throws {
        try await library.renameVoice(label, to: name, inMeeting: meetingID)
    }

    public func mergeVoice(_ label: String, into other: String, inMeeting meetingID: MeetingOverview.ID) async throws {
        try await library.mergeVoice(label, into: other, inMeeting: meetingID)
    }

    // Trash and rewriting (B5).
    public func trashedMeetings() async throws -> [TrashedMeeting] { try await library.trashedMeetings() }
    public func trash(_ meetingID: MeetingOverview.ID) async throws { try await library.trash(meetingID) }
    public func restore(_ meetingID: MeetingOverview.ID) async throws { try await library.restore(meetingID) }
    @discardableResult
    public func emptyTrash() async throws -> Int { try await library.emptyTrash() }
    public func summaryTemplates() async -> [String] { await library.summaryTemplates() }
    public func rewrite(_ meetingID: MeetingOverview.ID, template: String?, instruction: String?) async throws {
        try await library.rewrite(meetingID, template: template, instruction: instruction)
    }

    // Folder changes reach the window through `library.changes()`, as `.libraryChanged`.
    public func folders() async throws -> [MeetingFolder] { try await library.folders() }

    @discardableResult
    public func createFolder(named name: String) async throws -> MeetingFolder { try await library.createFolder(named: name) }

    public func renameFolder(_ folderID: MeetingFolder.ID, to name: String) async throws {
        try await library.renameFolder(folderID, to: name)
    }

    public func deleteFolder(_ folderID: MeetingFolder.ID) async throws { try await library.deleteFolder(folderID) }

    public func moveMeetings(_ meetingIDs: [MeetingOverview.ID], toFolder folderID: MeetingFolder.ID?) async throws {
        try await library.moveMeetings(meetingIDs, toFolder: folderID)
    }

    public func startRecording() async throws {
        guard let recorder else { throw MeetingStoreError.unavailable("Recording isn't available here.") }
        if let problem = await Self.start(recorder) { throw MeetingStoreError.unavailable(problem) }
    }

    @discardableResult
    public func stopRecording() async throws -> MeetingOverview? {
        guard let recorder, let id = try await Self.stop(recorder) else { return nil }
        return try await library.overview(id: id)
    }

    public func setRecordingPaused(_ paused: Bool) async throws {
        guard let recorder else { return }
        await Self.setPaused(recorder, paused)
    }

    public func events() -> AsyncStream<MeetingStoreEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: MeetingStoreEvent.self, bufferingPolicy: .bufferingNewest(32))
        let id = UUID()
        let changes = library.changes()
        let watcher = Task {
            for await _ in changes { continuation.yield(.libraryChanged) }
        }
        let live = state.withLock { state in
            state.subscribers[id] = continuation
            state.watchers[id] = watcher
            // Brought up to date first if it changed while nobody watched (Q3).
            if state.stale, let snapshot = state.snapshot, let recording = state.recordingID, let startedAt = snapshot.startedAt {
                _ = Self.render(&state, snapshot, id: recording, startedAt: startedAt)
            }
            return state.live
        }
        continuation.yield(.live(live))
        continuation.onTermination = { [weak self] _ in
            let task = self?.state.withLock { state -> Task<Void, Never>? in
                state.subscribers.removeValue(forKey: id)
                return state.watchers.removeValue(forKey: id)
            }
            (task ?? watcher).cancel()
        }
        return stream
    }

    // MARK: Following the recorder

    /// Watches the recorder on the main actor and turns each change into a `.live` event.
    @MainActor private static func follow(_ recorder: MeetingModel, into store: LiveMeetingStore) -> Task<Void, Never> {
        Task { @MainActor [weak store] in
            for await snapshot in Observations({ RecorderSnapshot(recorder) }) {
                guard let store else { return }
                await store.apply(snapshot)
            }
        }
    }

    /// Updates the live meeting from the recorder. When a recording ends, the live row goes and
    /// the library reloads (the meeting is now in it). Internal for tests.
    func apply(_ snapshot: RecorderSnapshot) async {
        guard let startedAt = snapshot.startedAt, let id = snapshot.meetingID else {
            let ended = state.withLock { state -> Bool in
                defer {
                    state.live = nil
                    state.recordingID = nil
                    state.info = nil
                    state.snapshot = nil
                    state.slides = []
                    state.slideCount = 0
                }
                return state.live != nil
            }
            if ended {
                send(.live(nil))
                send(.libraryChanged)
            }
            return
        }
        let (known, knownSlides) = state.withLock { ($0.recordingID == id && $0.info != nil, $0.recordingID == id ? $0.slideCount : -1) }
        // Read once per recording here; later changes come through `refreshInfo`, so a cached
        // value is never written back over a fresher one.
        let info = known ? nil : await library.recordingInfo(id: id)
        var slides: [CapturedSlide]?
        if knownSlides != snapshot.slideCount { slides = await library.capturedSlides(of: id) }
        let live = state.withLock { state -> LiveMeeting? in
            if state.recordingID != id {
                // A new recording: nothing of the last one's may show (title, attendees, slides).
                state.recordingID = id
                state.info = nil
                state.slides = []
                state.slideCount = 0
            }
            if let info { state.info = info }
            if let slides {
                state.slides = slides
                state.slideCount = snapshot.slideCount
            }
            state.snapshot = snapshot
            // Nobody watching (the window is closed): kept for the next subscriber instead of mapping
            // the whole transcript on every caption (Q3).
            guard !state.subscribers.isEmpty else {
                state.stale = true
                return nil
            }
            return Self.render(&state, snapshot, id: id, startedAt: startedAt)
        }
        if let live { send(.live(live)) }
    }

    /// Re-reads the recording's title, app and attendees, and redraws the live row if they
    /// changed. Internal for tests.
    func refreshInfo() async {
        guard let id = state.withLock({ $0.live == nil ? nil : $0.recordingID }) else { return }
        guard let info = await library.recordingInfo(id: id) else { return }
        let live = state.withLock { state -> LiveMeeting? in
            guard state.recordingID == id, state.live != nil, let snapshot = state.snapshot, let startedAt = snapshot.startedAt else {
                return nil
            }
            if let old = state.info, old.title == info.title, old.app == info.app, old.attendees == info.attendees { return nil }
            state.info = info
            return Self.render(&state, snapshot, id: id, startedAt: startedAt)
        }
        if let live { send(.live(live)) }
    }

    /// The live row from what's known about the recording; stored as the current one.
    @discardableResult
    private static func render(_ state: inout State, _ snapshot: RecorderSnapshot, id: String, startedAt: Date) -> LiveMeeting {
        let live = MeetingLibraryMapping.live(
            id: id, title: state.info?.title ?? (snapshot.app == "other" ? "Recording" : "\(MeetingNote.appName(snapshot.app)) call"), app: state.info?.app ?? snapshot.app,
            startedAt: startedAt, isPaused: snapshot.isPaused, segments: snapshot.transcript, slides: state.slides,
            attendees: state.info?.attendees ?? [], problem: snapshot.problem)
        state.live = live
        state.stale = false
        return live
    }

    private func send(_ event: MeetingStoreEvent) {
        let subscribers = state.withLock { Array($0.subscribers.values) }
        for continuation in subscribers { continuation.yield(event) }
    }

    // MARK: Recorder calls, on the main actor

    /// Starts through the menu's controller; returns why it didn't, if it didn't.
    @MainActor private static func start(_ recorder: MeetingModel) async -> String? {
        guard !recorder.isRecording else { return nil }
        if recorder.phase == .finishing { return finishingMessage }
        await recorder.start()
        if recorder.isRecording { return nil }
        if let pending = recorder.pendingPermission, pending.kind == .microphone { return MeetingModel.microphoneOff }
        if case .failed(let reason) = recorder.phase { return reason }
        if recorder.phase == .finishing { return finishingMessage }
        // Another start (the menu's, the notch's) is under way: that recording is about to show.
        if recorder.isStarting { return nil }
        return "Mindora couldn't start recording. Check Settings → Permissions, then try again."
    }

    /// Why Record does nothing while the last meeting is still being saved.
    static let finishingMessage = "The last meeting is still saving; try again in a moment."

    /// Stops through the menu's controller; returns the meeting that was recording. Throws when the
    /// meeting couldn't be saved, or when the recorder is still recording after the attempt.
    @MainActor private static func stop(_ recorder: MeetingModel) async throws -> String? {
        guard recorder.isRecording, let id = recorder.meetingID else { return nil }
        await recorder.stop()
        if case .failed(let reason) = recorder.phase { throw MeetingStoreError.unavailable(reason) }
        if recorder.isRecording {
            throw MeetingStoreError.unavailable("Mindora couldn't save the meeting, so it's still recording.")
        }
        return id
    }

    @MainActor private static func setPaused(_ recorder: MeetingModel, _ paused: Bool) async {
        await recorder.setPaused(paused)
    }
}
