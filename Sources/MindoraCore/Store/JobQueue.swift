import Foundation
import GRDB
import Logging

/// Something that happened, for the UI and API clients to follow.
public enum MindoraEvent: Sendable, Equatable {
    case meetingStarted(id: String)
    case segmentAdded(meetingID: String, segment: TranscriptSegment)
    case meetingStopped(id: String)
    case noteSaved(meetingID: String, path: String)
    /// Regions you'd edited, which Mindora left as you wrote them.
    case noteKeptEdits(meetingID: String, regions: [String])
    /// The note couldn't be updated, for example because its region markers are damaged.
    case noteNotUpdated(meetingID: String, reason: String)
    case jobChanged(StoredJob)
    /// A call started; the action is what the rules say: "record", "ask" or "ignore" (M1.1).
    case callStarted(DetectedCall, String)
    case callEnded(DetectedCall)
    /// A meeting the app was recording when it quit unexpectedly, saved on the next launch (M1.2).
    case meetingRecovered(id: String, start: Date)
    /// A slide was captured from a shared screen (M1.5).
    case slideCaptured(meetingID: String, number: Int)
    /// The call window started or stopped being captured for slides (M1.5).
    case slideCapture(meetingID: String, active: Bool)
    /// A track of the recording in progress has a problem (its audio isn't being saved, the mic
    /// stopped), or nil once it's fixed (R3).
    case captureProblem(meetingID: String, problem: CaptureProblem?)
}

/// Fans events out to every subscriber (PLAN.md D6: AsyncStream for events).
public actor EventBus {
    private var subscribers: [UUID: AsyncStream<MindoraEvent>.Continuation] = [:]

    public init() {}

    public func publish(_ event: MindoraEvent) {
        for subscriber in subscribers.values {
            subscriber.yield(event)
        }
    }

    /// Events from now on. A slow subscriber loses the oldest events, never blocks the bus.
    public func subscribe(bufferingNewest limit: Int = 256) -> AsyncStream<MindoraEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: MindoraEvent.self, bufferingPolicy: .bufferingNewest(limit))
        let id = UUID()
        subscribers[id] = continuation
        continuation.onTermination = { _ in
            Task { await self.unsubscribe(id) }
        }
        return stream
    }

    private func unsubscribe(_ id: UUID) {
        subscribers[id] = nil
    }
}

extension Store {
    func insert(_ job: StoredJob) async throws -> StoredJob {
        try await writer.write { db in
            var job = job
            try job.insert(db)
            return job
        }
    }

    func update(_ job: StoredJob) async throws {
        try await writer.write { try job.update($0) }
    }

    /// Drops jobs of `kind` for `payload` still waiting to run; returns how many.
    @discardableResult
    func dropQueuedJobs(kind: String, payload: String) async throws -> Int {
        try await writer.write { db in
            try StoredJob.filter(Column("kind") == kind && Column("payload") == payload && Column("state") == StoredJob.State.queued.rawValue)
                .deleteAll(db)
        }
    }

    func dueJobs(at date: Date) async throws -> [StoredJob] {
        try await writer.read { db in
            try StoredJob
                .filter(Column("state") == StoredJob.State.queued.rawValue && Column("runAfter") <= date)
                .order(Column("runAfter"))
                .fetchAll(db)
        }
    }

    public func jobs(kind: String? = nil, state: StoredJob.State? = nil) async throws -> [StoredJob] {
        try await writer.read { db in
            var request = StoredJob.all()
            if let kind { request = request.filter(Column("kind") == kind) }
            if let state { request = request.filter(Column("state") == state.rawValue) }
            return try request.order(Column("id")).fetchAll(db)
        }
    }

    /// Jobs left `running` by a crash or quit go back in the queue. They keep their `attempts`: the
    /// interrupted run counted when it was claimed, so a job that crashes the app runs out of attempts.
    func requeueRunningJobs() async throws {
        _ = try await writer.write { db in
            try StoredJob.filter(Column("state") == StoredJob.State.running.rawValue)
                .updateAll(db, Column("state").set(to: StoredJob.State.queued.rawValue))
        }
    }

    /// Takes a due job for running, in one write transaction (R3): only while it's still `queued`
    /// and due, it becomes `running` and its `attempts` goes up by one, so two queues can never run
    /// the same row and a run that crashes the app has used its attempt. A job whose attempts
    /// already reached `maxAttempts` (its last runs never finished) becomes `failed` instead.
    func claimJob(id: Int64, at date: Date, maxAttempts: Int) async throws -> JobClaim {
        try await writer.write { db in
            guard var job = try StoredJob.fetchOne(db, key: id), job.state == .queued, job.runAfter <= date else {
                return .gone
            }
            job.updatedAt = date
            if job.attempts >= maxAttempts {
                job.state = .failed
                job.lastError = "Stopped after \(job.attempts) attempts; the last one didn't finish (Mindora quit or crashed while it ran)."
                try job.update(db)
                return .exhausted(job)
            }
            job.state = .running
            job.attempts += 1
            try job.update(db)
            return .claimed(job)
        }
    }
}

/// What `Store.claimJob` found.
enum JobClaim: Sendable, Equatable {
    /// Now `running`, with this attempt counted.
    case claimed(StoredJob)
    /// Out of attempts: now `failed`, not run.
    case exhausted(StoredJob)
    /// No longer queued and due (another queue took it, or it changed meanwhile).
    case gone
}

/// Thrown by a job handler that shouldn't run yet, such as a speech job while a meeting records
/// (R3): the job goes back in the queue `delay` seconds from now, and the attempt isn't counted.
public struct JobDeferral: Error, CustomStringConvertible {
    public var delay: TimeInterval
    public var reason: String

    public init(after delay: TimeInterval, reason: String) {
        self.delay = delay
        self.reason = reason
    }

    public var description: String { reason }
}

/// Thrown by a job handler when trying again can't help, such as a model declining
/// the request; the job fails at once instead of retrying.
public struct PermanentJobFailure: Error, CustomStringConvertible {
    public var reason: String

    public init(_ reason: String) {
        self.reason = reason
    }

    public var description: String { reason }
}

/// Runs durable background jobs from the `job` table. A failed job is retried with
/// exponential backoff (30 s, doubling, capped at 1 h) up to `maxAttempts`, unless it
/// throws `PermanentJobFailure`; pending jobs carry over a relaunch. An attempt counts when
/// the job is claimed (R3), so one that crashes the app can't run forever.
public actor JobQueue {
    public typealias Handler = @Sendable (StoredJob) async throws -> Void

    public nonisolated let maxAttempts: Int
    private let store: Store
    private let events: EventBus?
    private let clock: @Sendable () -> Date
    private var handlers: [String: Handler] = [:]
    private var worker: Task<Void, Never>?
    private var wake: AsyncStream<Void>.Continuation?
    private let log = Logger(label: "jobs")

    public init(store: Store, events: EventBus? = nil, maxAttempts: Int = 10, clock: @escaping @Sendable () -> Date = Date.init) {
        self.store = store
        self.events = events
        self.maxAttempts = maxAttempts
        self.clock = clock
    }

    public func register(_ kind: String, handler: @escaping Handler) {
        handlers[kind] = handler
    }

    /// Adds a job that becomes due after `delay` seconds, and nudges the worker.
    @discardableResult
    public func enqueue(_ kind: String, payload: String, after delay: TimeInterval = 0) async throws -> StoredJob {
        let now = clock()
        let job = try await store.insert(StoredJob(
            id: nil, kind: kind, payload: payload, state: .queued, attempts: 0,
            runAfter: now.addingTimeInterval(delay), lastError: nil, createdAt: now, updatedAt: now))
        await events?.publish(.jobChanged(job))
        wake?.yield()
        return job
    }

    /// Runs every job that is due now, once each. Returns how many ran (claimed and handed to their
    /// handler; a job another queue took first, or one out of attempts, doesn't count).
    @discardableResult
    public func runDueJobs() async -> Int {
        guard let initial = try? await store.dueJobs(at: clock()) else { return 0 }
        // This pass runs the jobs due when it began, each once, background kinds last (Q4). The list
        // is read again after each job, so a foreground job queued meanwhile (a new meeting's) runs
        // before the background work left, instead of after a whole import's summaries.
        var pending = Set(initial.compactMap(\.id))
        var tried = Set<Int64>()  // Each job at most once a pass, even one whose claim failed (review fix).
        var ran = 0
        while !pending.isEmpty, let due = try? await store.dueJobs(at: clock()) {
            let mine = due.filter { $0.id.map(pending.contains) == true }
            let onlyBackgroundLeft = !mine.isEmpty && mine.allSatisfy { Self.isBackground($0.kind) }
            let ready = due.filter { job in
                guard let id = job.id, !tried.contains(id), handlers[job.kind] != nil else { return false }
                return pending.contains(id) || (onlyBackgroundLeft && !Self.isBackground(job.kind))
            }
            guard let candidate = ready.min(by: { (Self.isBackground($0.kind) ? 1 : 0, $0.runAfter) < (Self.isBackground($1.kind) ? 1 : 0, $1.runAfter) }),
                let id = candidate.id, let handler = handlers[candidate.kind]
            else { break }  // What's left has no handler yet.
            pending.remove(id)
            tried.insert(id)
            let claim: JobClaim
            do {
                claim = try await store.claimJob(id: id, at: clock(), maxAttempts: maxAttempts)
            } catch {
                log.error("Couldn't claim job \(candidate.kind) #\(id)", metadata: ["error": "\(error)"])
                continue
            }
            switch claim {
            case .claimed(let job):
                ran += 1
                await events?.publish(.jobChanged(job))
                await run(job, with: handler)
            case .exhausted(let job):
                log.error("Job \(job.kind) #\(id) failed for good: its last runs never finished", metadata: ["attempts": "\(job.attempts)"])
                await events?.publish(.jobChanged(job))
            case .gone:
                break
            }
        }
        return ran
    }

    /// Kinds that run only when nothing else is due (Q4): bulk work like importing another app's
    /// meetings and summarizing them.
    public static let backgroundKinds: Set<String> = ["importYogurt", "summarizeImported"]

    static func isBackground(_ kind: String) -> Bool { backgroundKinds.contains(kind) }

    /// Runs a claimed job (already `running`, its attempt counted) and records how it ended.
    private func run(_ job: StoredJob, with handler: Handler) async {
        var job = job
        do {
            try await handler(job)
            job.state = .done
            job.lastError = nil
        } catch let deferral as JobDeferral {
            // Not its turn yet: back in the queue, and this run doesn't count as an attempt.
            job.attempts = max(0, job.attempts - 1)
            job.state = .queued
            job.runAfter = clock().addingTimeInterval(max(0, deferral.delay))
            log.info("Job \(job.kind) #\(job.id ?? 0) deferred", metadata: ["reason": "\(deferral.reason)", "seconds": "\(Int(deferral.delay))"])
        } catch {
            job.lastError = String(describing: error)
            if job.attempts >= maxAttempts || error is PermanentJobFailure {
                job.state = .failed
                log.error("Job \(job.kind) #\(job.id ?? 0) failed for good", metadata: ["error": "\(error)"])
            } else {
                job.state = .queued
                job.runAfter = clock().addingTimeInterval(Self.backoff(afterAttempt: job.attempts))
                log.notice("Job \(job.kind) #\(job.id ?? 0) will retry", metadata: ["attempt": "\(job.attempts)", "error": "\(error)"])
            }
        }
        job.updatedAt = clock()
        // A failed save would leave the job "running" until the next launch (Q2): tried a few times.
        for attempt in 1...3 {
            do {
                try await store.update(job)
                break
            } catch where attempt < 3 {
                try? await Task.sleep(for: .milliseconds(200 * attempt))
            } catch {
                log.error("Couldn't save job \(job.kind) #\(job.id ?? 0)'s outcome", metadata: ["error": "\(error)"])
            }
        }
        await events?.publish(.jobChanged(job))
    }

    /// 30 s after the first failure, doubling each time, never more than an hour.
    public static func backoff(afterAttempt attempt: Int) -> TimeInterval {
        min(30 * pow(2, Double(max(0, attempt - 1))), 3_600)
    }

    /// Keeps running due jobs: right away, whenever a job is added, and every `interval`.
    public func start(interval: Duration = .seconds(30)) async {
        guard worker == nil else { return }
        try? await store.requeueRunningJobs()
        let (signals, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        wake = continuation
        let ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                continuation.yield()
            }
        }
        continuation.yield()
        worker = Task {
            for await _ in signals {
                await self.runDueJobs()
            }
            ticker.cancel()
        }
    }

    public func stop() {
        wake?.finish()
        worker?.cancel()
        worker = nil
        wake = nil
    }
}
