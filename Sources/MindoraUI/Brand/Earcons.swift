import AppKit
import Foundation

/// Mindora's three optional sounds (B1, rule 4): recording starts, recording stops, an error. Off by
/// default (`shell.sounds`). Each is synthesized here, not shipped as a recording, so there's
/// nothing to license: soft sine tones with a quick attack and a gentle decay, quiet (about
/// -18 dBFS). Rendered once, lazily, into WAV data that `NSSound` plays, so no audio engine stays
/// running between sounds (B's idle budget).
@MainActor
public final class Earcons {
    public static let shared = Earcons()

    public enum Sound: String, CaseIterable, Sendable {
        /// Two rising notes.
        case recordStart
        /// The same two, falling.
        case recordStop
        /// Two low, short notes.
        case error
    }

    /// Follows `shell.sounds`; nothing plays while it's off.
    public var enabled = false
    /// Whether a meeting is being captured now. While it is, a sound plays only into headphones, so
    /// the recording and the call never hear it (B1 review). Set by the app.
    public var capturing: @MainActor () -> Bool = { false }
    /// Whether what plays now is heard only by you: headphones, AirPods. Set by the app.
    public var privateOutput: @MainActor () -> Bool = { false }

    private var sounds: [Sound: NSSound] = [:]
    private var previewTask: Task<Void, Never>?

    private init() {}

    /// Plays `sound` if sounds are on, and never through speakers into a meeting being captured.
    public func play(_ sound: Sound) {
        guard Self.shouldPlay(enabled: enabled, capturing: capturing(), privateOutput: privateOutput()) else { return }
        play(now: sound)
    }

    nonisolated static func shouldPlay(enabled: Bool, capturing: Bool, privateOutput: Bool) -> Bool {
        enabled && (!capturing || privateOutput)
    }

    /// Plays each sound once, a moment apart: what turning Sounds on does, so you hear what you chose.
    public func preview() {
        previewTask?.cancel()
        previewTask = Task { @MainActor [weak self] in
            for sound in Sound.allCases {
                guard let self, !Task.isCancelled else { return }
                self.play(now: sound)
                try? await Task.sleep(for: .milliseconds(650))
            }
        }
    }

    private func play(now sound: Sound) {
        let player = sounds[sound] ?? NSSound(data: Self.wav(Self.samples(sound)))
        guard let player else { return }
        sounds[sound] = player
        player.stop()
        player.play()
    }

    nonisolated static let sampleRate = 44_100.0

    /// The sound's notes as (start, frequency, length) in seconds and hertz.
    nonisolated static func notes(_ sound: Sound) -> [(start: Double, frequency: Double, length: Double)] {
        switch sound {
        case .recordStart: [(0, 784, 0.16), (0.09, 1_175, 0.22)]  // G5, then D6.
        case .recordStop: [(0, 1_175, 0.16), (0.09, 784, 0.22)]
        case .error: [(0, 330, 0.12), (0.14, 262, 0.16)]  // E4, then C4.
        }
    }

    /// Mono samples for `sound`, peaking at 0.125 (-18 dBFS).
    nonisolated static func samples(_ sound: Sound) -> [Float] {
        let notes = notes(sound)
        let total = (notes.map { $0.start + $0.length }.max() ?? 0) + 0.05
        var out = [Float](repeating: 0, count: Int(total * sampleRate))
        for note in notes {
            let first = Int(note.start * sampleRate)
            let count = Int(note.length * sampleRate)
            for i in 0..<count where first + i < out.count {
                let t = Double(i) / sampleRate
                // A 5 ms attack, then an exponential decay; a soft second partial for warmth.
                let envelope = min(1, t / 0.005) * exp(-t / (note.length * 0.32))
                let tone = sin(2 * .pi * note.frequency * t) + 0.18 * sin(4 * .pi * note.frequency * t)
                out[first + i] += Float(envelope * tone)
            }
        }
        let peak = out.map { abs($0) }.max() ?? 1
        let gain = peak > 0 ? 0.125 / peak : 0
        return out.map { $0 * gain }
    }

    /// 16-bit mono PCM in a WAV container, which `NSSound` reads from memory.
    nonisolated static func wav(_ samples: [Float]) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        let rate = UInt32(sampleRate)
        let bytes = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36) + bytes)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))  // PCM
        append(UInt16(1))  // mono
        append(rate)
        append(rate * 2)  // bytes a second
        append(UInt16(2))  // bytes a frame
        append(UInt16(16))  // bits a sample
        data.append(contentsOf: Array("data".utf8))
        append(bytes)
        for sample in samples {
            append(Int16(max(-1, min(1, sample)) * Float(Int16.max)))
        }
        return data
    }
}
