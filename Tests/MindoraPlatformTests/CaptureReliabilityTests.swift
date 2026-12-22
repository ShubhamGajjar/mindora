import AVFoundation
import Foundation
import MindoraCore
import Synchronization
import Testing
@testable import MindoraPlatform

/// R3: no call tap after Stop, gaps filled with silence in host time, mic restarts with backoff,
/// and write failures reported and made up for.
@Suite struct CaptureReliabilityTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-capture-\(UUID().uuidString)", directoryHint: .isDirectory)

    // MARK: Call tap lifecycle (item 4)

    @Test func aRetryMadeBeforeStopIsStaleAfterIt() {
        var lifecycle = TapLifecycle()
        let run = lifecycle.start()
        #expect(lifecycle.isCurrent(run))
        #expect(lifecycle.shouldRetry(run, hasTap: false))
        #expect(!lifecycle.shouldRetry(run, hasTap: true))  // A working tap needs no retry.
        lifecycle.stop()
        // The retry scheduled two seconds ago fires now: it must not build anything.
        #expect(!lifecycle.isCurrent(run))
        #expect(!lifecycle.shouldRetry(run, hasTap: false))
        #expect(!lifecycle.adopts(run))
        // Nor once the next recording has started.
        let next = lifecycle.start()
        #expect(!lifecycle.isCurrent(run))
        #expect(lifecycle.isCurrent(next) && lifecycle.adopts(next))
    }

    @Test func aTapBuiltForAnEndedRunIsNotAdopted() {
        var lifecycle = TapLifecycle()
        let run = lifecycle.start()
        // The build was under way when Stop ended the run.
        lifecycle.stop()
        #expect(!lifecycle.adopts(run))
    }

    // MARK: Gaps (item 6)

    @Test func theTimelineFindsGapsButNotJitter() {
        var timeline = TrackTimeline()
        #expect(timeline.gap(before: 10, duration: 0.1) == 0)  // The first buffer starts the track.
        #expect(timeline.gap(before: 10.1, duration: 0.1) == 0)  // Follows on.
        #expect(timeline.gap(before: 10.35, duration: 0.1) == 0)  // 0.15 s late: jitter…
        #expect(abs((timeline.expectedNext ?? 0) - 10.3) < 1e-9)  // …so the expectation moves on by the buffer, not to its time.
        #expect(abs(timeline.gap(before: 12.3, duration: 0.1) - 2.0) < 1e-9)  // A restart: 2 s of silence.
        #expect(abs((timeline.expectedNext ?? 0) - 12.4) < 1e-9)
        #expect(timeline.gap(before: 12.0, duration: 0.1) == 0)  // Early (an overlap): kept, nothing added.
        #expect(abs((timeline.expectedNext ?? 0) - 12.5) < 1e-9)
    }

    @Test func aBogusTimestampCantFillTheDisk() {
        // Review fix: a buffer without a valid host time (0) doesn't anchor the timeline.
        var timeline = TrackTimeline()
        #expect(timeline.gap(before: 0, duration: 0.1) == 0)
        #expect(timeline.gap(before: 200_000, duration: 0.1) == 0)
        // Nor makes a gap later: it follows the audio before it.
        #expect(timeline.gap(before: 0, duration: 0.1) == 0)
        #expect(timeline.gap(before: 200_000.2, duration: 0.1) == 0)
        // A real gap is still capped.
        #expect(timeline.gap(before: 210_000, duration: 0.1) == TrackTimeline.maxGap)
    }

    @Test func downloadsMoveIntoPlaceWholeReplacingWhatWasThere() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "mindora-stage-\(UUID().uuidString)")
        let staging = root.appending(path: "staging/repo")
        let folder = root.appending(path: "models/repo")
        try FileManager.default.createDirectory(at: staging.appending(path: "Model.mlmodelc"), withIntermediateDirectories: true)
        try Data("new".utf8).write(to: staging.appending(path: "Model.mlmodelc/weights.bin"))
        try Data("vocab".utf8).write(to: staging.appending(path: "vocab.json"))
        try FileManager.default.createDirectory(at: folder.appending(path: "Model.mlmodelc"), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: folder.appending(path: "Model.mlmodelc/weights.bin"))
        try Data("other".utf8).write(to: folder.appending(path: "Other.bin"))
        try SpeechDownloads.moveIntoPlace(from: staging, to: folder)
        #expect(try String(contentsOf: folder.appending(path: "Model.mlmodelc/weights.bin"), encoding: .utf8) == "new")
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "vocab.json").path))
        // What the download didn't bring stays.
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "Other.bin").path))
        try? FileManager.default.removeItem(at: root)
    }

    /// 48 kHz stereo like a call tap: `count` 100 ms buffers starting at `start` seconds.
    func feed(_ processor: TrackProcessor, from start: Double, buffers count: Int) {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        for index in 0..<count {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
            buffer.frameLength = 4_800
            for channel in 0..<2 {
                for frame in 0..<4_800 { buffer.floatChannelData![channel][frame] = Float(sin(Double(index * 4_800 + frame) * 0.06)) * 0.3 + 0.01 }
            }
            processor.process(buffer, time: start + Double(index) / 10)
        }
    }

    func seconds(_ url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        return Double(file.length) / file.processingFormat.sampleRate
    }

    @Test func aGapBecomesSilenceInTheFileAndASecondOfItInTheStream() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (stream, continuation) = AsyncStream.makeStream(of: AudioChunk.self)
        let url = folder.appending(path: "me.caf")
        let processor = try TrackProcessor(continuation: continuation, recording: url)
        feed(processor, from: 100, buffers: 10)  // 100.0–101.0 s
        feed(processor, from: 104, buffers: 10)  // The mic came back 3 s later.
        processor.finish()
        #expect(abs(try seconds(url) - 5) < 0.05)  // 1 + 3 + 1: still in step with the other track.
        var spoken = 0.0
        var silences: [(time: Double, duration: Double)] = []
        for await chunk in stream {
            if chunk.samples.allSatisfy({ $0 == 0 }) { silences.append((chunk.hostTime, chunk.duration)) } else { spoken += chunk.duration }
        }
        #expect(abs(spoken - 2) < 0.05)
        #expect(silences.count == 1)
        #expect(abs((silences.first?.duration ?? 0) - TrackProcessor.streamGapSilence) < 0.001)  // Enough to end a cut sentence.
        #expect(abs((silences.first?.time ?? 0) - 101) < 0.001)  // Timed from where the gap began.
    }

    @Test func pauseAndGapsTogetherKeepTheClock() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (_, continuation) = AsyncStream.makeStream(of: AudioChunk.self)
        let url = folder.appending(path: "them.caf")
        let processor = try TrackProcessor(continuation: continuation, recording: url)
        feed(processor, from: 0, buffers: 10)
        processor.setPaused(true)
        feed(processor, from: 1.5, buffers: 10)  // A 0.5 s gap while paused.
        processor.setPaused(false)
        feed(processor, from: 2.5, buffers: 10)
        processor.finish()
        #expect(abs(try seconds(url) - 3.5) < 0.05)
    }

    // MARK: Write failures (item 5)

    @Test func failedWritesAreReportedAndMadeUpWithSilence() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let failing = Mutex(true)
        let health = TrackHealth()
        let (_, continuation) = AsyncStream.makeStream(of: AudioChunk.self)
        let url = folder.appending(path: "me.caf")
        let processor = try TrackProcessor(
            continuation: continuation, recording: url, health: health,
            writeFile: { file, buffer in
                if failing.withLock({ $0 }) { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
                try file.write(from: buffer)
            })
        feed(processor, from: 0, buffers: 10)
        processor.drain()
        #expect(health.notSavingReason == "the disk is full")
        #expect(health.failures == 10)
        // The lost second, owed as silence (less the resampler's first few milliseconds, which it holds back).
        let owed = processor.owedSilenceFrames()
        #expect(abs(owed - 16_000) < 400, "owed \(owed)")

        failing.withLock { $0 = false }  // Space is freed.
        feed(processor, from: 1, buffers: 10)
        processor.finish()
        #expect(health.notSavingReason == nil)
        #expect(abs(try seconds(url) - 2) < 0.05)  // The lost second came back as silence: still in step.
    }

    @Test func diskFullReadsPlainly() {
        #expect(TrackProcessor.describe(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))) == "the disk is full")
        #expect(TrackProcessor.describe(NSError(domain: NSOSStatusErrorDomain, code: -34)) == "the disk is full")
        #expect(TrackProcessor.describe(CocoaError(.fileWriteOutOfSpace)) == "the disk is full")
        #expect(TrackProcessor.describe(NSError(domain: NSOSStatusErrorDomain, code: -50)) == "the file couldn't be written (NSOSStatusErrorDomain -50)")
    }

    // MARK: Mic restarts (item 6)

    @Test func restartsBackOffThenWarn() {
        var backoff = RestartBackoff()
        #expect(backoff.failed() == 0.5)
        #expect(!backoff.shouldWarn)  // One failure: maybe just a device settling.
        #expect(backoff.failed() == 1)
        #expect(backoff.shouldWarn)  // Two in a row: tell the person.
        #expect([backoff.failed(), backoff.failed(), backoff.failed(), backoff.failed(), backoff.failed()] == [2, 4, 8, 10, 10])
        backoff.succeeded()
        #expect(!backoff.shouldWarn)
        #expect(backoff.failed() == 0.5)
    }

    @Test func restartsThatKeepComingAreSpacedOut() {
        var backoff = RestartBackoff()
        #expect(backoff.settleDelay(at: 0, settle: 0.3) == 0.3)
        backoff.restarted(at: 0)
        backoff.restarted(at: 1)
        #expect(backoff.settleDelay(at: 2, settle: 0.3) == 0.3)  // Two in ten seconds: a device settling.
        backoff.restarted(at: 2)
        #expect(abs(backoff.settleDelay(at: 3, settle: 0.3) - 0.6) < 1e-9)  // A third: it might be a loop.
        backoff.restarted(at: 3)
        backoff.restarted(at: 4)
        #expect(abs(backoff.settleDelay(at: 5, settle: 0.3) - 2.4) < 1e-9)
        for second in 5..<10 { backoff.restarted(at: Double(second)) }
        #expect(backoff.settleDelay(at: 9.5, settle: 0.3) == RestartBackoff.longest)
        #expect(backoff.settleDelay(at: 30, settle: 0.3) == 0.3)  // Quiet for a while: back to normal.
    }
}

/// Recordings were CAF files named .m4a (the temporary ".partial" name made AVAudioFile choose CAF),
/// which AVPlayer refuses: written right now, and old ones repaired in place.
@Suite struct RecordingContainerTests {
    func caf(at url: URL) throws {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000]
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000)!
        buffer.frameLength = 16_000
        for frame in 0..<16_000 { buffer.floatChannelData![0][frame] = Float(sin(Double(frame) * 0.05)) * 0.3 }
        let temp = url.deletingLastPathComponent().appending(path: "old.m4a.partial")
        do {
            let file = try AVAudioFile(forWriting: temp, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buffer)
        }
        try FileManager.default.moveItem(at: temp, to: url)
    }

    @Test func oldCAFNamedM4AIsRepairedIntoARealMPEG4File() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-container-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "recording.m4a")
        try caf(at: url)
        #expect(AudioFinalizer.isCAF(url))
        #expect(AudioFinalizer.repairContainers(in: folder) == 1)
        #expect(!AudioFinalizer.isCAF(url))
        let playable = try await AVURLAsset(url: url).load(.isPlayable)
        #expect(playable)
        #expect(try AVAudioFile(forReading: url).length > 15_000)
    }

    @Test func theTemporaryNameKeepsTheExtension() {
        #expect(AudioFinalizer.partial(for: URL(fileURLWithPath: "/m/recording.m4a")).lastPathComponent == ".recording.partial.m4a")
    }
}
