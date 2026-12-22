import AVFoundation
import Foundation
import MindoraCore
import Testing
@testable import MindoraPlatform

@Suite struct CrashSafeAudioTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-audio-\(UUID().uuidString)", directoryHint: .isDirectory)

    /// 48 kHz stereo like a call tap, `seconds` long, as 100 ms buffers.
    func feed(_ processor: TrackProcessor, seconds: Int) {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        for index in 0..<(seconds * 10) {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
            buffer.frameLength = 4_800
            for channel in 0..<2 {
                for frame in 0..<4_800 { buffer.floatChannelData![channel][frame] = Float(sin(Double(index * 4_800 + frame) * 0.06)) * 0.3 }
            }
            processor.process(buffer, time: Double(index) / 10)
        }
    }

    func seconds(_ url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        return Double(file.length) / file.processingFormat.sampleRate
    }

    @Test func aTrackThatWasNeverClosedStillPlays() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (stream, continuation) = AsyncStream.makeStream(of: AudioChunk.self)
        _ = stream
        let url = folder.appending(path: "them.caf")
        let processor = try TrackProcessor(continuation: continuation, recording: url)
        feed(processor, seconds: 3)
        processor.drain()
        // No finish(): the file is in the state a crash or kill -9 would leave it.
        #expect(abs(try seconds(url) - 3) < 0.1)
    }

    @Test func pausingWritesSilenceSoTheClockStaysInStep() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (stream, continuation) = AsyncStream.makeStream(of: AudioChunk.self)
        let url = folder.appending(path: "me.caf")
        let processor = try TrackProcessor(continuation: continuation, recording: url)
        feed(processor, seconds: 1)
        processor.setPaused(true)
        feed(processor, seconds: 2)
        processor.setPaused(false)
        feed(processor, seconds: 1)
        processor.finish()
        #expect(abs(try seconds(url) - 4) < 0.1)  // Paused time is there, as silence…
        var spoken = 0.0
        var silent = 0.0
        for await chunk in stream {  // finish() ended the stream.
            if chunk.samples.allSatisfy({ $0 == 0 }) { silent += chunk.duration } else { spoken += chunk.duration }
        }
        #expect(abs(spoken - 2) < 0.1)  // …only unpaused audio reached transcription,
        #expect(abs(silent - 2) < 0.1)  // with silence for the pause, so a cut sentence ends.
    }

    @Test func finalizingConvertsToAACAndRemovesTheCAF() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (_, continuation) = AsyncStream.makeStream(of: AudioChunk.self)
        let processor = try TrackProcessor(continuation: continuation, recording: folder.appending(path: "me.caf"))
        feed(processor, seconds: 2)
        processor.finish()
        #expect(abs((AudioFinalizer.duration(folder: folder) ?? 0) - 2) < 0.1)
        try AudioFinalizer.finalize(folder: folder)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "me.caf").path))
        #expect(abs(try seconds(folder.appending(path: "me.m4a")) - 2) < 0.15)
        try AudioFinalizer.finalize(folder: folder)  // Nothing left to do: fine.
    }

    @Test func setsABrokenTrackAsideAndStillConvertsTheOther() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (_, continuation) = AsyncStream.makeStream(of: AudioChunk.self)
        let processor = try TrackProcessor(continuation: continuation, recording: folder.appending(path: "them.caf"))
        feed(processor, seconds: 1)
        processor.finish()
        try Data("not audio".utf8).write(to: folder.appending(path: "me.caf"))
        #expect(throws: PermanentJobFailure.self) { try AudioFinalizer.finalize(folder: folder) }
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "them.m4a").path))
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "me.caf.broken").path))
    }
}
