import Foundation

/// What the call app showed during a meeting, saved as `speaking.json` beside the audio (M1.4).
public struct SpeakingRecord: Codable, Sendable, Equatable {
    public var marks: [SpeakingMark]
    /// Everyone seen in the call, you included.
    public var participants: [String]
    public var me: String?

    public init(marks: [SpeakingMark] = [], participants: [String] = [], me: String? = nil) {
        self.marks = marks
        self.participants = participants
        self.me = me
    }

    /// The other participants.
    public var others: [String] {
        participants.filter { me == nil || $0.caseInsensitiveCompare(me!) != .orderedSame }
    }

    public static func load(from folder: URL) -> SpeakingRecord? {
        guard let data = try? Data(contentsOf: folder.appending(path: MeetingService.speakingMarksFile)) else { return nil }
        return try? JSONDecoder().decode(SpeakingRecord.self, from: data)
    }

    public func save(in folder: URL) throws {
        try JSONEncoder().encode(self).write(to: folder.appending(path: MeetingService.speakingMarksFile), options: .atomic)
    }
}

/// When each track's audio file starts, from the recording's start (`tracks.json`, M1.4): the
/// Them tap starts a moment later than the clock, and diarization times count from its file.
public struct TrackStarts: Codable, Sendable, Equatable {
    public var them: Double?

    public init(them: Double? = nil) {
        self.them = them
    }

    public static let file = "tracks.json"

    public static func load(from folder: URL) -> TrackStarts? {
        (try? Data(contentsOf: folder.appending(path: file))).flatMap { try? JSONDecoder().decode(TrackStarts.self, from: $0) }
    }

    public func save(in folder: URL) throws {
        try JSONEncoder().encode(self).write(to: folder.appending(path: Self.file), options: .atomic)
    }
}

/// Reads the call app a couple of times a second while recording and keeps the speaking timeline,
/// saved every few seconds so a crash keeps most of it.
public actor SpeakingWatcher {
    private let reader: any CallAppReader
    private let clock: @Sendable () -> Double
    private let myNames: [String]
    private let interval: Double
    private var timeline = SpeakingTimeline()
    private var task: Task<Void, Never>?
    private var origin: Double = 0
    private var folder: URL?
    private var lastSave: Double = 0
    private var stopped = false

    public init(reader: any CallAppReader, clock: @escaping @Sendable () -> Double, myNames: [String] = [], interval: Double = 0.5) {
        self.reader = reader
        self.clock = clock
        self.myNames = myNames
        self.interval = interval
    }

    public func start(origin: Double, folder: URL) {
        guard task == nil else { return }
        self.origin = origin
        self.folder = folder
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let started = ContinuousClock.now
                await self.readOnce()
                // A slow app (a big page) is read less often, so reading never takes much of the Mac.
                let took = (ContinuousClock.now - started) / .seconds(1)
                try? await Task.sleep(for: .seconds(min(5, max(self.interval, took * 2))))
            }
        }
    }

    private func readOnce() async {
        // The reading shows the window as the read began; a slow read mustn't make its marks late.
        let now = clock() - origin
        guard let reading = await reader.read(), !stopped else { return }
        timeline.add(reading, at: now, myNames: myNames)
        if now - lastSave >= 10 {
            lastSave = now
            try? record(closingAt: now).save(in: folder!)
        }
    }

    /// The record so far, with marks still open closed at `time`.
    private func record(closingAt time: Double) -> SpeakingRecord {
        var copy = timeline
        copy.finish(at: time)
        return SpeakingRecord(marks: copy.marks, participants: copy.participants, me: copy.me)
    }

    /// Stops reading and saves the final record.
    @discardableResult
    public func stop() async -> SpeakingRecord {
        stopped = true
        let running = task
        running?.cancel()
        task = nil
        // A read under way can hang on an unresponsive app: Stop waits for it a second at most.
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = await running?.value }
            group.addTask { try? await Task.sleep(for: .seconds(1)) }
            await group.next()
            group.cancelAll()
        }
        let reader = reader
        Task { await reader.finish() }  // Queued behind any read still running.
        let record = record(closingAt: clock() - origin)
        if let folder, !record.participants.isEmpty || !record.marks.isEmpty { try? record.save(in: folder) }
        return record
    }
}
