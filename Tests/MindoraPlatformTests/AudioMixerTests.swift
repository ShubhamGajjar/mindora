import AVFoundation
import Foundation
import MindoraCore
import Testing
@testable import MindoraPlatform

@Suite struct AudioMixerTests {
    /// A tone of `seconds` at `rate`, written as an AAC track like the finished meeting tracks.
    func track(_ url: URL, seconds: Double, rate: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let file = try AVAudioFile(
            forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000])
        let frames = AVAudioFrameCount(seconds * rate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = 0.3 * sin(Float(i) * 2 * .pi * 440 / Float(rate)) }
        try file.write(from: buffer)
    }

    @Test func mixesBothSidesLinedUp() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-mix-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try track(folder.appending(path: "me.m4a"), seconds: 3, rate: 16_000)
        try track(folder.appending(path: "them.m4a"), seconds: 3, rate: 48_000)  // An imported track at another rate.
        try TrackStarts(them: 2).save(in: folder)  // Them started 2 s late.
        let output = folder.appending(path: "recording.m4a")
        try AudioMixer.mix(folder: folder, to: output)
        let mixed = try AVAudioFile(forReading: output)
        let seconds = Double(mixed.length) / mixed.processingFormat.sampleRate
        #expect(abs(seconds - 5) < 0.3)  // 2 s delay + 3 s of Them.
        #expect(mixed.processingFormat.channelCount == 1)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: ".recording.m4a.partial").path))
    }

    /// A stereo track with its voice only in the right channel still reaches the mix.
    @Test func downmixesStereo() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-mix-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let rate = 48_000.0
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let file = try AVAudioFile(
            forWriting: folder.appending(path: "them.caf"),
            settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true])
        let frames = AVAudioFrameCount(2 * rate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for i in 0..<Int(frames) {
            buffer.floatChannelData![0][i] = 0
            buffer.floatChannelData![1][i] = 0.3 * sin(Float(i) * 2 * .pi * 440 / Float(rate))
        }
        try file.write(from: buffer)
        let output = folder.appending(path: "recording.m4a")
        try await AudioMixer.mixInBackground(folder: folder, to: output)
        let mixed = try AVAudioFile(forReading: output)
        let read = AVAudioPCMBuffer(pcmFormat: mixed.processingFormat, frameCapacity: AVAudioFrameCount(mixed.length))!
        try mixed.read(into: read)
        let samples = UnsafeBufferPointer(start: read.floatChannelData![0], count: Int(read.frameLength))
        let rms = (samples.reduce(0) { $0 + $1 * $1 } / Float(max(samples.count, 1))).squareRoot()
        #expect(rms > 0.05)  // Silence if only the left channel survived.
    }

    @Test func noAudioIsAPermanentFailure() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-mix-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(throws: PermanentJobFailure.self) { try AudioMixer.mix(folder: folder, to: folder.appending(path: "recording.m4a")) }
    }
}
