import AVFoundation
import Foundation
import MindoraCore

/// Mixes a meeting's tracks into one file to listen to (`recording.m4a`): your microphone and
/// every Them track, lined up by `tracks.json` (the Them tap starts a moment after the clock),
/// as mono AAC at 32 kbps and 16 kHz, about 15 MB an hour. The tracks themselves are untouched.
public enum AudioMixer {
    static let sampleRate = 16_000.0
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!

    /// The tracks to mix: `me` and `them*`, the finished `.m4a` or else the crash-safe `.caf`.
    static func tracks(in folder: URL) -> [(url: URL, isThem: Bool)] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        var result: [(URL, Bool)] = []
        for name in names where name.hasPrefix("me.") || name.hasPrefix("them") {
            let url = folder.appending(path: name)
            let ext = url.pathExtension.lowercased()
            guard ["m4a", "caf", "wav"].contains(ext) else { continue }
            // A .caf whose .m4a exists is a leftover; the .m4a wins.
            if ext == "caf", names.contains(url.deletingPathExtension().lastPathComponent + ".m4a") { continue }
            result.append((url, name.hasPrefix("them")))
        }
        return result
    }

    /// `mix` on the concurrent pool, so the caller's actor isn't held for the whole encode.
    @concurrent public static func mixInBackground(folder: URL, to output: URL) async throws {
        try mix(folder: folder, to: output)
    }

    public static func mix(folder: URL, to output: URL) throws {
        let tracks = tracks(in: folder)
        guard !tracks.isEmpty else { throw PermanentJobFailure("no audio to mix") }
        let themStart = TrackStarts.load(from: folder)?.them ?? 0
        var readers: [TrackReader] = []
        for track in tracks {
            // A track that can't be read is left out rather than costing the whole recording.
            if let reader = try? TrackReader(url: track.url, delay: track.isThem ? themStart : 0) { readers.append(reader) }
        }
        guard !readers.isEmpty else { throw PermanentJobFailure("no readable audio to mix") }

        let partial = AudioFinalizer.partial(for: output)  // Keeps the extension, so it's a real .m4a.
        try? FileManager.default.removeItem(at: partial)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000,
        ]
        do {
            let file = try AVAudioFile(forWriting: partial, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let block = AVAudioFrameCount(sampleRate * 10)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: block), let out = buffer.floatChannelData?[0] else {
                throw AudioFinalizer.ConversionFailure("no buffer to mix")
            }
            // Two voices summed can clip; each is scaled so the sum rarely reaches full scale.
            let gain: Float = readers.count > 1 ? 0.8 : 1
            while true {
                var length = 0
                for index in 0..<Int(block) { out[index] = 0 }
                for reader in readers {
                    let samples = try reader.read(Int(block))
                    length = max(length, samples.count)
                    for (index, sample) in samples.enumerated() { out[index] += sample * gain }
                }
                guard length > 0 else { break }
                for index in 0..<length { out[index] = max(-1, min(1, out[index])) }
                buffer.frameLength = AVAudioFrameCount(length)
                try file.write(from: buffer)
            }
        }
        // The mix opens and isn't empty before it replaces an older one (Q2). Tracks with no audio
        // at all make an empty mix every time, so that's final, not worth retrying (review fix).
        let frames: AVAudioFramePosition
        do {
            frames = try AVAudioFile(forReading: partial).length
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        guard frames > 0 else {
            try? FileManager.default.removeItem(at: partial)
            throw PermanentJobFailure("no audio to mix")
        }
        if FileManager.default.fileExists(atPath: output.path) {
            _ = try FileManager.default.replaceItemAt(output, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: output)
        }
    }
}

/// One track read as 16 kHz mono floats, block by block, after `delay` seconds of silence.
final class TrackReader {
    private let file: AVAudioFile
    private let converter: AVAudioConverter?
    private var silence: Int
    private var finished = false
    private let input: AVAudioPCMBuffer

    init(url: URL, delay: Double) throws {
        file = try AVAudioFile(forReading: url)
        let source = file.processingFormat
        converter = source.sampleRate == AudioMixer.sampleRate && source.channelCount == 1 && source.commonFormat == .pcmFormatFloat32
            ? nil : AVAudioConverter(from: source, to: AudioMixer.format)
        converter?.downmix = true  // Stereo to mono sums the channels; otherwise only the first survives.
        silence = max(0, Int(delay * AudioMixer.sampleRate))
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 32_768) else { throw PermanentJobFailure("no buffer") }
        self.input = input
    }

    /// Up to `count` samples; fewer only at the end, none once it's done.
    func read(_ count: Int) throws -> [Float] {
        var result: [Float] = []
        result.reserveCapacity(count)
        if silence > 0 {
            let pad = min(silence, count)
            result += [Float](repeating: 0, count: pad)
            silence -= pad
        }
        while result.count < count, !finished {
            let wanted = AVAudioFrameCount(min(count - result.count, 32_768))
            guard let output = AVAudioPCMBuffer(pcmFormat: AudioMixer.format, frameCapacity: wanted) else { break }
            if let converter {
                var error: NSError?
                let status = converter.convert(to: output, error: &error) { [self] _, state in
                    do {
                        try file.read(into: input)
                    } catch {
                        state.pointee = .endOfStream
                        return nil
                    }
                    guard input.frameLength > 0 else {
                        state.pointee = .endOfStream
                        return nil
                    }
                    state.pointee = .haveData
                    return input
                }
                if let error { throw error }
                if status == .endOfStream || status == .error { finished = true }
            } else {
                do {
                    try file.read(into: output, frameCount: wanted)
                } catch {
                    finished = true
                }
                if output.frameLength == 0 { finished = true }
            }
            if let samples = output.floatChannelData?[0], output.frameLength > 0 {
                result += UnsafeBufferPointer(start: samples, count: Int(output.frameLength))
            } else if converter != nil, !finished {
                finished = true  // No progress: stop rather than spin.
            }
        }
        return result
    }
}
