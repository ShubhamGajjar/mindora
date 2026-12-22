import AVFoundation
import Foundation
import MindoraObjC
import os

/// The intro's sound (REL1), made here rather than shipped as a recording, so there's nothing to
/// license: a warm pad that swells with the black, bell tones as the m is written and the name
/// appears, a soft pluck for each chapter, and a whoosh with a last chime as everything drains
/// into the notch. Rendered once into two buffers (the story, and the handoff, which Skip plays
/// at once), then played through a hall reverb. Quiet: it peaks around -12 dBFS.
final class IntroSound {
    nonisolated static let sampleRate = 44_100.0

    /// Both parts as plain samples, worked out off the main thread (`render()`).
    struct Rendered: Sendable {
        var story: (left: [Float], right: [Float])
        var handoff: (left: [Float], right: [Float])
    }

    /// The samples for both parts; about a fifth of a second's work, so off the main thread.
    nonisolated static func render() -> Rendered {
        func make(seconds: Double, _ body: (inout [Float], inout [Float]) -> Void) -> (left: [Float], right: [Float]) {
            var left = [Float](repeating: 0, count: Int(seconds * sampleRate))
            var right = left
            body(&left, &right)
            normalize(&left, &right, peak: 0.25)
            return (left, right)
        }
        return Rendered(
            story: make(seconds: IntroTimeline.duration + 1.5, renderStory),
            handoff: make(seconds: 3.2, renderHandoff))
    }

    /// The whole story up to the handoff, with the pad's release running on past it.
    let story: AVAudioPCMBuffer
    /// The handoff's whoosh and last chime: played at the handoff, or at once on Skip.
    let handoff: AVAudioPCMBuffer

    private let engine = AVAudioEngine()
    private let storyPlayer = AVAudioPlayerNode()
    private let handoffPlayer = AVAudioPlayerNode()
    private let reverb = AVAudioUnitReverb()
    /// Both players meet here first: the reverb has one input, and connecting the second player to
    /// it unplugged the first, whose play() then raised (2026-12-21).
    private let submix = AVAudioMixerNode()
    private var handoffPlayed = false

    /// Loads the rendered samples; nil when audio can't be set up.
    init?(_ rendered: Rendered) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 2),
            let story = Self.buffer(format: format, rendered.story),
            let handoff = Self.buffer(format: format, rendered.handoff)
        else { return nil }
        self.story = story
        self.handoff = handoff
        let (engine, storyPlayer, handoffPlayer, reverb, submix) = (engine, storyPlayer, handoffPlayer, reverb, submix)
        // AVFAudio raises Objective-C exceptions for a graph it refuses; caught, the intro is silent.
        guard Self.safely({
            reverb.loadFactoryPreset(.largeHall)
            reverb.wetDryMix = 28
            engine.attach(storyPlayer)
            engine.attach(handoffPlayer)
            engine.attach(reverb)
            engine.attach(submix)
            engine.connect(storyPlayer, to: submix, fromBus: 0, toBus: 0, format: format)
            engine.connect(handoffPlayer, to: submix, fromBus: 0, toBus: 1, format: format)
            engine.connect(submix, to: reverb, format: format)
            engine.connect(reverb, to: engine.mainMixerNode, format: format)
        }) else { return nil }
    }

    /// Starts the story now. Silent when audio won't start: a player started on an engine that
    /// isn't running raises an exception that took the whole app down (2026-12-21).
    func start() {
        do {
            try engine.start()
        } catch {
            return
        }
        let (engine, storyPlayer, story) = (engine, storyPlayer, story)
        _ = Self.safely {
            guard engine.isRunning else { return }
            storyPlayer.scheduleBuffer(story, at: nil)
            storyPlayer.play()
        }
    }

    /// Both players reach the reverb: what a play() needs not to raise (tested without playing).
    var playersConnected: Bool {
        [storyPlayer, handoffPlayer].allSatisfy { player in
            engine.outputConnectionPoints(for: player, outputBus: 0).contains { $0.node === submix }
        } && engine.outputConnectionPoints(for: submix, outputBus: 0).contains { $0.node === reverb }
    }

    /// Runs AVFAudio calls, catching the Objective-C exceptions Swift can't. False when one was raised.
    private static func safely(_ work: () -> Void) -> Bool {
        guard let exception = MindoraCatchException(work) else { return true }
        Logger(subsystem: "dev.mindora", category: "intro").error("The intro's sound stopped: \(exception.name.rawValue, privacy: .public) \(exception.reason ?? "", privacy: .public)")
        return false
    }

    /// The handoff's sound: at its time in the story, or at once on Skip (the story fading out
    /// over a quarter second first).
    func playHandoff(skipped: Bool) {
        guard engine.isRunning, !handoffPlayed else { return }
        handoffPlayed = true
        if skipped {
            fade(storyPlayer, over: 0.25)
        }
        let (engine, handoffPlayer, handoff) = (engine, handoffPlayer, handoff)
        _ = Self.safely {
            guard engine.isRunning else { return }
            handoffPlayer.scheduleBuffer(handoff, at: nil)
            handoffPlayer.play()
        }
    }

    /// Stops everything once the last chime's tail has rung out.
    func finish(after seconds: Double = 2.5) {
        Task { @MainActor [self] in
            try? await Task.sleep(for: .seconds(seconds))
            let (storyPlayer, handoffPlayer, engine) = (storyPlayer, handoffPlayer, engine)
            _ = Self.safely {
                storyPlayer.stop()
                handoffPlayer.stop()
                engine.stop()
            }
        }
    }

    private func fade(_ player: AVAudioPlayerNode, over seconds: Double) {
        Task { @MainActor in
            let steps = 10
            for step in 1...steps {
                player.volume = Float(1 - Double(step) / Double(steps))
                try? await Task.sleep(for: .seconds(seconds / Double(steps)))
            }
            _ = Self.safely { player.stop() }
        }
    }

    // MARK: Rendering (pure, tested)

    private static func buffer(format: AVAudioFormat, _ samples: (left: [Float], right: [Float])) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(samples.left.count)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames), let channels = buffer.floatChannelData
        else { return nil }
        buffer.frameLength = frames
        samples.left.withUnsafeBufferPointer { channels[0].update(from: $0.baseAddress!, count: Int(frames)) }
        samples.right.withUnsafeBufferPointer { channels[1].update(from: $0.baseAddress!, count: Int(frames)) }
        return buffer
    }

    /// The pad (D major, open voicing), bells at the m and the name, a pluck per chapter, and the
    /// pad's swell for the promise.
    nonisolated static func renderStory(_ left: inout [Float], _ right: inout [Float]) {
        let release = IntroTimeline.handoffStart
        // D3, A3, D4, F#4, A4, E5.
        for (index, frequency) in [146.83, 220.0, 293.66, 369.99, 440.0, 659.25].enumerated() {
            let gain = [0.28, 0.24, 0.2, 0.16, 0.13, 0.08][index]
            pad(&left, &right, frequency: frequency, gain: gain, start: 0.3, attack: 2.2, release: release, releaseLength: 1.6, spread: index)
        }
        bell(&left, &right, frequency: 1318.51, at: 1.5, gain: 0.32)  // E6 as the light lands.
        bell(&left, &right, frequency: 987.77, at: 2.85, gain: 0.36)  // B5 as the m is written.
        bell(&left, &right, frequency: 1479.98, at: 3.35, gain: 0.22)  // F#6 with the name.
        for (index, frequency) in [587.33, 659.25, 739.99, 880.0, 987.77].enumerated() {  // D5 E5 F#5 A5 B5.
            pluck(&left, &right, frequency: frequency, at: IntroTimeline.chaptersStart + Double(index) * IntroTimeline.chapterLength, gain: 0.16)
        }
        // The promise: the pad's fifth and octave swell a little.
        pad(&left, &right, frequency: 587.33, gain: 0.1, start: 12.6, attack: 0.8, release: release, releaseLength: 1.4, spread: 2)
    }

    /// The whoosh rising into the notch and a last, low chime.
    nonisolated static func renderHandoff(_ left: inout [Float], _ right: inout [Float]) {
        whoosh(&left, &right, at: 0, length: 1.1, gain: 0.22)
        bell(&left, &right, frequency: 880.0, at: 1.15, gain: 0.3)  // A5.
        bell(&left, &right, frequency: 1318.51, at: 1.2, gain: 0.12)
    }

    nonisolated static func pad(
        _ left: inout [Float], _ right: inout [Float], frequency: Double, gain: Double, start: Double, attack: Double, release: Double,
        releaseLength: Double, spread: Int
    ) {
        let first = max(0, Int(start * sampleRate))
        let last = min(left.count, Int((release + releaseLength) * sampleRate))
        guard first < last else { return }
        // A little detune between the ears, for width.
        let detune = 1 + 0.0025 * Double(spread % 3 - 1)
        for frame in first..<last {
            let t = Double(frame) / sampleRate
            let envelope = min((t - start) / attack, 1) * (t > release ? max(0, 1 - (t - release) / releaseLength) : 1)
            let tremolo = 1 + 0.06 * sin(2 * .pi * 0.23 * t)
            let l = tone(frequency, t) * envelope * tremolo * gain
            let r = tone(frequency * detune, t) * envelope * tremolo * gain
            left[frame] += Float(l)
            right[frame] += Float(r)
        }
    }

    /// A soft tone: the fundamental with a little of its second and third harmonics.
    private nonisolated static func tone(_ frequency: Double, _ t: Double) -> Double {
        sin(2 * .pi * frequency * t) + 0.25 * sin(4 * .pi * frequency * t) + 0.08 * sin(6 * .pi * frequency * t)
    }

    /// A bell: inharmonic partials, each fading faster the higher it is.
    nonisolated static func bell(_ left: inout [Float], _ right: inout [Float], frequency: Double, at start: Double, gain: Double) {
        let partials: [(ratio: Double, amplitude: Double)] = [(1, 1), (2.76, 0.45), (5.4, 0.2), (8.93, 0.08)]
        let first = Int(start * sampleRate)
        let last = min(left.count, first + Int(4 * sampleRate))
        guard first < last else { return }
        for frame in first..<last {
            let t = Double(frame - first) / sampleRate
            let attack = min(t / 0.004, 1)
            var value = 0.0
            for partial in partials {
                value += sin(2 * .pi * frequency * partial.ratio * t) * partial.amplitude * exp(-t / (1.3 / partial.ratio.squareRoot()))
            }
            let sample = Float(value * attack * gain)
            left[frame] += sample * 0.9
            right[frame] += sample
        }
    }

    /// A short pluck, for a chapter's arrival.
    nonisolated static func pluck(_ left: inout [Float], _ right: inout [Float], frequency: Double, at start: Double, gain: Double) {
        let first = Int(start * sampleRate)
        let last = min(left.count, first + Int(1.2 * sampleRate))
        guard first < last else { return }
        for frame in first..<last {
            let t = Double(frame - first) / sampleRate
            let value = (sin(2 * .pi * frequency * t) + 0.3 * sin(4 * .pi * frequency * t)) * exp(-t / 0.32) * min(t / 0.003, 1) * gain
            left[frame] += Float(value)
            right[frame] += Float(value * 0.9)
        }
    }

    /// Noise through a low-pass filter that opens as it rises, swelling and falling away.
    nonisolated static func whoosh(_ left: inout [Float], _ right: inout [Float], at start: Double, length: Double, gain: Double) {
        let first = Int(start * sampleRate)
        let last = min(left.count, first + Int(length * sampleRate))
        guard first < last else { return }
        var seed: UInt32 = 0x1234_5678
        var filtered = 0.0
        for frame in first..<last {
            let x = Double(frame - first) / Double(last - first)
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let noise = Double(seed >> 8) / Double(1 << 24) * 2 - 1
            let cutoff = 300 + 6_000 * x * x
            let alpha = 1 - exp(-2 * .pi * cutoff / sampleRate)
            filtered += alpha * (noise - filtered)
            let envelope = sin(.pi * x) * sin(.pi * x)
            let sample = Float(filtered * envelope * gain)
            left[frame] += sample
            right[frame] += sample
        }
    }

    /// Scales both channels so the loudest sample is `peak`.
    nonisolated static func normalize(_ left: inout [Float], _ right: inout [Float], peak: Float) {
        let loudest = max(left.map(abs).max() ?? 0, right.map(abs).max() ?? 0)
        guard loudest > 0 else { return }
        let scale = peak / loudest
        for index in left.indices {
            left[index] *= scale
            right[index] *= scale
        }
    }
}
