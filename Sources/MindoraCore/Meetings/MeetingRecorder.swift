import Foundation
import Logging
import Synchronization

/// A finished recording: what the note is made from. Saved as `meeting.json`.
public struct MeetingRecord: Codable, Sendable, Equatable {
    public var id: String
    public var app: String
    public var start: Date
    public var duration: TimeInterval
    public var transcript: [TranscriptSegment]
    public var folder: URL

    public init(id: String, app: String, start: Date, duration: TimeInterval, transcript: [TranscriptSegment], folder: URL) {
        self.id = id
        self.app = app
        self.start = start
        self.duration = duration
        self.transcript = transcript
        self.folder = folder
    }

    public static func load(from folder: URL) throws -> MeetingRecord {
        let data = try Data(contentsOf: folder.appending(path: "meeting.json"))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(MeetingRecord.self, from: data)
    }

    func save() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: folder.appending(path: "meeting.json"), options: .atomic)
    }
}

/// Records one meeting: the mic (Me) and the call app (Them), transcribed live.
/// Start it once and stop it once.
public actor MeetingRecorder {
    public nonisolated let id: String
    public nonisolated let app: String
    public nonisolated let folder: URL
    /// Seconds a Me line waits before showing, so its echo twin from Them can arrive first.
    public static let meHold: Double = 3

    private let me: any AudioSource
    private let them: any AudioSource
    private let store: Store?
    private let events: EventBus?
    private let makeTranscriber: @Sendable () -> any SpeechTranscriber
    private let clock: @Sendable () -> Double
    private let polish: (@Sendable (TranscriptSegment) async -> TranscriptSegment)?
    private let speaking: SpeakingWatcher?
    private let slides: SlideRecorder?
    private let echo: (any EchoCancelling)?
    private let echoFilter = EchoFilter()
    private var segments: [TranscriptSegment] = []
    /// Polished text (romanized, M1.3) per line, by `key`; `segments` keeps the text as heard.
    private var polished: [String: String] = [:]
    private var polishing: [Task<Void, Never>] = []
    /// The live caption per speaker for the line still being spoken.
    private var partials: [Speaker: TranscriptSegment] = [:]
    private var startDate = Date()
    private var origin: Double = 0
    private var workers: [Task<Void, Never>] = []
    private var ticker: Task<Void, Never>?
    private var updates: AsyncStream<[TranscriptSegment]>.Continuation?
    /// The call track's digital silence, for the warning (Q6).
    private let callSilence = CallSilence()
    /// Each line's words for the echo check, worked out once (Q3).
    private var lineWords: [String: [String]] = [:]
    /// When the transcript was last sent, and the send waiting to follow (Q3: at most every
    /// `publishGap`; it was sent whole on every caption, line and tick).
    private var lastPublish = ContinuousClock.now - .seconds(1)
    private var trailingPublish: Task<Void, Never>?
    static let publishGap = Duration.milliseconds(150)
    private var log: FileHandle?
    /// The track problem last published, so each change is told once (R3).
    private var captureProblem: CaptureProblem?
    private let logger = Logger(label: "meetings")

    /// - Parameters:
    ///   - meetingsFolder: where each meeting gets a folder for its audio and transcript.
    ///   - transcriber: makes one transcriber per track.
    ///   - clock: the host clock the audio sources timestamp with.
    ///   - polish: runs on each finished line before it's stored, such as romanizing Hindi (M1.3).
    ///   - speaking: reads the call app for who's speaking, saved as `speaking.json` (M1.4).
    ///   - slides: captures shared screens (M1.5).
    ///   - echo: removes the call's sound from the mic before it's transcribed and saved as
    ///     `me.caf` (M1.8); nil keeps the raw mic.
    public init(
        app: String,
        meetingsFolder: URL,
        me: any AudioSource,
        them: any AudioSource,
        transcriber: @escaping @Sendable () -> any SpeechTranscriber,
        clock: @escaping @Sendable () -> Double,
        store: Store? = nil,
        events: EventBus? = nil,
        polish: (@Sendable (TranscriptSegment) async -> TranscriptSegment)? = nil,
        speaking: SpeakingWatcher? = nil,
        slides: SlideRecorder? = nil,
        echo: (any EchoCancelling)? = nil
    ) {
        self.slides = slides
        self.echo = echo
        self.polish = polish
        self.speaking = speaking
        id = MeetingNote.makeID()
        self.store = store
        self.events = events
        self.app = app
        folder = meetingsFolder.appending(path: id, directoryHint: .isDirectory)
        self.me = me
        self.them = them
        makeTranscriber = transcriber
        self.clock = clock
    }

    /// Starts both tracks. The stream yields the live transcript, without echoes,
    /// whenever it changes.
    public func start() async throws -> AsyncStream<[TranscriptSegment]> {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: folder.appending(path: "transcript.jsonl").path, contents: nil)
        log = try? FileHandle(forWritingTo: folder.appending(path: "transcript.jsonl"))
        startDate = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))  // Whole seconds, as stored.
        try await store?.save(StoredMeeting(id: id, app: app, start: startDate, folder: folder.path))
        origin = clock()
        // The mic goes first: voice processing, when on, reconfigures the audio devices (spike S1).
        var meChunks: AsyncStream<AudioChunk>
        var themChunks: AsyncStream<AudioChunk>
        let meFile = folder.appending(path: "me.caf")
        do {
            // With echo cancellation the cleaned mic is what gets saved, so the source saves nothing.
            meChunks = try me.start(recording: echo == nil ? meFile : nil)
            do {
                themChunks = try them.start(recording: folder.appending(path: "them.caf"))
                if let echo {
                    // The call's audio goes both to its transcriber and, as the reference, to the canceller.
                    let (forTranscript, forEcho) = Self.split(themChunks)
                    themChunks = forTranscript
                    meChunks = try echo.cancel(mic: meChunks, reference: forEcho, recording: meFile)
                }
            } catch {
                me.stop()
                throw error
            }
        } catch {
            // A meeting that never started mustn't look interrupted on the next launch.
            them.stop()
            try? await store?.deleteMeeting(id: id)
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        let (stream, continuation) = AsyncStream.makeStream(of: [TranscriptSegment].self, bufferingPolicy: .bufferingNewest(1))
        updates = continuation
        await events?.publish(.meetingStarted(id: id))
        await speaking?.start(origin: origin, folder: folder)
        await slides?.start(meetingID: id, folder: folder, origin: origin)
        // Note when the Them file's audio starts, for diarization times (crash-safe: written at once).
        let (folder, origin) = (folder, origin)
        let silence = callSilence
        let themNoted = Self.notingFirst(themChunks, each: { silence.note($0) }) { first in try? TrackStarts(them: first - origin).save(in: folder) }
        for (chunks, speaker) in [(meChunks, Speaker.me), (themNoted, Speaker.them)] {
            let lines = makeTranscriber().transcribe(chunks, speaker: speaker, origin: origin)
            workers.append(Task {
                for await segment in lines {
                    await self.add(segment)
                }
            })
        }
        ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self.publish()
                await self.checkCapture()
            }
        }
        return stream
    }

    /// Asks the tracks whether anything is wrong (R3: a file that isn't being written, a mic that
    /// stopped) and tells the UI when the answer changes, nil once it's fixed. Runs every second.
    func checkCapture() async {
        let problem = me.problem ?? echo?.problem ?? them.problem ?? callSilence.problem
        guard problem != captureProblem else { return }
        captureProblem = problem
        if let problem {
            logger.error("Recording problem in \(id): \(problem.message)")
        } else {
            logger.notice("Recording problem in \(id) cleared")
        }
        await events?.publish(.captureProblem(meetingID: id, problem: problem))
    }

    /// Two copies of `chunks`, each ending when it ends; each holds as much as a source's own
    /// live queue (R3).
    static func split(_ chunks: AsyncStream<AudioChunk>) -> (AsyncStream<AudioChunk>, AsyncStream<AudioChunk>) {
        let (a, first) = AsyncStream.makeStream(of: AudioChunk.self, bufferingPolicy: .bufferingNewest(AudioChunk.liveBufferLimit))
        let (b, second) = AsyncStream.makeStream(of: AudioChunk.self, bufferingPolicy: .bufferingNewest(AudioChunk.liveBufferLimit))
        let task = Task {
            for await chunk in chunks {
                first.yield(chunk)
                second.yield(chunk)
            }
            first.finish()
            second.finish()
        }
        // Stops reading only when both copies are done with.
        let ended = Atomic<Int>(0)
        let onEnd: @Sendable (AsyncStream<AudioChunk>.Continuation.Termination) -> Void = { _ in
            if ended.add(1, ordering: .relaxed).newValue == 2 { task.cancel() }
        }
        first.onTermination = onEnd
        second.onTermination = onEnd
        return (a, b)
    }

    /// The same chunks, calling `first` with the first one's host time. Bounded like the source's
    /// own queue (R3): this is where Them waits while the speech models are busy, so it's the
    /// queue whose size counts (it used to be unbounded).
    private static func notingFirst(
        _ chunks: AsyncStream<AudioChunk>, each: @escaping @Sendable (AudioChunk) -> Void = { _ in },
        _ first: @escaping @Sendable (Double) -> Void
    ) -> AsyncStream<AudioChunk> {
        AsyncStream(bufferingPolicy: .bufferingNewest(AudioChunk.liveBufferLimit)) { continuation in
            let task = Task {
                var noted = false
                for await chunk in chunks {
                    each(chunk)
                    if !noted {
                        noted = true
                        first(chunk.hostTime)
                    }
                    continuation.yield(chunk)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Pauses or resumes both tracks. Paused audio isn't saved or transcribed; the meeting carries on afterwards.
    public func setPaused(_ paused: Bool) async {
        me.setPaused(paused)
        them.setPaused(paused)
        callSilence.setPaused(paused)
        await slides?.setPaused(paused)
    }

    /// Takes the current frame of the shared screen as a slide. False when slides aren't being captured.
    public func captureSlide() async -> Bool {
        await slides?.captureNow() ?? false
    }

    /// Waits until both sources end by themselves, as file sources do.
    public func waitForSourcesToEnd() async {
        for worker in workers {
            await worker.value
        }
    }

    /// Stops both tracks, waits for the last utterances to be transcribed and saves `meeting.json`.
    public func stop() async -> MeetingRecord {
        me.stop()
        them.stop()
        await speaking?.stop()
        _ = await slides?.stop(at: clock() - origin)
        for worker in workers {
            await worker.value
        }
        workers = []
        for task in polishing {
            await task.value  // Each gives up after its own timeout.
        }
        polishing = []
        ticker?.cancel()
        ticker = nil
        try? log?.close()
        log = nil
        let record = MeetingRecord(
            id: id,
            app: app,
            start: startDate,
            duration: max(0, clock() - origin),
            transcript: echoFilter.filter(segments).map(display),
            folder: folder
        )
        trailingPublish?.cancel()
        trailingPublish = nil
        updates?.yield(record.transcript)
        updates?.finish()
        try? record.save()
        if let store {
            try? await store.markEchoes(of: id)
            let duration = record.duration
            _ = try? await store.updateMeeting(id: id) { row in
                row.duration = duration
                row.status = .transcribed
            }
        }
        await events?.publish(.meetingStopped(id: id))
        return record
    }

    private func add(_ segment: TranscriptSegment) async {
        if segment.isPartial {
            // A live caption: shown, not stored. An empty one means the line ended with no text.
            partials[segment.speaker] = segment.text.isEmpty ? nil : segment
            publish()
            return
        }
        if let caption = partials[segment.speaker], caption.start <= segment.end { partials[segment.speaker] = nil }
        segments.insert(segment, at: segments.firstIndex { $0.start > segment.start } ?? segments.count)
        if let line = try? JSONEncoder().encode(segment) {
            do {
                try log?.write(contentsOf: line + Data("\n".utf8))
            } catch {
                log = nil  // The safety copy stops; the database still has every line.
            }
        }
        publish()
        // Stored as heard first, so a crash never loses it; the polished text follows when ready.
        let stored = try? await store?.append(segment, to: id)
        await events?.publish(.segmentAdded(meetingID: id, segment: segment))
        if let polish {
            polishing.append(Task {
                let better = await polish(segment)
                guard better.text != segment.text else { return }
                await self.applyPolish(to: segment, text: better.text, storedID: stored?.id)
            })
        }
    }

    private func applyPolish(to segment: TranscriptSegment, text: String, storedID: Int64?) async {
        polished[Self.key(segment)] = text
        publish()
        if let storedID { try? await store?.updateText(ofSegment: storedID, to: text) }
    }

    private static func key(_ segment: TranscriptSegment) -> String { "\(segment.speaker.rawValue)@\(segment.start)" }

    private func display(_ segment: TranscriptSegment) -> TranscriptSegment {
        var segment = segment
        if let text = polished[Self.key(segment)] { segment.text = text }
        return segment
    }

    /// Sends the transcript now, or once `publishGap` has passed since the last send; changes in
    /// between ride along with that one.
    private func publish() {
        guard trailingPublish == nil else { return }
        let wait = Self.publishGap - (ContinuousClock.now - lastPublish)
        guard wait > .zero else {
            publishNow()
            return
        }
        trailingPublish = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            await self?.publishNow()
        }
    }

    private func publishNow() {
        trailingPublish = nil
        lastPublish = ContinuousClock.now
        updates?.yield(liveTranscript(now: clock() - origin))
    }

    private func words(of segment: TranscriptSegment) -> [String] {
        let key = Self.key(segment)
        if let words = lineWords[key] { return words }
        let words = EchoFilter.words(segment.text)
        lineWords[key] = words
        return words
    }

    /// The transcript so far, without echoes. Me lines show once they're `meHold` seconds old.
    func liveTranscript(now: Double) -> [TranscriptSegment] {
        let settled = echoFilter.filter(segments) { self.words(of: $0) }
            .filter { $0.speaker == .them || now - $0.end >= Self.meHold }.map(display)
        // Captions for lines still being spoken come last, Them first.
        return settled + [Speaker.them, .me].compactMap { partials[$0] }
    }
}

/// Saves meeting notes into the vault without clobbering the user's edits.
public struct MeetingNotebook: Sendable {
    public enum NotebookError: Error, Equatable, CustomStringConvertible {
        case outsideVault(String)
        case vaultMissing(String)
        case otherMeeting(String)

        public var description: String {
            switch self {
            case .outsideVault(let path): "\(path) would be outside the vault"
            case .vaultMissing(let path): "the vault folder \(path) isn't there; choose it again in Settings → Vault"
            case .otherMeeting(let path): "\(path) belongs to another meeting"
            }
        }
    }

    /// Where a note went, what the file now holds, and which regions kept your edits.
    public struct Saved: Sendable, Equatable {
        public var url: URL
        public var text: String
        public var keptEdits: [String]
    }

    public var vault: Vault
    public var writer: VaultWriter

    public init(vault: Vault, writer: VaultWriter) {
        self.vault = vault
        self.writer = writer
    }

    /// The meeting's note: the one written before (at `knownPath`, or found by its `id`
    /// if you moved or renamed it), else a new name that no other meeting's note uses.
    public func url(for note: MeetingNote, knownPath: String? = nil) -> URL? {
        let root = vault.root.path.hasSuffix("/") ? vault.root.path : vault.root.path + "/"
        if let knownPath, knownPath.hasPrefix(root), FileManager.default.fileExists(atPath: knownPath) {
            return URL(filePath: knownPath)
        }
        if let found = find(note.id) { return found }
        let path = note.relativePath(mainFolder: vault.mainFolder)
        for number in 1...99 {
            let candidate = number == 1 ? path : String(path.dropLast(3)) + " \(number).md"
            guard let url = vault.url(for: candidate) else { return nil }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return url }  // Free.
            if Self.meetingID(of: text) == note.id { return url }
        }
        return nil
    }

    /// Writes `note`. A new note is written whole; in an existing one only Mindora's parts
    /// change (see `merge`). Throws `ManagedRegion.Problem`, writing nothing, when the
    /// note's markers are damaged, and refuses a vault folder that isn't there rather than
    /// re-creating it.
    public func save(_ note: MeetingNote, knownPath: String? = nil) async throws -> Saved {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: vault.root.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw NotebookError.vaultMissing(vault.root.path)
        }
        guard let url = url(for: note, knownPath: knownPath) else {
            throw NotebookError.outsideVault(note.relativePath(mainFolder: vault.mainFolder))
        }
        let kept = KeptRegions()
        let text = try await writer.update(url) { existing in
            guard let existing else { return note.markdown }
            if let id = Self.meetingID(of: existing), id != note.id { throw NotebookError.otherMeeting(url.path) }
            let merged = try Self.merge(note, into: existing)
            kept.set(merged.keptEdits)
            return merged.text
        }
        return Saved(url: url, text: text ?? "", keptEdits: kept.names)
    }

    /// `note` merged into the text of its existing note: the summary and transcript regions
    /// are updated (a region you edited keeps your text; a transcript you deleted stays
    /// deleted), `status` is updated, and `title` too while it's still the placeholder.
    /// A key you deleted stays deleted.
    public static func merge(_ note: MeetingNote, into existing: String) throws -> (text: String, keptEdits: [String]) {
        var bodies = [("summary", note.summaryBody), ("transcript", note.transcriptBody)]
        if !note.slides.isEmpty { bodies.insert(("slides", note.slidesBody), at: 1) }
        // A new note gets the slides region from `markdown`; one you deleted stays deleted, like the transcript.
        let regions = try ManagedRegion.update(existing, bodies, adding: ["summary"])
        let text = FrontMatter.update(regions.text) { frontMatter in
            if frontMatter.text("status") != nil {
                frontMatter.set("status", .text(note.status))
            }
            if frontMatter.text("title") == note.placeholderTitle {
                frontMatter.set("title", .text(note.title))
            }
            // MQ3: the series once; the template and why follow the latest summary, like `status`.
            if let series = note.series, frontMatter.value("series") == nil { frontMatter.set("series", .text(series)) }
            if let template = note.template { frontMatter.set("template", .text(template)) }
            if let reason = note.templateReason { frontMatter.set("template_reason", .text(reason)) }
        } ?? regions.text
        return (text, regions.outcomes.filter { $0.value == .keptYourEdits }.map(\.key).sorted())
    }

    static func meetingID(of text: String) -> String? {
        FrontMatter.read(text)?.text("id")
    }

    /// A meeting note with this `id` anywhere in the main folder, for a note you moved or renamed.
    private func find(_ id: String) -> URL? {
        vault.note(withID: id, under: vault.mainFolder)
    }
}

/// Carries the kept regions out of the writer's transform.
private final class KeptRegions: Sendable {
    private let state = Mutex<[String]>([])
    var names: [String] { state.withLock { $0 } }
    func set(_ names: [String]) { state.withLock { $0 = names } }
}
