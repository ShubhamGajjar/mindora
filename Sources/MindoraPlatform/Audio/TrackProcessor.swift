import AVFoundation
import Foundation
import MindoraCore
import Synchronization
import os

/// The host clock that audio timestamps use, in seconds.
public enum HostClock {
    public static func now() -> Double {
        AVAudioTime.seconds(forHostTime: mach_absolute_time())
    }

    /// Seconds for a mach host time, or 0 when the time is unknown (0): `TrackTimeline` then
    /// leaves the gap check out, as R3 meant (Q2: it used to get "now", which anchored the
    /// timeline on a guess). `TrackProcessor` stamps such a buffer with now for the speech engine.
    static func seconds(_ hostTime: UInt64) -> Double {
        hostTime == 0 ? 0 : AVAudioTime.seconds(forHostTime: hostTime)
    }
}

/// Where a track's next audio should start, in host time (R3), so a gap (the mic restarting on
/// another device, a rebuilt tap, a stalled engine) becomes silence and the track stays in step
/// with the other one: `AudioMixer` lines the tracks up by sample count from their start.
///
/// The next buffer is expected where the last one ended. One that starts more than `tolerance`
/// later is a gap; anything closer is jitter, and the expectation simply moves on by the buffer's
/// length. One that starts early (an overlap) is kept whole, never trimmed.
struct TrackTimeline: Sendable, Equatable {
    /// Seconds a buffer may start late before the difference counts as a gap.
    static let tolerance = 0.2
    /// The most silence one gap gets, so a bogus timestamp can't fill the disk.
    static let maxGap: Double = 3_600
    /// Host time just past the audio so far; nil before the first buffer.
    private(set) var expectedNext: Double?

    /// Seconds of silence to put before a buffer that starts at `time` and lasts `duration`.
    /// A buffer without a valid timestamp (0, as the mic and echo canceller pass for an invalid host
    /// time) neither anchors the timeline nor makes a gap: it just follows the audio before it
    /// (review fix: taken as a start, it made the next buffer look an hour late).
    mutating func gap(before time: Double, duration: Double) -> Double {
        guard time > 0, time.isFinite else {
            if let expected = expectedNext { expectedNext = expected + duration }
            return 0
        }
        guard let expected = expectedNext else {
            expectedNext = time + duration
            return 0
        }
        let gap = time - expected
        guard gap > Self.tolerance else {
            expectedNext = expected + duration
            return 0
        }
        expectedNext = time + duration
        return min(gap, Self.maxGap)
    }
}

/// Converts one track's captured buffers to 16 kHz mono for speech models, hands them on,
/// and saves the track (M1.2).
///
/// The track is saved as 16-bit CAF, whose header says "audio until the end of the file", so a
/// crash or `kill -9` loses only what hadn't reached the disk; after a normal stop it's
/// converted to AAC (`AudioFinalizer`). Writes happen on their own queue, so disk I/O never
/// holds up capture. `process` is called from one audio queue at a time.
///
/// R3: a gap in the buffers' host times is filled with silence (all of it in the file, at most
/// `streamGapSilence` in the speech stream), and failed writes are reported to `health`, logged
/// at most once a minute and made up with silence once writes work again.
final class TrackProcessor: @unchecked Sendable {
    /// The most silence a gap sends to the speech engine: enough to end a sentence the gap cut.
    static let streamGapSilence = 1.0
    /// Live chunks shorter than this are held and sent together (review fix): the live queues count
    /// chunks (`AudioChunk.liveBufferLimit`), so a chunk has to stand for some time whatever the
    /// device's buffer size: 12,000 chunks are then at least 10 minutes, never 32 s.
    static let minimumChunk = 0.05
    /// Speech-format samples waiting to make up a chunk, and when the first was captured. Only the
    /// thread calling `process` touches them (no lock on the audio path).
    private var pending: [Float] = []
    private var pendingTime = 0.0

    private let continuation: AsyncStream<AudioChunk>.Continuation
    private let speechFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    /// Used only by the thread calling `process`.
    private var timeline = TrackTimeline()
    private var file: AVAudioFile?
    private let fileName: String
    private let writeQueue = DispatchQueue(label: "dev.mindora.track-writer", qos: .utility)
    /// Frames of silence the file still owes (gaps, and writes that failed); writer queue only.
    private var owedSilence = 0
    /// A second of silence, made once on the writer queue.
    private var silenceBlock: AVAudioPCMBuffer?
    let health: TrackHealth
    /// Writes one buffer to the file, on the writer queue; tests swap in one that fails.
    typealias FileWrite = @Sendable (AVAudioFile, AVAudioPCMBuffer) throws -> Void
    private let writeFile: FileWrite
    /// Set from the control side, read on the audio queue.
    private let paused = Atomic<Bool>(false)
    private let log = Logger(subsystem: "dev.mindora", category: "capture")

    func setPaused(_ value: Bool) {
        paused.store(value, ordering: .relaxed)
    }

    init(
        continuation: AsyncStream<AudioChunk>.Continuation, recording url: URL?, health: TrackHealth = TrackHealth(),
        writeFile: @escaping FileWrite = { file, buffer in try file.write(from: buffer) }
    ) throws {
        self.continuation = continuation
        self.health = health
        self.writeFile = writeFile
        fileName = url?.lastPathComponent ?? ""
        speechFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: AudioChunk.sampleRate, channels: 1, interleaved: false)!
        if let url {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: AudioChunk.sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
            file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        }
    }

    /// `time` is when the buffer's first frame was captured, in host-clock seconds.
    func process(_ buffer: AVAudioPCMBuffer, time captured: Double) {
        guard buffer.frameLength > 0 else { return }
        // An unknown capture time (0) skips the gap check, and the chunk is stamped now (Q2).
        fillGap(timeline.gap(before: captured, duration: Double(buffer.frameLength) / buffer.format.sampleRate), endingAt: captured)
        let time = captured > 0 && captured.isFinite ? captured : HostClock.now()
        if paused.load(ordering: .relaxed) {
            // Silence keeps the file in step with the transcript's clock; nothing is captured.
            let frames = AVAudioFrameCount((Double(buffer.frameLength) * speechFormat.sampleRate / buffer.format.sampleRate).rounded())
            if let silence = AVAudioPCMBuffer(pcmFormat: speechFormat, frameCapacity: max(frames, 1)) {
                silence.frameLength = frames
                // A new buffer's memory isn't promised to be zero (Q2): cleared, so it really is silence.
                if let channels = silence.floatChannelData {
                    for channel in 0..<Int(speechFormat.channelCount) { channels[channel].update(repeating: 0, count: Int(frames)) }
                } else if let channels = silence.int16ChannelData {
                    for channel in 0..<Int(speechFormat.channelCount) { channels[channel].update(repeating: 0, count: Int(frames)) }
                }
                write(silence)
            }
            // Silence to the speech engine as well, so a sentence cut by Pause ends there
            // instead of joining whatever is said after Resume.
            send(AudioChunk(samples: [Float](repeating: 0, count: Int(frames)), hostTime: time))
            return
        }
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: speechFormat)
            converter?.downmix = true
        }
        guard let converter else { return }
        let ratio = speechFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: speechFormat, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow  // Keep the resampler's state for the next buffer.
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0, let samples = output.floatChannelData?[0] else { return }
        send(AudioChunk(samples: Array(UnsafeBufferPointer(start: samples, count: Int(output.frameLength))), hostTime: time))
        write(output)
    }

    /// Audio already at the speech format (16 kHz mono), such as the echo-cancelled mic (M1.8):
    /// handed on and saved as it is.
    func process(speech chunk: AudioChunk) {
        guard !chunk.samples.isEmpty,
            let buffer = AVAudioPCMBuffer(pcmFormat: speechFormat, frameCapacity: AVAudioFrameCount(chunk.samples.count)),
            let channel = buffer.floatChannelData?[0]
        else { return }
        fillGap(timeline.gap(before: chunk.hostTime, duration: chunk.duration), endingAt: chunk.hostTime)
        buffer.frameLength = AVAudioFrameCount(chunk.samples.count)
        chunk.samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: $0.count) }
        send(chunk)
        write(buffer)
    }

    /// A gap of `seconds` before the buffer at `time`: all of it as silence in the file (on the
    /// writer queue, a second at a time), and up to `streamGapSilence` of it to the speech engine,
    /// timed from where the gap began, so a sentence the gap cut ends there.
    private func fillGap(_ seconds: Double, endingAt time: Double) {
        guard seconds > 0 else { return }
        let frames = Int((seconds * AudioChunk.sampleRate).rounded())
        guard frames > 0 else { return }
        writeQueue.async { [self] in owedSilence += frames }
        let streamed = min(frames, Int(Self.streamGapSilence * AudioChunk.sampleRate))
        send(AudioChunk(samples: [Float](repeating: 0, count: streamed), hostTime: time - seconds))
    }

    /// Hands audio to the speech stream in chunks of at least `minimumChunk`. What's still held when
    /// the track finishes (under 50 ms) isn't sent: the file has it, and a line's end comes from the
    /// transcriber's own flush.
    private func send(_ chunk: AudioChunk) {
        if pending.isEmpty { pendingTime = chunk.hostTime }
        pending += chunk.samples
        guard Double(pending.count) / AudioChunk.sampleRate >= Self.minimumChunk else { return }
        continuation.yield(AudioChunk(samples: pending, hostTime: pendingTime))
        pending.removeAll(keepingCapacity: true)
    }

    private func write(_ buffer: AVAudioPCMBuffer) {
        let handOff = HandOff(buffer: buffer)
        writeQueue.async { [self] in
            guard let file else { return }
            do {
                try payOwedSilence(into: file)
                try writeFile(file, handOff.buffer)
                if let failures = health.writeSucceeded() {
                    log.notice("\(self.fileName, privacy: .public) is being written again after \(failures) failed writes")
                }
            } catch {
                // Made up with silence once writes work again, so the track stays in step (capped
                // like a gap: a disk that stays full for hours mustn't owe hours of silence).
                owedSilence = min(owedSilence + Int(handOff.buffer.frameLength), Int(TrackTimeline.maxGap * AudioChunk.sampleRate))
                let failure = health.writeFailed(reason: Self.describe(error), at: HostClock.now())
                if failure.shouldLog {
                    log.error(
                        "\(self.fileName, privacy: .public) isn't being written (\(failure.sinceLastLog) failed writes, \(failure.total) in all): \(Self.describe(error), privacy: .public)")
                }
            }
        }
    }

    /// Writes the silence the file owes, a second at a time; what can't be written stays owed.
    /// Writer queue only.
    private func payOwedSilence(into file: AVAudioFile) throws {
        while owedSilence > 0 {
            if silenceBlock == nil {
                silenceBlock = AVAudioPCMBuffer(pcmFormat: speechFormat, frameCapacity: AVAudioFrameCount(AudioChunk.sampleRate))
            }
            guard let block = silenceBlock, let channel = block.floatChannelData?[0] else { return }
            let count = min(owedSilence, Int(block.frameCapacity))
            channel.update(repeating: 0, count: count)
            block.frameLength = AVAudioFrameCount(count)
            try writeFile(file, block)
            owedSilence -= count
        }
    }

    /// The reason for the meeting UI and the log: "the disk is full", or the error. Never audio.
    static func describe(_ error: any Error) -> String {
        let error = error as NSError
        // ENOSPC as errno or passed through as an OSStatus, Carbon's dskFulErr (-34), or Cocoa's own code.
        let full =
            (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOSPC))
            || (error.domain == NSOSStatusErrorDomain && (error.code == Int(ENOSPC) || error.code == -34))
            || (error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError)
        if full { return "the disk is full" }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying !== error {
            let inner = describe(underlying)
            if inner == "the disk is full" { return inner }
        }
        return "the file couldn't be written (\(error.domain) \(error.code))"
    }

    /// Frames of silence the file still owes (tests).
    func owedSilenceFrames() -> Int {
        writeQueue.sync { owedSilence }
    }

    /// Waits for queued writes (tests read the file afterwards without closing it, as after a crash).
    func drain() {
        writeQueue.sync {}
    }

    func finish() {
        continuation.finish()
        writeQueue.sync { file = nil }  // Everything queued is written, then the file closes.
    }
}

/// A buffer made for one write and never touched again by the audio queue, so passing it to
/// the writing queue can't race.
private struct HandOff: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}
