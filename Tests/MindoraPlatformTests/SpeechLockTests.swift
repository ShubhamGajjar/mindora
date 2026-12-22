import Foundation
import Synchronization
import Testing
@testable import MindoraPlatform

/// R3: live speech (captions, dictation) goes ahead of background speech (speakers, the after-call
/// transcription) for the one-at-a-time speech models, in order within each.
@Suite struct SpeechLockTests {
    /// Polls until `condition` holds (a few seconds at most).
    func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<3_000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("Timed out")
    }

    @Test func theNextWaiterIsTheFirstLiveOne() {
        #expect(SpeechEngine.next([]) == nil)
        #expect(SpeechEngine.next([.background, .background]) == 0)
        #expect(SpeechEngine.next([.background, .live, .live]) == 1)
        #expect(SpeechEngine.next([.live, .background]) == 0)
    }

    @Test func liveWorkGoesAheadOfBackgroundWork() async throws {
        let engine = SpeechEngine()
        let order = Mutex<[String]>([])
        let (release, releaser) = AsyncStream.makeStream(of: Void.self)
        // Background work holds the lock (a diarization, say)…
        let holder = Task {
            await engine.exclusive(.background) {
                for await _ in release { break }
                order.withLock { $0.append("holder") }
            }
        }
        try await waitUntil { await engine.isLocked }
        // …while background and live calls queue up, in this order.
        var waiting: [Task<Void, Never>] = []
        for (index, (name, priority)) in [("b1", SpeechPriority.background), ("l1", .live), ("b2", .background), ("l2", .live)].enumerated() {
            waiting.append(Task { await engine.exclusive(priority) { order.withLock { $0.append(name) } } })
            try await waitUntil { await engine.waitingCount == index + 1 }
        }
        releaser.yield()
        await holder.value
        for task in waiting { await task.value }
        #expect(order.withLock { $0 } == ["holder", "l1", "l2", "b1", "b2"])
        #expect(await engine.isLocked == false)
        #expect(await engine.waitingCount == 0)
    }

    @Test func oneDownloadPerModelAtATimeOutsideTheLock() async throws {
        let queue = DownloadQueue()
        let order = Mutex<[String]>([])
        let (release, releaser) = AsyncStream.makeStream(of: Void.self)
        // Meeting captions start fetching the English model…
        let first = Task {
            try await queue.run("parakeet-unified-en-0.6b") {
                order.withLock { $0.append("captions start") }
                for await _ in release { break }
                order.withLock { $0.append("captions done") }
            }
        }
        try await waitUntil { order.withLock { $0.contains("captions start") } }
        // …dictation wants the same one: it waits, so the files aren't written twice at once.
        let second = Task { try await queue.run("parakeet-unified-en-0.6b") { order.withLock { $0.append("dictation") } } }
        try await waitUntil { await queue.waitingCount("parakeet-unified-en-0.6b") == 1 }
        // Another model doesn't wait.
        try await queue.run("silero-vad") { order.withLock { $0.append("voice detection") } }
        releaser.yield()
        try await first.value
        try await second.value
        #expect(order.withLock { $0 } == ["captions start", "voice detection", "captions done", "dictation"])
    }

    @Test func aThrowingCallStillHandsTheLockOn() async throws {
        struct Failed: Error {}
        let engine = SpeechEngine()
        await #expect(throws: Failed.self) { try await engine.exclusive(.live) { throw Failed() } }
        #expect(await engine.isLocked == false)
        #expect(await engine.exclusive(.background) { 42 } == 42)
    }
}
