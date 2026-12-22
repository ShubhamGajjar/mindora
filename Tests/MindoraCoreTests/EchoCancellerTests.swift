import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// Subtracts the reference from the mic, handing results back `lag` samples late, like LocalVQE.
private actor SubtractingModel: EchoModel {
    let lag: Int
    let delay: Duration?
    var failAfter: Int?
    private var pending: [Float] = []
    private(set) var calls = 0
    private(set) var resets = 0

    init(lag: Int = 256, delay: Duration? = nil, failAfter: Int? = nil) {
        self.lag = lag
        self.delay = delay
        self.failAfter = failAfter
    }

    func enhance(mic: [Float], reference: [Float]) async throws -> [Float] {
        calls += 1
        if let failAfter, calls > failAfter { throw CocoaError(.featureUnsupported) }
        if let delay { try await Task.sleep(for: delay) }
        pending += zip(mic, reference).map { $0 - $1 }
        let ready = max(0, pending.count - lag)
        defer { pending.removeFirst(ready) }
        return Array(pending.prefix(ready))
    }

    func flush() async throws -> [Float] {
        defer { pending = [] }
        return pending
    }

    func reset() async throws {
        resets += 1
        pending = []
    }
}

private final class Events: Sendable {
    private let list = Mutex<[EchoCanceller.Event]>([])
    var all: [EchoCanceller.Event] { list.withLock { $0 } }
    func add(_ event: EchoCanceller.Event) { list.withLock { $0.append(event) } }
}

private func stream(_ chunks: [AudioChunk]) -> AsyncStream<AudioChunk> {
    AsyncStream { continuation in
        for chunk in chunks { continuation.yield(chunk) }
        continuation.finish()
    }
}

/// `samples` cut into chunks of `size`, the first captured at `start`.
private func chunks(_ samples: [Float], size: Int, start: Double) -> [AudioChunk] {
    stride(from: 0, to: samples.count, by: size).map { i in
        AudioChunk(samples: Array(samples[i..<min(i + size, samples.count)]), hostTime: start + Double(i) / AudioChunk.sampleRate)
    }
}

private func collect(_ output: AsyncStream<AudioChunk>) async -> [AudioChunk] {
    var all: [AudioChunk] = []
    for await chunk in output { all.append(chunk) }
    return all
}

@Suite struct EchoAlignmentTests {
    /// Q3: a long gap in the call audio doesn't build its silence sample by sample.
    @Test func aLongReferenceGapStaysSmall() {
        var alignment = EchoAlignment()
        alignment.addReference(AudioChunk(samples: [Float](repeating: 0.1, count: 1_600), hostTime: 100))
        alignment.addReference(AudioChunk(samples: [Float](repeating: 0.1, count: 1_600), hostTime: 100 + 20 * 60))
        // Without the fix this held 20 minutes of zeros (19.2 M samples) before trimming.
        #expect(alignment.referenceCount < Int(AudioChunk.sampleRate) * 10)
    }

    @Test func linesTheReferenceUpOnHostTime() {
        var alignment = EchoAlignment()
        // Mic from 10.0 s; the tap starts 0.1 s (1,600 samples) later, in other chunk sizes.
        let mic = (0..<4_800).map { Float($0) }
        let reference = (0..<3_200).map { Float(10_000 + $0) }
        for chunk in chunks(mic, size: 1_365, start: 10) { alignment.addMic(chunk) }
        for chunk in chunks(reference, size: 512, start: 10.1) { alignment.addReference(chunk) }
        let (taken, aligned) = alignment.take(4_800)
        #expect(taken == Array(mic[0..<4_800]))
        #expect(aligned[0..<1_600].allSatisfy { $0 == 0 })  // Before the tap started: silence.
        #expect(aligned[1_600] == 10_000)
        #expect(aligned[4_799] == 10_000 + 3_199)
    }

    @Test func waitsForTheReferenceButNotForever() {
        var alignment = EchoAlignment()
        alignment.addMic(AudioChunk(samples: [Float](repeating: 1, count: 16_000), hostTime: 0))
        alignment.addReference(AudioChunk(samples: [Float](repeating: 1, count: 4_000), hostTime: 0))
        // The reference covers 0.25 s; the mic is 1 s in, so audio older than 0.7 s (maxWait 0.3) is ready too.
        #expect(alignment.ready(maxWait: 0.3) == 11_200)
        #expect(alignment.ready(maxWait: 2) == 4_000)
        alignment.endReference()
        #expect(alignment.ready(maxWait: 2) == 16_000)
    }

    @Test func fillsAReferenceGapWithSilence() {
        var alignment = EchoAlignment()
        alignment.addMic(AudioChunk(samples: [Float](repeating: 0, count: 3_200), hostTime: 0))
        alignment.addReference(AudioChunk(samples: [Float](repeating: 1, count: 800), hostTime: 0))
        alignment.addReference(AudioChunk(samples: [Float](repeating: 2, count: 800), hostTime: 0.1))  // 800 samples missing.
        let (_, aligned) = alignment.take(3_200)
        #expect(aligned[0..<800].allSatisfy { $0 == 1 })
        #expect(aligned[800..<1_600].allSatisfy { $0 == 0 })
        #expect(aligned[1_600..<2_400].allSatisfy { $0 == 2 })
        #expect(aligned[2_400...].allSatisfy { $0 == 0 })
    }

    @Test func boundsTheReferenceWhileTheMicIsSilent() {
        var alignment = EchoAlignment()
        alignment.addMic(AudioChunk(samples: [Float](repeating: 0, count: 1_600), hostTime: 0))
        _ = alignment.take(1_600)
        // The mic stops; the tap delivers a minute of audio, numbered by sample.
        let reference = (0..<960_000).map { Float($0) }
        for chunk in chunks(reference, size: 480, start: 0) { alignment.addReference(chunk) }
        let keep = Int((EchoAlignment.referenceHistory + alignment.maxReferenceWait) * alignment.sampleRate)
        #expect(alignment.referenceCount <= keep + Int(alignment.sampleRate))
        #expect(alignment.referenceEndTime.map { abs($0 - 60) < 0.001 } == true)
        // The mic comes back just behind the newest reference: what it needs is still there.
        alignment.addMic(AudioChunk(samples: [Float](repeating: 0, count: 1_600), hostTime: 59.8))
        let (_, aligned) = alignment.take(1_600)
        #expect(aligned.first == 956_800)
        #expect(aligned.last == 958_399)
    }

    @Test func stopsAtAMicDiscontinuity() {
        var alignment = EchoAlignment()
        alignment.addMic(AudioChunk(samples: [Float](repeating: 1, count: 1_000), hostTime: 0))
        alignment.addMic(AudioChunk(samples: [Float](repeating: 2, count: 1_000), hostTime: 5))  // The device changed.
        #expect(alignment.take(2_000).mic.count == 1_000)
        #expect(alignment.time(at: 1_000) == 5)
        #expect(alignment.take(2_000).mic == [Float](repeating: 2, count: 1_000))
    }
}

@Suite struct EchoCancellerTests {
    let far = (0..<32_000).map { Float(sin(Double($0) * 0.05)) }

    @Test func removesTheReferenceAndKeepsEverySample() async {
        // Mic = near + far; the model subtracts the reference it's given.
        let near = (0..<32_000).map { Float($0 % 7) * 0.01 }
        let mic = zip(near, far).map { $0 + $1 }
        let model = SubtractingModel()
        // A long wait: the test's streams can deliver the mic well ahead of the reference.
        let canceller = EchoCanceller(options: .init(maxReferenceWait: 100, maxBacklog: nil, waitForModel: true, gate: nil), makeModel: { model })
        let out = await collect(canceller.run(mic: stream(chunks(mic, size: 1_365, start: 100)), reference: stream(chunks(far, size: 480, start: 100))))
        let cleaned = out.flatMap(\.samples)
        #expect(cleaned.count == mic.count)
        #expect(zip(cleaned, near).allSatisfy { abs($0 - $1) < 1e-5 })
        #expect(out.first?.hostTime == 100)
        #expect(await model.calls > 1)
    }

    @Test func usesTheRawMicWhileTheCallIsQuiet() async {
        // The call talks for the first second, then is silent; the "model" outputs zeros.
        struct Zeroing: EchoModel {
            func enhance(mic: [Float], reference: [Float]) async throws -> [Float] { [Float](repeating: 0, count: mic.count) }
            func flush() async throws -> [Float] { [] }
            func reset() async throws {}
        }
        let reference = Array(far[0..<16_000]) + [Float](repeating: 0, count: 16_000)
        let mic = [Float](repeating: 0.25, count: 32_000)
        let canceller = EchoCanceller(options: .init(maxReferenceWait: 100, maxBacklog: nil, waitForModel: true), makeModel: { Zeroing() })
        let cleaned = await collect(canceller.run(mic: stream(chunks(mic, size: 1_365, start: 0)), reference: stream(chunks(reference, size: 480, start: 0))))
            .flatMap(\.samples)
        #expect(cleaned.count == mic.count)
        #expect(cleaned[1_000..<16_000].allSatisfy { $0 == 0 })  // While the call talks: the cleaned mic.
        #expect(cleaned[30_000...].allSatisfy { abs($0 - 0.25) < 0.001 })  // After the hold and release: raw.
    }

    @Test func passesTheRawMicThroughWhenTheModelIsMissing() async {
        let events = Events()
        let canceller = EchoCanceller(makeModel: { throw CocoaError(.fileNoSuchFile) }, onEvent: { events.add($0) })
        let out = await collect(canceller.run(mic: stream(chunks(far, size: 1_000, start: 3)), reference: stream(chunks(far, size: 700, start: 3))))
        #expect(out.flatMap(\.samples) == far)
        #expect(out.first?.hostTime == 3)
        #expect(events.all.count <= 1)
    }

    @Test func aFailingModelHandsOverToTheRawMic() async {
        let events = Events()
        let model = SubtractingModel(lag: 256, failAfter: 2)
        let canceller = EchoCanceller(options: .init(maxBacklog: nil, waitForModel: true), makeModel: { model }, onEvent: { events.add($0) })
        let silence = [Float](repeating: 0, count: far.count)
        let out = await collect(canceller.run(mic: stream(chunks(far, size: 1_000, start: 0)), reference: stream(chunks(silence, size: 1_000, start: 0))))
        // Reference silent: cleaned == raw either way, and nothing is lost or repeated.
        #expect(out.flatMap(\.samples) == far)
        #expect(events.all.count == 1)
        if case .modelFailed = events.all.first {} else { Issue.record("expected modelFailed, got \(events.all)") }
    }

    @Test func fallingBehindPassesTheBacklogThrough() async {
        let events = Events()
        let model = SubtractingModel(lag: 0, delay: .milliseconds(30))
        let canceller = EchoCanceller(
            options: .init(maxBacklog: 0.5, step: 1_024, waitForModel: true), makeModel: { model }, onEvent: { events.add($0) })
        let silence = [Float](repeating: 0, count: far.count)
        let out = await collect(canceller.run(mic: stream(chunks(far, size: 1_000, start: 0)), reference: stream(chunks(silence, size: 1_000, start: 0))))
        #expect(out.flatMap(\.samples) == far)  // In order, every sample once.
        #expect(events.all.contains(.fellBehind))
        #expect(await model.resets >= 1)
    }

    @Test func keepsTheMicTimesAcrossADiscontinuity() async {
        let model = SubtractingModel()
        let canceller = EchoCanceller(options: .init(waitForModel: true), makeModel: { model })
        let mic = [
            AudioChunk(samples: [Float](repeating: 1, count: 5_000), hostTime: 10),
            AudioChunk(samples: [Float](repeating: 1, count: 5_000), hostTime: 20),
        ]
        let out = await collect(canceller.run(mic: stream(mic), reference: stream([])))
        #expect(out.flatMap(\.samples).count == 10_000)
        let second = out.first { $0.hostTime >= 20 }
        #expect(second?.hostTime == 20)
        #expect(out.filter { $0.hostTime < 20 }.reduce(0) { $0 + $1.samples.count } == 5_000)
    }
}

/// Records what the recorder hands it and returns the mic with every sample halved.
private final class HalvingCanceller: EchoCancelling, @unchecked Sendable {
    let recording = Mutex<URL?>(nil)
    let referenceCount = Mutex(0)

    func cancel(mic: AsyncStream<AudioChunk>, reference: AsyncStream<AudioChunk>, recording url: URL?) -> AsyncStream<AudioChunk> {
        recording.withLock { $0 = url }
        return AsyncStream { continuation in
            Task {
                for await chunk in reference { self.referenceCount.withLock { $0 += chunk.samples.count } }
            }
            Task {
                for await chunk in mic { continuation.yield(AudioChunk(samples: chunk.samples.map { $0 / 2 }, hostTime: chunk.hostTime)) }
                continuation.finish()
            }
        }
    }
}

/// Can't create the Me track.
private struct FailingCanceller: EchoCancelling {
    func cancel(mic: AsyncStream<AudioChunk>, reference: AsyncStream<AudioChunk>, recording url: URL?) throws -> AsyncStream<AudioChunk> {
        throw CocoaError(.fileWriteNoPermission)
    }
}

/// Remembers the recording URL each start was given.
private final class RecordingSource: AudioSource, @unchecked Sendable {
    let chunks: [AudioChunk]
    let recordedTo = Mutex<URL??>(nil)

    init(_ chunks: [AudioChunk]) { self.chunks = chunks }

    func start(recording: URL?) throws -> AsyncStream<AudioChunk> {
        recordedTo.withLock { $0 = .some(recording) }
        return stream(chunks)
    }

    func stop() {}
}

@Suite struct MeetingRecorderEchoTests {
    @Test func transcribesAndSavesTheCleanedMic() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "mindora-echo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let me = RecordingSource([AudioChunk(samples: [2] + [Float](repeating: 0, count: 15_999), hostTime: 100)])
        let them = RecordingSource([AudioChunk(samples: [Float](repeating: 0.5, count: 8_000), hostTime: 100)])
        let echo = HalvingCanceller()
        // The cleaned mic's first sample is 1, which the scripted transcriber reads as text.
        let recorder = MeetingRecorder(
            app: "teams", meetingsFolder: base, me: me, them: them,
            transcriber: { ScriptedTranscriber(words: [1: "cleaned", 2: "raw", 0.5: "them"]) },
            clock: { 100 }, echo: echo)
        _ = try await recorder.start()
        await recorder.waitForSourcesToEnd()
        let record = await recorder.stop()
        #expect(record.transcript.filter { $0.speaker == .me }.map(\.text) == ["cleaned"])
        #expect(record.transcript.filter { $0.speaker == .them }.map(\.text) == ["them"])
        #expect(me.recordedTo.withLock { $0 } == .some(nil))  // The source saves nothing; the canceller saves me.caf.
        #expect(echo.recording.withLock { $0 }?.lastPathComponent == "me.caf")
        #expect(them.recordedTo.withLock { $0 }??.lastPathComponent == "them.caf")
        try await Task.sleep(for: .milliseconds(50))
        #expect(echo.referenceCount.withLock { $0 } == 8_000)  // The call's audio reached the canceller as well.
    }

    /// The canceller is the only writer of me.caf: if it can't create it, the meeting doesn't start.
    @Test func failsToStartWhenTheMeTrackCantBeSaved() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "mindora-echo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let me = RecordingSource([AudioChunk(samples: [Float](repeating: 0, count: 1_600), hostTime: 100)])
        let them = RecordingSource([AudioChunk(samples: [Float](repeating: 0, count: 1_600), hostTime: 100)])
        let recorder = MeetingRecorder(
            app: "teams", meetingsFolder: base, me: me, them: them,
            transcriber: { ScriptedTranscriber(words: [:]) }, clock: { 100 }, echo: FailingCanceller())
        await #expect(throws: CocoaError.self) { _ = try await recorder.start() }
        let left = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
        #expect(left.isEmpty)  // Cleaned up: it mustn't look interrupted on the next launch.
    }
}
