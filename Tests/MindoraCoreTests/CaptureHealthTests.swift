import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// A source whose problem the test sets.
final class TroubledSource: AudioSource, @unchecked Sendable {
    private let current = Mutex<CaptureProblem?>(nil)

    var problem: CaptureProblem? {
        get { current.withLock { $0 } }
        set { current.withLock { $0 = newValue } }
    }

    func start(recording: URL?) throws -> AsyncStream<AudioChunk> {
        AsyncStream { $0.finish() }
    }

    func stop() {}
}

/// R3: write failures are counted, logged at most once a minute and cleared by a write that works;
/// the recorder tells the UI about a track's problem once, and again when it's fixed.
@Suite struct CaptureHealthTests {
    @Test func logsTheFirstFailureThenAtMostOnceAMinute() {
        let health = TrackHealth()
        #expect(health.writeFailed(reason: "the disk is full", at: 100) == .init(shouldLog: true, total: 1, sinceLastLog: 1))
        #expect(health.writeFailed(reason: "the disk is full", at: 110).shouldLog == false)
        #expect(health.writeFailed(reason: "the disk is full", at: 159.9).shouldLog == false)
        // A minute after the last line: logged, with the failures since then.
        #expect(health.writeFailed(reason: "the disk is full", at: 160) == .init(shouldLog: true, total: 4, sinceLastLog: 3))
        #expect(health.notSavingReason == "the disk is full")
        #expect(health.failures == 4)
    }

    @Test func aWriteThatWorksEndsTheProblemOnce() {
        let health = TrackHealth()
        #expect(health.writeSucceeded() == nil)  // Nothing was failing.
        _ = health.writeFailed(reason: "the disk is full", at: 0)
        _ = health.writeFailed(reason: "the disk is full", at: 1)
        #expect(health.writeSucceeded() == 2)  // Logged once…
        #expect(health.writeSucceeded() == nil)  // …not again.
        #expect(health.notSavingReason == nil)
        #expect(health.failures == 2)
    }

    @Test func problemsReadPlainly() {
        #expect(CaptureProblem.notSaving(track: .me, reason: "the disk is full").message == "Your microphone's audio isn't being saved: the disk is full.")
        #expect(CaptureProblem.notSaving(track: .them, reason: "the disk is full").shortDetail == "The call")
        #expect(CaptureProblem.microphoneLost(reason: "no microphone is available").message
            == "The microphone stopped (no microphone is available). Mindora keeps trying to restart it.")
    }

    @Test func theRecorderTellsTheUIOnceAndAgainWhenItsFixed() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-health-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let events = EventBus()
        let stream = await events.subscribe()
        let me = TroubledSource()
        let them = TroubledSource()
        let recorder = MeetingRecorder(
            app: "teams", meetingsFolder: folder, me: me, them: them, transcriber: { ScriptedTranscriber(words: [:]) },
            clock: { 0 }, events: events)
        _ = try await recorder.start()
        await recorder.checkCapture()  // All well: nothing to say.
        them.problem = .notSaving(track: .them, reason: "the disk is full")
        await recorder.checkCapture()
        await recorder.checkCapture()  // Unchanged: not said again.
        me.problem = .microphoneLost(reason: "no microphone is available")
        await recorder.checkCapture()  // The mic comes first.
        me.problem = nil
        them.problem = nil
        await recorder.checkCapture()
        _ = await recorder.stop()

        var told: [CaptureProblem?] = []
        for await event in stream {
            if case .captureProblem(let id, let problem) = event {
                #expect(id == recorder.id)
                told.append(problem)
            }
            if case .meetingStopped = event { break }
        }
        #expect(told == [
            .notSaving(track: .them, reason: "the disk is full"), .microphoneLost(reason: "no microphone is available"), nil,
        ])
    }
}
