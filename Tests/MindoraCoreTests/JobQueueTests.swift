import Foundation
import GRDB
import Synchronization
import Testing
@testable import MindoraCore

/// A clock the test moves by hand.
final class TestClock: Sendable {
    private let now = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    var date: Date { now.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { now.withLock { $0 += seconds } }
}

/// Records handler calls and fails the first `failures` of them.
final class FlakyHandler: Sendable {
    private let state: Mutex<(calls: Int, failuresLeft: Int)>

    init(failures: Int) {
        state = Mutex((0, failures))
    }

    var calls: Int { state.withLock { $0.calls } }

    func run(_ job: StoredJob) throws {
        let fail = state.withLock { state -> Bool in
            state.calls += 1
            guard state.failuresLeft > 0 else { return false }
            state.failuresLeft -= 1
            return true
        }
        if fail {
            throw ChatClientError.unreachable("no model server")
        }
    }
}

/// Declines every time, the way a model's safety refusal would.
final class DecliningHandler: Sendable {
    private let count = Mutex(0)
    var calls: Int { count.withLock { $0 } }

    func run(_ job: StoredJob) throws {
        count.withLock { $0 += 1 }
        throw PermanentJobFailure("The model declined")
    }
}

@Suite struct JobQueueTests {
    /// Q4: a foreground job queued while background work runs goes before the rest of it.
    @Test func aNewForegroundJobGoesBeforeTheBackgroundBacklog() async throws {
        let store = try Store.inMemory()
        let clock = TestClock()
        let queue = JobQueue(store: store, clock: { clock.date })
        let order = Mutex<[String]>([])
        await queue.register("summarizeImported") { job in
            order.withLock { $0.append(job.payload) }
            if job.payload == "old1" { _ = try await queue.enqueue("summarizeMeeting", payload: "new") }
        }
        await queue.register("summarizeMeeting") { job in order.withLock { $0.append(job.payload) } }
        for name in ["old1", "old2", "old3"] { try await queue.enqueue("summarizeImported", payload: name) }
        #expect(await queue.runDueJobs() == 4)
        #expect(order.withLock { $0 } == ["old1", "new", "old2", "old3"])
    }

    @Test func runsADueJob() async throws {
        let store = try Store.inMemory()
        let clock = TestClock()
        let handler = FlakyHandler(failures: 0)
        let queue = JobQueue(store: store, clock: { clock.date })
        await queue.register("summarizeMeeting") { try handler.run($0) }
        try await queue.enqueue("summarizeMeeting", payload: "mtg_A")
        #expect(await queue.runDueJobs() == 1)
        #expect(handler.calls == 1)
        #expect(try await store.jobs(state: .done).count == 1)
    }

    @Test func retriesAFailureAfterTheBackoff() async throws {
        let store = try Store.inMemory()
        let clock = TestClock()
        let handler = FlakyHandler(failures: 1)
        let queue = JobQueue(store: store, clock: { clock.date })
        await queue.register("summarizeMeeting") { try handler.run($0) }
        try await queue.enqueue("summarizeMeeting", payload: "mtg_A")

        #expect(await queue.runDueJobs() == 1)  // Fails: no model server.
        let waiting = try await store.jobs(state: .queued)
        #expect(waiting.first?.attempts == 1)
        #expect(waiting.first?.lastError?.contains("no model server") == true)

        clock.advance(29)
        #expect(await queue.runDueJobs() == 0)  // Not due yet.
        clock.advance(2)
        #expect(await queue.runDueJobs() == 1)
        #expect(handler.calls == 2)
        #expect(try await store.jobs(state: .done).count == 1)
    }

    @Test func givesUpAfterTheAttemptLimit() async throws {
        let store = try Store.inMemory()
        let clock = TestClock()
        let queue = JobQueue(store: store, maxAttempts: 2, clock: { clock.date })
        let handler = FlakyHandler(failures: 5)
        await queue.register("summarizeMeeting") { try handler.run($0) }
        try await queue.enqueue("summarizeMeeting", payload: "mtg_A")
        await queue.runDueJobs()
        clock.advance(3_600)
        await queue.runDueJobs()
        #expect(try await store.jobs(state: .failed).count == 1)
        #expect(handler.calls == 2)
    }

    @Test func aPermanentFailureIsNotRetried() async throws {
        let store = try Store.inMemory()
        let clock = TestClock()
        let queue = JobQueue(store: store, clock: { clock.date })
        let handler = DecliningHandler()
        await queue.register("summarizeMeeting") { try handler.run($0) }
        try await queue.enqueue("summarizeMeeting", payload: "mtg_A")
        await queue.runDueJobs()
        clock.advance(3_600)
        #expect(await queue.runDueJobs() == 0)
        #expect(try await store.jobs(state: .failed).first?.lastError == "The model declined")
        #expect(handler.calls == 1)
    }

    @Test func pendingJobsCarryOverARelaunch() async throws {
        let store = try Store.inMemory()
        let clock = TestClock()
        try await JobQueue(store: store, clock: { clock.date }).enqueue("summarizeMeeting", payload: "mtg_A")

        let handler = FlakyHandler(failures: 0)
        let relaunched = JobQueue(store: store, clock: { clock.date })
        await relaunched.register("summarizeMeeting") { try handler.run($0) }
        #expect(await relaunched.runDueJobs() == 1)
        #expect(handler.calls == 1)
    }

    @Test func requeuesJobsLeftRunningByACrash() async throws {
        let store = try Store.inMemory()
        var job = try await store.insert(StoredJob(
            id: nil, kind: "summarizeMeeting", payload: "mtg_A", state: .running, attempts: 0,
            runAfter: .distantPast, lastError: nil, createdAt: .distantPast, updatedAt: .distantPast))
        try await store.requeueRunningJobs()
        job = try #require(try await store.jobs().first)
        #expect(job.state == .queued)
    }

    // MARK: R3: attempts count at the claim, claims are atomic, deferrals are free

    @Test func anAttemptCountsWhenClaimedSoACrashUsesIt() async throws {
        let store = try Store.inMemory()
        let clock = TestClock()
        let queue = JobQueue(store: store, maxAttempts: 2, clock: { clock.date })
        let id = try #require(try await queue.enqueue("summarizeMeeting", payload: "mtg_A").id)

        // The app claims the job, then crashes while it runs: the attempt is already stored.
        guard case .claimed(let running) = try await store.claimJob(id: id, at: clock.date, maxAttempts: 2) else {
            Issue.record("Not claimed")
            return
        }
        #expect(running.state == .running && running.attempts == 1)
        #expect(try await store.jobs().first?.attempts == 1)
        try await store.requeueRunningJobs()  // The next launch.
        let requeued = try #require(try await store.jobs().first)
        #expect(requeued.state == .queued && requeued.attempts == 1)  // The count survives.

        // Crashes again; on the third launch it's out of attempts and fails without running.
        _ = try await store.claimJob(id: id, at: clock.date, maxAttempts: 2)
        try await store.requeueRunningJobs()
        let handler = FlakyHandler(failures: 0)
        await queue.register("summarizeMeeting") { try handler.run($0) }
        #expect(await queue.runDueJobs() == 0)
        #expect(handler.calls == 0)
        let failed = try #require(try await store.jobs(state: .failed).first)
        #expect(failed.attempts == 2)
        #expect(failed.lastError?.contains("the last one didn't finish") == true)
    }

    @Test func aFailureDoesntCountTwice() async throws {
        let store = try Store.inMemory()
        let clock = TestClock()
        let queue = JobQueue(store: store, maxAttempts: 3, clock: { clock.date })
        let handler = FlakyHandler(failures: 5)
        await queue.register("summarizeMeeting") { try handler.run($0) }
        try await queue.enqueue("summarizeMeeting", payload: "mtg_A")
        for attempt in 1...2 {
            #expect(await queue.runDueJobs() == 1)
            let job = try #require(try await store.jobs().first)
            #expect(job.state == .queued && job.attempts == attempt)
            #expect(job.runAfter == clock.date.addingTimeInterval(JobQueue.backoff(afterAttempt: attempt)))  // Backoff unchanged.
            clock.advance(3_600)
        }
        #expect(await queue.runDueJobs() == 1)
        #expect(try await store.jobs(state: .failed).first?.attempts == 3)
        #expect(handler.calls == 3)
    }

    @Test func aClaimedJobCantBeClaimedAgain() async throws {
        let store = try Store.inMemory()
        let clock = TestClock()
        let id = try #require(try await JobQueue(store: store, clock: { clock.date }).enqueue("summarizeMeeting", payload: "mtg_A").id)
        guard case .claimed = try await store.claimJob(id: id, at: clock.date, maxAttempts: 10) else {
            Issue.record("Not claimed")
            return
        }
        #expect(try await store.claimJob(id: id, at: clock.date, maxAttempts: 10) == .gone)
        #expect(try await store.jobs().first?.attempts == 1)
    }

    @Test func twoQueuesNeverRunTheSameJob() async throws {
        // Two stores on one file, as two copies of the app would have (waiting out each other's
        // write lock, as SQLite's busy timeout does across processes).
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-jobs-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "mindora.db")
        var configuration = Configuration()
        configuration.busyMode = .timeout(10)
        let first = try Store(writer: DatabasePool(path: url.path, configuration: configuration))
        let second = try Store(writer: DatabasePool(path: url.path, configuration: configuration))
        let clock = TestClock()
        let runs = Mutex<[String: Int]>([:])
        let queues = [JobQueue(store: first, clock: { clock.date }), JobQueue(store: second, clock: { clock.date })]
        for queue in queues {
            await queue.register("summarizeMeeting") { job in
                runs.withLock { $0[job.payload, default: 0] += 1 }
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        for index in 0..<20 { try await queues[0].enqueue("summarizeMeeting", payload: "mtg_\(index)") }
        async let a = queues[0].runDueJobs()
        async let b = queues[1].runDueJobs()
        let ran = await a + b
        #expect(ran == 20)
        #expect(runs.withLock { $0.count } == 20)
        #expect(runs.withLock { $0.values.allSatisfy { $0 == 1 } })
        #expect(try await first.jobs(state: .done).count == 20)
    }

    @Test func aDeferredJobWaitsWithoutUsingAnAttempt() async throws {
        let store = try Store.inMemory()
        let clock = TestClock()
        let queue = JobQueue(store: store, maxAttempts: 2, clock: { clock.date })
        let busy = Mutex(true)
        let runs = Mutex(0)
        await queue.register("identifySpeakers") { _ in
            if busy.withLock({ $0 }) { throw JobDeferral(after: 60, reason: "a meeting is recording") }
            runs.withLock { $0 += 1 }
        }
        try await queue.enqueue("identifySpeakers", payload: "mtg_A")
        for _ in 0..<4 {  // More deferrals than the attempt limit.
            #expect(await queue.runDueJobs() == 1)
            let job = try #require(try await store.jobs().first)
            #expect(job.state == .queued && job.attempts == 0)
            #expect(job.runAfter == clock.date.addingTimeInterval(60))
            clock.advance(59)
            #expect(await queue.runDueJobs() == 0)  // Not due yet.
            clock.advance(1)
        }
        busy.withLock { $0 = false }
        #expect(await queue.runDueJobs() == 1)
        #expect(runs.withLock { $0 } == 1)
        #expect(try await store.jobs(state: .done).first?.attempts == 1)
    }

    @Test func backoffDoublesUpToAnHour() {
        #expect(JobQueue.backoff(afterAttempt: 1) == 30)
        #expect(JobQueue.backoff(afterAttempt: 2) == 60)
        #expect(JobQueue.backoff(afterAttempt: 9) == 3_600)
    }

    @Test func eventBusFansOutToEverySubscriber() async {
        let bus = EventBus()
        let first = await bus.subscribe()
        let second = await bus.subscribe()
        await bus.publish(.meetingStarted(id: "mtg_A"))
        var a = first.makeAsyncIterator()
        var b = second.makeAsyncIterator()
        #expect(await a.next() == .meetingStarted(id: "mtg_A"))
        #expect(await b.next() == .meetingStarted(id: "mtg_A"))
    }
}
