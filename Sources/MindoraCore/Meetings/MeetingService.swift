import Foundation
import Logging
import Synchronization

public enum MeetingServiceError: Error, Equatable, CustomStringConvertible {
    case alreadyRecording

    public var description: String {
        switch self {
        case .alreadyRecording: "A meeting is already being recorded."
        }
    }
}

/// The meeting workflow on top of the store and job queue: record, save the
/// transcript note right away, then summarize in a durable job that keeps retrying
/// until a model server answers.
public actor MeetingService {
    public static let summarizeJob = "summarizeMeeting"

    /// The meetings whose summary is queued or being written now, by ID (D6).
    /// Both kinds count, imported meetings' too, and a payload with a template or an instruction
    /// is read for its meeting (D6 review).
    public func pendingSummaryIDs() async -> Set<String> {
        var ids = Set<String>()
        for kind in [Self.summarizeJob, Self.summarizeImportedJob] {
            for state in [StoredJob.State.queued, .running] {
                for job in (try? await store.jobs(kind: kind, state: state)) ?? [] {
                    ids.insert(SummaryRequest(payload: job.payload).id)
                }
            }
        }
        return ids
    }
    /// The same work for an imported meeting, run in the background lane (Q4).
    public static let summarizeImportedJob = "summarizeImported"
    /// Converts a stopped meeting's crash-safe tracks to compact audio (M1.2).
    public static let finalizeAudioJob = "finalizeAudio"
    /// Converts a meeting's folder of tracks; given by the platform (AAC on macOS).
    public typealias AudioFinalizing = @Sendable (_ folder: URL) async throws -> Void
    /// A meeting's recorded length in seconds, from its audio; nil without audio.
    public typealias AudioDuration = @Sendable (_ folder: URL) async -> Double?
    /// Transcribes a meeting's saved audio, for meetings transcribed after the call (M1.3).
    public static let transcribeJob = "transcribeMeeting"
    public typealias RecordingTranscriber = @Sendable (_ folder: URL, _ config: MindoraConfig) async throws -> [TranscriptSegment]
    /// Names the Them track's voices after a meeting (M1.4).
    public static let identifySpeakersJob = "identifySpeakers"
    /// Diarizes a meeting's Them track; given by the platform (FluidAudio on macOS).
    public typealias Diarizing = @Sendable (_ folder: URL, _ speakers: SpeakerCount) async throws -> Diarization
    /// The call app's speaking marks, saved beside the audio while recording.
    public static let speakingMarksFile = "speaking.json"
    /// Romanizes the lines still in Devanagari or Gujarati script once a local model answers (M1.3).
    public static let romanizeJob = "romanizeMeeting"
    /// Mixes the tracks into one recording for the note's player (`recording.m4a`).
    public static let embedRecordingJob = "embedRecording"
    public static let recordingFile = "recording.m4a"
    /// Mixes a meeting's tracks into one file; given by the platform (AVFoundation on macOS).
    public typealias AudioMixing = @Sendable (_ folder: URL, _ output: URL) async throws -> Void
    /// Seconds a line may wait for its romanization during a meeting before it's kept as is (the job converts it later).
    public static let liveRomanizeTimeout: Double = 6
    /// Seconds a background speech job waits while live speech runs before it checks again (R3).
    public static let speechDeferral: TimeInterval = 60

    /// Builds a recorder from the platform's audio sources, wired to the store and events.
    /// `captureApp` is the app whose audio to tap ("teams", "zoom", "browser"…).
    public typealias RecorderFactory = @Sendable (
        _ config: MindoraConfig, _ captureApp: String, _ meetingsFolder: URL, _ store: Store, _ events: EventBus
    ) -> MeetingRecorder
    /// Produces a summary and names the model that wrote it. Throws while no model is reachable.
    public typealias Summarizer = @Sendable (
        _ input: MeetingSummarizer.Input, _ meeting: StoredMeeting, _ config: MindoraConfig
    ) async throws -> (summary: MeetingSummary, model: String)

    /// What a summary job was asked for (M1.6). Queued as JSON; a bare meeting ID, as queued
    /// before M1.6, means just the meeting.
    public struct SummaryRequest: Codable, Sendable, Equatable {
        public var id: String
        public var template: String?
        public var instruction: String?

        public init(id: String, template: String? = nil, instruction: String? = nil) {
            self.id = id
            self.template = template
            self.instruction = instruction
        }

        public init(payload: String) {
            if payload.hasPrefix("{"), let data = payload.data(using: .utf8), let request = try? JSONDecoder().decode(Self.self, from: data) {
                self = request
            } else {
                self.init(id: payload)
            }
        }

        public var payload: String {
            guard template != nil || instruction != nil, let data = try? JSONEncoder().encode(self) else { return id }
            return String(decoding: data, as: UTF8.self)
        }
    }

    public nonisolated let store: Store
    public nonisolated let config: ConfigStore
    public nonisolated let events: EventBus
    public nonisolated let jobs: JobQueue
    let meetingsFolder: URL
    private let makeRecorder: RecorderFactory
    private let summarizer: Summarizer
    let writer: VaultWriter
    private let finalizeAudio: AudioFinalizing?
    private let audioDuration: AudioDuration?
    private let transcribeRecording: RecordingTranscriber?
    private var recorder: MeetingRecorder?
    /// Meetings whose recording has ended, so a start hook still in flight never makes them live
    /// again (MQ review fix).
    var endedRecordings: Set<String> = []
    /// The timing the recording in progress started with: its transcriber was chosen by it,
    /// so a change in Settings mid-meeting applies from the next one.
    private var recordingTiming = MindoraConfig.TranscriptionTiming.live
    /// Whether the last `stop` queued the after-call transcription (so the UI says it's coming).
    public private(set) var lastStopTranscribesLater = false
    private let romanizer: Romanizer?
    private let diarize: Diarizing?
    let mixAudio: AudioMixing?
    /// Whether the recording in progress romanizes (Hindi or Gujarati in Roman script at its start).
    private var recordingRomanizes = false
    /// Set from the first line of `start()`, so a double click can't start two recordings.
    private var starting = false
    /// A stopped meeting's recorder still working through its queued live audio (review fix: until
    /// it's done, background speech jobs keep waiting, as while it recorded).
    private var stopping = 0
    /// Whether other live speech (dictation) is running; given by the app (R3).
    private let speechBusy: (@Sendable () async -> Bool)?
    /// MQ1–MQ4's hooks (`MeetingService+Quality.swift`).
    var quality = MeetingQualityHooks()
    /// Adds each new slide's terms to the recording's word list (MQ2).
    var termsWatcher: Task<Void, Never>?
    private let log = Logger(label: "meetings")

    public init(
        store: Store,
        config: ConfigStore,
        events: EventBus,
        jobs: JobQueue,
        meetingsFolder: URL,
        makeRecorder: @escaping RecorderFactory,
        summarizer: @escaping Summarizer,
        writer: VaultWriter = VaultWriter(),
        finalizeAudio: AudioFinalizing? = nil,
        audioDuration: AudioDuration? = nil,
        transcribeRecording: RecordingTranscriber? = nil,
        romanizer: Romanizer? = nil,
        diarize: Diarizing? = nil,
        mixAudio: AudioMixing? = nil,
        speechBusy: (@Sendable () async -> Bool)? = nil
    ) {
        self.speechBusy = speechBusy
        self.mixAudio = mixAudio
        self.diarize = diarize
        self.transcribeRecording = transcribeRecording
        self.romanizer = romanizer
        self.finalizeAudio = finalizeAudio
        self.audioDuration = audioDuration
        self.store = store
        self.config = config
        self.events = events
        self.jobs = jobs
        self.meetingsFolder = meetingsFolder
        self.makeRecorder = makeRecorder
        self.summarizer = summarizer
        self.writer = writer
    }

    /// Registers the summary job's handler. Call once, before the queue starts.
    public func registerJobs() async {
        await jobs.register(Self.summarizeJob) { [weak self] job in
            try await self?.runSummary(SummaryRequest(payload: job.payload))
        }
        await jobs.register(Self.summarizeImportedJob) { [weak self] job in
            try await self?.runSummary(SummaryRequest(payload: job.payload))
        }
        await jobs.register(Self.finalizeAudioJob) { [weak self] job in
            try await self?.runFinalizeAudio(meetingID: job.payload)
        }
        await jobs.register(Self.transcribeJob) { [weak self] job in
            try await self?.runTranscribe(meetingID: job.payload)
        }
        await jobs.register(Self.romanizeJob) { [weak self] job in
            try await self?.runRomanize(meetingID: job.payload)
        }
        await jobs.register(Self.embedRecordingJob) { [weak self] job in
            try await self?.runEmbedRecording(meetingID: job.payload)
        }
        await jobs.register(Self.identifySpeakersJob) { [weak self] job in
            try await self?.runIdentifySpeakers(meetingID: job.payload)
        }
        await jobs.register(Self.summaryCheckJob) { [weak self] job in
            try await self?.runSummaryCheck(meetingID: job.payload)
        }
        await jobs.register(Self.draftTemplateJob) { [weak self] job in
            try await self?.runDraftTemplate(job.payload)
        }
    }

    /// Queues naming the voices, when there are Them lines to name.
    private func queueIdentifying(_ meetingID: String, _ lines: [TranscriptSegment]) async throws {
        guard diarize != nil, lines.contains(where: { $0.speaker == .them }) else { return }
        try await jobs.enqueue(Self.identifySpeakersJob, payload: meetingID)
    }

    /// Background speech jobs (naming speakers, the after-call transcription) wait while a meeting
    /// records or dictation runs, so live captions and dictation keep the speech models (R3). The
    /// job goes back in the queue for later, without using an attempt.
    func waitForLiveSpeech() async throws {
        if recorder != nil || starting || stopping > 0 {
            throw JobDeferral(after: Self.speechDeferral, reason: "a meeting is recording")
        }
        if let speechBusy, await speechBusy() {
            throw JobDeferral(after: Self.speechDeferral, reason: "dictation is running")
        }
    }

    /// The speaker job: diarizes the Them track, names each voice from the call app's speaking
    /// marks, voiceprints and a 1:1's attendee, teaches voiceprints from sure names, creates
    /// People notes and re-renders the meeting note. Names you gave are never replaced.
    func runIdentifySpeakers(meetingID: String) async throws {
        guard let diarize, let meeting = try await store.meeting(id: meetingID) else { return }
        // Once named (by this job or by you) a meeting keeps its names; a retry only re-renders.
        guard try await store.speakers(of: meetingID).isEmpty else { return try await rerender(meetingID) }
        try await waitForLiveSpeech()
        let folder = URL(fileURLWithPath: meeting.folder, isDirectory: true)
        let seen = SpeakingRecord.load(from: folder) ?? SpeakingRecord()
        let marks = seen.marks
        // Candidates: the invited, else whoever the call app showed in the call.
        let attendees = meeting.attendees?.isEmpty == false ? meeting.attendees! : seen.others
        let roster = Set(seen.others.map { $0.lowercased() })
        let hint = SpeakerCount.hint(
            othersSeen: seen.others.count, markedOnRoster: Set(marks.map { $0.name.lowercased() }).intersection(roster).count)
        var diarization = try await diarize(folder, hint)
        // The Them file starts when its first audio arrived; lines count from the recording's start.
        if let offset = TrackStarts.load(from: folder)?.them, offset != 0 {
            diarization.turns = diarization.turns.map { VoiceTurn(label: $0.label, start: $0.start + offset, end: $0.end + offset) }
        }
        let rows = try await store.storedSegments(of: meetingID)
        let known = try await store.voiceprints()
        // Off this actor (Q4): a long meeting's matching held up the next recording's start.
        let result = await Self.identify(rows.map(\.segment), diarization, marks, known, attendees)

        var voices: [MeetingSpeaker] = []
        var named: [StoredPerson] = []
        for label in SpeakerNaming.orderedLabels(diarization.turns) {
            let voice = result.voices[label]
            var person: StoredPerson?
            if let id = voice?.personID { person = try await store.person(id: id) }
            if person == nil, let name = voice?.name { person = try await store.person(named: name) }
            if let person { named.append(person) }
            let embedding = diarization.embeddings[label]
            let teaches = voice?.source?.teaches == true && embedding != nil
            voices.append(MeetingSpeaker(
                meetingId: meetingID, label: label, personId: person?.id, name: person?.name ?? result.placeholders[label] ?? label,
                source: person == nil ? nil : voice?.source, confidence: voice?.confidence ?? 0,
                embedding: embedding.map(Voiceprint.data), taughtPersonId: teaches ? person?.id : nil))
        }
        var lines: [Int64: (label: String?, name: String?)] = [:]
        for (index, row) in rows.enumerated() where row.speaker == .them {
            guard let id = row.id else { continue }
            let name = result.name(ofLine: index)
            if let name, result.lineNames[index] != nil, !named.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                named.append(try await store.person(named: name))
            }
            lines[id] = (result.labels[index], name)
        }
        try await store.saveSpeakers(of: meetingID, voices: voices, lines: lines)
        await ensurePeopleNotes(named)
        try await rerender(meetingID)
    }

    /// People notes for these people, where the vault is set up.
    private func ensurePeopleNotes(_ people: [StoredPerson]) async {
        guard let vault = Vault(await config.config.vault), vault.problems().isEmpty else { return }
        let notes = PeopleNotes(vault: vault, writer: writer)
        for person in people {
            guard let id = person.id, let url = try? await notes.ensure(person) else { continue }
            if person.notePath != url.path { try? await store.setNotePath(url.path, ofPerson: id) }
        }
    }

    /// The meeting's slides for its note, their images copied into the vault's
    /// `Meetings/_assets/<meeting id>/` (once; a copy you replaced is left alone).
    func noteSlides(_ meetingID: String, vault: Vault?) async -> [NoteSlide] {
        let stored = (try? await store.slides(of: meetingID)) ?? []
        guard !stored.isEmpty else { return [] }
        var assets: URL?
        if let vault, vault.problems().isEmpty {
            let folder = vault.mainFolderURL.appending(path: "Meetings/_assets/\(meetingID)", directoryHint: .isDirectory)
            if (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil { assets = folder }
        }
        return stored.map { slide in
            var image: String?
            if let assets, let vault {
                let source = URL(fileURLWithPath: slide.file)
                let target = assets.appending(path: source.lastPathComponent)
                if FileManager.default.fileExists(atPath: target.path) || (try? FileManager.default.copyItem(at: source, to: target)) != nil {
                    image = "\(vault.mainFolder)/Meetings/_assets/\(meetingID)/\(source.lastPathComponent)"
                }
            }
            return NoteSlide(number: slide.number, start: slide.start, title: slide.title, image: image, repeats: slide.repeats)
        }
    }

    /// Deletes a meeting's slides: their rows (and read text), their images in Mindora's folder
    /// and the vault's `_assets/<meeting id>/`, and the note's Slides section and transcript
    /// markers. A Slides section you edited stays. Returns how many slide showings were deleted.
    @discardableResult
    public func deleteSlides(of meetingID: String) async throws -> Int {
        guard let meeting = try await store.meeting(id: meetingID) else { throw StoreError.notFound("meeting \(meetingID)") }
        let slides = try await store.slides(of: meetingID)
        let manager = FileManager.default
        for file in Set(slides.map(\.file)) { try? manager.removeItem(atPath: file) }
        let folder = URL(fileURLWithPath: meeting.folder, isDirectory: true).appending(path: "slides", directoryHint: .isDirectory)
        if (try? manager.contentsOfDirectory(atPath: folder.path))?.isEmpty == true { try? manager.removeItem(at: folder) }
        if let vault = Vault(await config.config.vault) {
            let assets = vault.mainFolderURL.appending(path: "Meetings/_assets/\(meetingID)", directoryHint: .isDirectory)
            for file in Set(slides.map { URL(fileURLWithPath: $0.file).lastPathComponent }) {
                try? manager.removeItem(at: assets.appending(path: file))
            }
            if (try? manager.contentsOfDirectory(atPath: assets.path))?.isEmpty == true { try? manager.removeItem(at: assets) }
        }
        try await store.deleteSlides(of: meetingID)
        try await rerender(meetingID)  // The transcript loses its slide markers.
        if let path = try await store.meeting(id: meetingID)?.notePath {
            try await writer.update(URL(fileURLWithPath: path)) { text in
                guard let text else { return nil }
                return try ManagedRegion.remove("slides", from: text)
            }
        }
        return slides.count
    }

    public func slides(of meetingID: String) async throws -> [StoredSlide] {
        try await store.slides(of: meetingID)
    }

    @concurrent private static func identify(
        _ lines: [TranscriptSegment], _ diarization: Diarization, _ marks: [SpeakingMark], _ known: [KnownVoice], _ attendees: [String]
    ) async -> SpeakerNaming.Result {
        SpeakerNaming.identify(lines: lines, diarization: diarization, marks: marks, known: known, attendees: attendees)
    }

    func rerender(_ meetingID: String) async throws {
        // A trashed meeting's note waits in the vault's .trash: writing it again would leave a copy.
        guard let meeting = try await store.meeting(id: meetingID), meeting.trashedAt == nil else { return }
        try await saveNotePath(meeting, transcript: try await store.segments(of: meetingID))
    }

    /// Writes the note and records where it went, changing nothing else on the row (Q2).
    func saveNotePath(_ meeting: StoredMeeting, transcript: [TranscriptSegment]) async throws {
        guard let path = await saveNote(meeting, transcript: transcript), path != meeting.notePath else { return }
        try await store.updateMeeting(id: meeting.id) { $0.notePath = path }
    }

    // MARK: Fixing names

    public func speakers(of meetingID: String) async throws -> [MeetingSpeaker] {
        try await store.speakers(of: meetingID)
    }

    /// Names a voice: its lines take the name, the person's voiceprint learns the voice, and the
    /// note is re-rendered.
    public func renameSpeaker(_ label: String, of meetingID: String, to name: String) async throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard try await store.speakers(of: meetingID).contains(where: { $0.label == label }) else {
            throw StoreError.notFound("speaker \(label) in \(meetingID)")
        }
        let person = try await store.person(named: name)
        try await store.renameSpeaker(label, of: meetingID, to: person)  // Moves the voice's sample too.
        await ensurePeopleNotes([person])
        try await rerender(meetingID)
        await countRename()
    }

    /// Two voices that are one person (diarization split them): `from`'s lines join `into`.
    public func mergeSpeaker(_ from: String, into: String, of meetingID: String) async throws {
        guard from != into else { return }
        try await store.mergeSpeaker(from, into: into, of: meetingID)
        try await rerender(meetingID)
    }

    /// Queues the romanize job if any of these lines is still in Indic script.
    private func queueRomanizing(_ meetingID: String, _ lines: [TranscriptSegment]) async throws {
        guard romanizer != nil, lines.contains(where: { Romanizer.needsRomanizing($0.text) }) else { return }
        try await jobs.enqueue(Self.romanizeJob, payload: meetingID)
    }

    /// The romanize job: converts each line still in Devanagari or Gujarati script, then rewrites
    /// the note (every attempt, so lines converted by an earlier one reach it too). While no local
    /// model answers it throws, so the queue retries; a line the model can't handle (an unusable
    /// answer, a rejected request) stays as it is and doesn't hold up the rest.
    func runRomanize(meetingID: String) async throws {
        guard let romanizer, try await store.meeting(id: meetingID) != nil else { return }
        let language = await config.config.meetings.recognizerLanguage
        var stopped: (any Error)?
        for row in try await store.storedSegments(of: meetingID) where Romanizer.needsRomanizing(row.text) {
            guard let id = row.id else { continue }
            do {
                let roman = try await romanizer.romanize(row.text, language: language)
                try await store.updateText(ofSegment: id, to: roman)  // Kept line by line, so a retry resumes.
            } catch where Self.isTransient(error) {
                stopped = error
                break
            } catch {
                log.notice("Kept a line as heard: \(error)")
            }
        }
        try await rerender(meetingID)
        if let stopped { throw stopped }
    }

    /// Errors that go away by themselves (no model running yet, a busy server), worth a retry.
    static func isTransient(_ error: any Error) -> Bool {
        switch error {
        case ChatClientError.unreachable: true
        case ChatClientError.http(let status, _): status == 429 || status >= 500
        case ModelError.noModelAvailable, ModelError.blocked: true
        case is URLError, is CancellationError: true
        default: false
        }
    }

    public var currentMeetingID: String? { recorder?.id }

    /// Starts recording. The stream carries the live transcript.
    /// Starts recording. With a detected call, the recording taps that call's app and the
    /// meeting takes the calendar event's title and attendees.
    public func start(call: DetectedCall? = nil) async throws -> (id: String, transcript: AsyncStream<[TranscriptSegment]>) {
        guard recorder == nil, !starting else { throw MeetingServiceError.alreadyRecording }
        starting = true
        defer { starting = false }
        var config = await config.config
        if let call { config.meetings.app = call.app.id }
        // The series' language and this meeting's word list, before the recognizers start (MQ2, MQ3).
        let prepared = await prepareRecording(event: call?.event, config: &config)
        let recorder = makeRecorder(config, call?.captureApp ?? config.meetings.app, meetingsFolder, store, events)
        let transcript = try await recorder.start()
        self.recorder = recorder
        recordingTiming = config.meetings.transcription
        recordingRomanizes = config.meetings.romanizes
        if let event = call?.event {
            _ = try? await store.updateMeeting(id: recorder.id) { meeting in
                meeting.title = event.title
                meeting.attendees = event.attendees
                meeting.eventID = event.id
            }
        }
        await beganRecording(recorder.id, prepared: prepared, start: Date())
        return (recorder.id, transcript)
    }

    /// Pauses or resumes the recording in progress.
    /// Takes the shared screen's current frame as a slide ("Capture now").
    @discardableResult
    public func captureSlide() async -> Bool {
        await recorder?.captureSlide() ?? false
    }

    public func setPaused(_ paused: Bool) async {
        await recorder?.setPaused(paused)
    }

    /// Stops, saves the transcript note immediately and queues the summary.
    @discardableResult
    public func stop() async throws -> StoredMeeting? {
        guard let recorder else { return nil }
        self.recorder = nil
        // This recording's settings, read before any await: a back-to-back start() can change them meanwhile (Q2).
        let timing = recordingTiming
        let romanizes = recordingRomanizes
        stopping += 1
        let record = await recorder.stop()
        stopping -= 1
        endedRecording(record.id)
        guard var meeting = try await store.meeting(id: record.id) else { return nil }
        // A note that can't be written mustn't cost the meeting its summary job.
        // Quick notes typed in the notch reach the note here (saveNote reads them from the folder).
        if let path = await saveNote(meeting, transcript: record.transcript), path != meeting.notePath {
            meeting = try await store.updateMeeting(id: record.id) { $0.notePath = path } ?? meeting
        }
        lastStopTranscribesLater = false
        if transcribeRecording != nil, timing == .afterCall {
            lastStopTranscribesLater = true
            // Transcribed from the saved audio now; that job then finalizes the audio and summarizes.
            try await jobs.enqueue(Self.transcribeJob, payload: meeting.id)
            return meeting
        }
        // Speakers first: they read the crash-safe audio before it's converted, and the summary should see names.
        try await queueIdentifying(meeting.id, record.transcript)
        if finalizeAudio != nil {
            try await jobs.enqueue(Self.finalizeAudioJob, payload: meeting.id)
        }
        if romanizes { try await queueRomanizing(meeting.id, record.transcript) }
        if !record.transcript.isEmpty {
            try await jobs.enqueue(Self.summarizeJob, payload: meeting.id)
        }
        return meeting
    }

    /// The transcription job: the meeting's saved tracks through the speech models, then the
    /// note, the audio conversion and the summary, as after a live meeting.
    func runTranscribe(meetingID: String) async throws {
        guard let transcribeRecording, let meeting = try await store.meeting(id: meetingID) else { return }
        try await waitForLiveSpeech()
        let folder = URL(fileURLWithPath: meeting.folder, isDirectory: true)
        // The meeting's own language, as its template set it while recording (MQ review fix: the
        // after-call pass used the global language, and so never romanized a Hindi series).
        let settings = await afterCallSettings(for: meeting, await config.config)
        let lines = try await transcribeRecording(folder, settings)
        // All or nothing, so a retry after an interruption never keeps half the lines.
        try await store.replaceSegments(of: meetingID, with: lines)
        try await store.saveSpeakers(of: meetingID, voices: [], lines: [:])  // New lines: their voices get named again.
        try await store.markEchoes(of: meetingID)
        let kept = try await store.segments(of: meetingID)
        // From the row as it is now (Q2): the transcription took minutes, and a rename or a trash
        // made meanwhile must stay.
        let heard = lines.map(\.end).max() ?? 0
        guard let current = try await store.updateMeeting(id: meetingID, { row in
            row.status = .transcribed
            row.duration = max(row.duration, heard)
        }) else { return }
        if current.trashedAt == nil { try await saveNotePath(current, transcript: kept) }
        try await queueIdentifying(meetingID, kept)
        if finalizeAudio != nil { try await jobs.enqueue(Self.finalizeAudioJob, payload: meetingID) }
        if settings.meetings.romanizes { try await queueRomanizing(meetingID, kept) }
        if !kept.isEmpty { try await jobs.enqueue(Self.summarizeJob, payload: meetingID) }
    }

    /// Saves meetings the app was recording when it quit unexpectedly (a crash, `kill -9`, a
    /// power cut). Their transcript lines were stored as they came and their audio is crash-safe
    /// CAF, so each one gets its note, its audio converted and its summary queued. Call at launch,
    /// before anything records.
    @discardableResult
    public func recoverInterruptedMeetings() async -> [String] {
        guard recorder == nil, let interrupted = try? await store.meetings(status: .recording) else { return [] }
        var recovered: [String] = []
        for var meeting in interrupted {
            let transcript = (try? await store.segments(of: meeting.id)) ?? []
            let audio = await audioDuration?(URL(fileURLWithPath: meeting.folder, isDirectory: true))
            meeting.duration = max(meeting.duration, audio ?? 0, transcript.map(\.end).max() ?? 0)
            meeting.status = .transcribed
            try? await store.markEchoes(of: meeting.id)
            let kept = (try? await store.segments(of: meeting.id)) ?? transcript
            meeting.notePath = await saveNote(meeting, transcript: kept) ?? meeting.notePath
            let (duration, notePath) = (meeting.duration, meeting.notePath)
            _ = try? await store.updateMeeting(id: meeting.id) { row in
                row.duration = duration
                row.status = .transcribed
                row.notePath = notePath
            }
            if kept.isEmpty, transcribeRecording != nil {
                // No lines (transcribed after the call, or quit before the first): transcribe the audio.
                _ = try? await jobs.enqueue(Self.transcribeJob, payload: meeting.id)
            } else {
                try? await queueIdentifying(meeting.id, kept)
                if finalizeAudio != nil { _ = try? await jobs.enqueue(Self.finalizeAudioJob, payload: meeting.id) }
                if await config.config.meetings.romanizes { try? await queueRomanizing(meeting.id, kept) }
                if !kept.isEmpty { _ = try? await jobs.enqueue(Self.summarizeJob, payload: meeting.id) }
            }
            log.notice("Recovered interrupted meeting \(meeting.id) (\(MeetingClock.wholeSeconds(meeting.duration)) s)")
            await events.publish(.meetingRecovered(id: meeting.id, start: meeting.start))
            recovered.append(meeting.id)
        }
        return recovered
    }

    func runFinalizeAudio(meetingID: String) async throws {
        guard let finalizeAudio, let meeting = try await store.meeting(id: meetingID) else { return }
        try await finalizeAudio(URL(fileURLWithPath: meeting.folder, isDirectory: true))
        try await queueEmbedding(meetingID)
    }

    /// Queues a fresh summary, for instance after starting a model server or changing the model;
    /// with a template, or an instruction to rewrite the current summary by (M1.6).
    public func summarizeAgain(meetingID: String, template: String? = nil, instruction: String? = nil) async throws {
        let template = template?.trimmingCharacters(in: .whitespacesAndNewlines)
        let instruction = instruction?.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = SummaryRequest(
            id: meetingID, template: template?.isEmpty == false ? template : nil,
            instruction: instruction?.isEmpty == false ? instruction : nil)
        // An imported meeting's summary still waiting in the background lane is replaced by this one
        // (review fix), so it isn't summarized twice.
        try await store.dropQueuedJobs(kind: Self.summarizeImportedJob, payload: meetingID)
        try await jobs.enqueue(Self.summarizeJob, payload: request.payload)
    }

    /// Every summary template: the built-in ones, with the vault's `Templates/Meeting/` on top.
    public func templates() async -> [MeetingTemplate] {
        Self.templates(Vault(await config.config.vault))
    }

    public static func templates(_ vault: Vault?) -> [MeetingTemplate] {
        guard let vault, vault.problems().isEmpty else { return MeetingTemplate.builtIn }
        let folder = vault.mainFolderURL.appending(path: "Templates/Meeting", directoryHint: .isDirectory)
        return MeetingTemplate.all(vaultTemplates: MeetingTemplate.load(from: folder))
    }

    /// The memories a meeting's summary proposed, or every meeting's when `meetingID` is nil.
    public func memories(of meetingID: String?) async throws -> [StoredMemory] {
        try await store.memories(of: meetingID)
    }

    /// The newest meeting, for "Summarize Again" after a relaunch.
    public func latestMeeting() async throws -> StoredMeeting? {
        try await store.recentMeetings(limit: 1).first
    }

    /// The summary job. It throws while no model server answers, so the queue retries with backoff.
    func runSummary(_ request: SummaryRequest) async throws {
        let meetingID = request.id
        // Deleted or trashed since: nothing to do.
        guard let original = try await store.meeting(id: meetingID), original.trashedAt == nil else { return }
        let transcript = try await store.segments(of: meetingID)
        guard !transcript.isEmpty else { return }
        let config = await config.config
        let input = try await summaryInput(original, transcript: transcript, request: request, config: config)
        let drafted: MeetingSummary
        let model: String
        // A People note marked `privacy: local` keeps this summary on the Mac (MQ3).
        var settings = config
        if input.localOnly { settings.meetings.allowCloud = false }
        do {
            (drafted, model) = try await summarizer(input, original, settings)
        } catch ModelError.refused(let reason) {
            // A decline won't change on retry, and with a cloud model every retry is paid for.
            throw PermanentJobFailure("The model declined to summarize this meeting: \(reason)")
        }
        // The model took a while: start from the meeting as it is now (renamed, trashed, deleted…).
        guard let current = try await store.meeting(id: meetingID), current.trashedAt == nil else { return }
        if drafted.unformatted, request.instruction != nil, current.summary != nil {
            // A rewrite that came back as loose text would replace a good summary with worse.
            throw PermanentJobFailure("The model didn't follow the summary format, so the current summary was kept. Try the rewrite again.")
        }
        // Checked against the transcript, counted, and the series taught (MQ1–MQ4).
        let summary = await afterSummary(drafted, input: input, meeting: current, request: request, config: config)
        // Kept first: if the note can't be written, the summary isn't lost and the model isn't asked
        // again. Only the summary's columns change (Q2).
        guard let meeting = try await store.updateMeeting(id: meetingID, { row in
            row.summary = summary
            // A calendar meeting keeps its event's title, and so does one you named.
            if !(summary.title.isEmpty || row.eventID != nil || row.customTitle) { row.title = summary.title }
            row.status = .summarized
        }) else { return }
        // A reply without the format has no memories section; it says nothing about the old ones.
        if !summary.unformatted { try await store.replaceMemories(summary.memories, of: meetingID) }
        // The transcript again (Q2): names given while the model worked belong in the note.
        try await saveNotePath(meeting, transcript: try await store.segments(of: meetingID))
        log.notice("Summarized \(meetingID) with \(model)")
    }

    /// What the summary is written from: the transcript, the slides with their text, your
    /// `## My notes` lines (read from the note as it is now), the template, and on a rewrite the
    /// current summary.
    func summaryInput(
        _ meeting: StoredMeeting, transcript: [TranscriptSegment], request: SummaryRequest, config: MindoraConfig
    ) async throws -> MeetingSummarizer.Input {
        let vault = Vault(config.vault)
        let eventTitle = meeting.eventID != nil ? meeting.title : nil
        // The series, the person, the type, then the model (MQ3's order); a rewrite keeps the template.
        let (template, _, series) = await pickTemplate(meeting, transcript: transcript, request: request, config: config, vault: vault)
        let slides = try await store.slides(of: meeting.id).map {
            MeetingSummarizer.Slide(number: $0.number, start: $0.start, title: $0.title, text: $0.text, repeats: $0.repeats)
        }
        var notes: [String] = []
        if let path = noteLocation(meeting, vault: vault), let text = try? String(contentsOf: path, encoding: .utf8) {
            notes = MyNotes.lines(in: text)
        }
        var input = MeetingSummarizer.Input(
            transcript: transcript, app: meeting.app, start: meeting.start, title: eventTitle, slides: slides, notes: notes,
            template: template, previous: request.instruction == nil ? nil : meeting.summary, instruction: request.instruction)
        input.localOnly = await addIndividualContext(&input, meeting: meeting, template: template, series: series, config: config, vault: vault)
        return input
    }

    /// Where the meeting's note is now: the path it was last written to, else where a new one would go.
    func noteLocation(_ meeting: StoredMeeting, vault: Vault?) -> URL? {
        if let path = meeting.notePath, FileManager.default.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        guard let vault else {
            let local = URL(fileURLWithPath: meeting.folder, isDirectory: true).appending(path: "note.md")
            return FileManager.default.fileExists(atPath: local.path) ? local : nil
        }
        // Moved or renamed in Obsidian: found by its `id`, as the notebook finds it to write.
        return vault.note(withID: meeting.id, under: vault.mainFolder)
    }

    /// Writes the note into the vault, or into the meeting's folder when no vault is set,
    /// keeping your edits either way. Returns the note's path, or nil when it couldn't be
    /// written; the menu is told why, and the meeting's data stays in the database.
    func saveNote(_ meeting: StoredMeeting, transcript: [TranscriptSegment], myNotes given: String? = nil) async -> String? {
        // Lines typed in the notch while recording wait in the meeting's folder until a note takes them.
        let pendingFile = URL(fileURLWithPath: meeting.folder, isDirectory: true).appending(path: Self.quickNotesFile)
        let pending = (try? String(contentsOf: pendingFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let existed = await noteText(of: meeting) != nil
        let myNotes = [given, existed ? nil : pending].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: "\n")
        let path = await writeNote(meeting, transcript: transcript, myNotes: myNotes.isEmpty ? nil : myNotes)
        if path != nil, let pending, !pending.isEmpty {
            // A note that was already there keeps its text: the lines go after your notes in it.
            // The file goes only once they're in the note (Q2): a failed write keeps them for the next save.
            var landed = true
            if existed {
                do { try await setMyNotes(meeting.id, markdown: pending, append: true) } catch { landed = false }
            }
            if landed { try? FileManager.default.removeItem(at: pendingFile) }
        }
        return path
    }

    private func writeNote(_ meeting: StoredMeeting, transcript: [TranscriptSegment], myNotes: String?) async -> String? {
        // The named people who spoke, in order of first line; "Speaker N" placeholders aren't people.
        let unnamed = Set(((try? await store.speakers(of: meeting.id)) ?? []).filter { $0.personId == nil }.map(\.name))
        var people: [String] = []
        for name in transcript.compactMap(\.name) where !unnamed.contains(name) && !people.contains(name) {
            people.append(name)
        }
        let config = await config.config
        let slides = await noteSlides(meeting.id, vault: Vault(config.vault))
        let recording = Vault(config.vault).flatMap { vault -> String? in
            let file = vault.mainFolderURL.appending(path: "Meetings/_assets/\(meeting.id)/\(Self.recordingFile)")
            return FileManager.default.fileExists(atPath: file.path) ? "\(vault.mainFolder)/Meetings/_assets/\(meeting.id)/\(Self.recordingFile)" : nil
        }
        var draft = MeetingNote(
            id: meeting.id, app: meeting.app, start: meeting.start, duration: meeting.duration,
            transcript: transcript, summary: meeting.summary,
            eventTitle: meeting.eventID != nil || meeting.customTitle ? meeting.title : nil, attendees: meeting.attendees ?? [], people: people,
            slides: slides)
        draft.myNotes = myNotes
        draft.source = meeting.source
        draft.recording = recording
        // MQ3's front matter: the series, and the template the summary followed and why.
        if let quality = try? await store.meetingQuality(meeting.id) {
            if let key = quality.seriesKey { draft.series = try? await store.series(key: key)?.name }
            if meeting.summary != nil, !(meeting.summary?.unformatted ?? true) {
                draft.template = meeting.summary?.template ?? quality.template
                draft.templateReason = quality.templateReason?.rawValue
            }
        }
        let note = draft
        do {
            let url: URL
            let keptEdits: [String]
            if let vault = Vault(config.vault) {
                let saved = try await MeetingNotebook(vault: vault, writer: writer).save(note, knownPath: meeting.notePath)
                (url, keptEdits) = (saved.url, saved.keptEdits)
            } else {
                url = URL(fileURLWithPath: meeting.folder, isDirectory: true).appending(path: "note.md")
                let kept = Mutex<[String]>([])
                try await writer.update(url) { existing in
                    guard let existing else { return note.markdown }
                    let merged = try MeetingNotebook.merge(note, into: existing)
                    kept.withLock { $0 = merged.keptEdits }
                    return merged.text
                }
                keptEdits = kept.withLock { $0 }
            }
            if !keptEdits.isEmpty {
                await events.publish(.noteKeptEdits(meetingID: meeting.id, regions: keptEdits))
            }
            await events.publish(.noteSaved(meetingID: meeting.id, path: url.path))
            return url.path
        } catch {
            log.error("Couldn't write the note for \(meeting.id)", metadata: ["error": "\(error)"])
            let reason = error is ManagedRegion.Problem
                ? "The note's Mindora markers are damaged: \(error). Fix them, then choose Summarize Again."
                : "The note couldn't be written: \(error). The meeting is safe in Mindora; choose Summarize Again once that's fixed."
            await events.publish(.noteNotUpdated(meetingID: meeting.id, reason: reason))
            return nil
        }
    }

    /// Summaries through the model router: Local-only and privacy rules apply, and a
    /// meeting stays on this Mac unless `meetings.allowCloud` is on.
    public static func routed(_ router: ModelRouter) -> Summarizer {
        { input, _, config in
            try await MeetingSummarizer.summarize(input, allowCloud: config.meetings.allowCloud && !input.localOnly, router: router)
        }
    }
}
