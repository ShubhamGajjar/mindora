import Foundation
import Testing

@testable import MindoraCore

/// The visualizer's levels (N1 fix, 2026-12-20): bands, shaping, the latency wait and the beat.
struct PlaybackLevelsTests {
    static let rate = 48_000.0

    /// `seconds` of a sine at `frequency`, at `amplitude`.
    static func sine(_ frequency: Double, seconds: Double, amplitude: Double = 0.5) -> [Float] {
        (0..<Int(seconds * rate)).map { Float(amplitude * sin(2 * .pi * frequency * Double($0) / rate)) }
    }

    static func measure(_ samples: [Float]) -> [Double] {
        var meter = BandMeter(sampleRate: rate)
        _ = samples.prefix(4_800).withUnsafeBufferPointer { meter.measure($0) }  // Let the filters settle.
        return samples.dropFirst(4_800).withUnsafeBufferPointer { meter.measure($0) }
    }

    @Test func eachBandHearsItsOwnRange() {
        for (frequency, band) in [(60.0, 0), (500.0, 1), (2_000.0, 2), (9_000.0, 3)] {
            let levels = Self.measure(Self.sine(frequency, seconds: 0.3))
            #expect(levels.firstIndex(of: levels.max()!) == band, "\(frequency) Hz → \(levels)")
        }
    }

    /// A steady 50 Hz note, read in the tap's 512-frame buffers (each shorter than its period):
    /// the bass level holds steady instead of swinging with the wave's phase (review).
    @Test func aSteadyBassNoteDoesntFlicker() {
        let samples = Self.sine(50, seconds: 1, amplitude: 0.3)
        var meter = BandMeter(sampleRate: Self.rate)
        var bass: [Double] = []
        for start in stride(from: 0, to: samples.count - 512, by: 512) {
            let chunk = Array(samples[start..<start + 512])
            bass.append(chunk.withUnsafeBufferPointer { meter.measure($0) }[0])
        }
        let settled = bass.dropFirst(20).map { 20 * log10($0) }
        #expect(settled.max()! - settled.min()! < 1.5, "bass swung \(settled.max()! - settled.min()!) dB")
    }

    @Test func silenceIsTold() {
        let quiet = [Float](repeating: 0, count: 512)
        let loud = Self.sine(440, seconds: 0.02, amplitude: 0.1)
        #expect(!quiet.withUnsafeBufferPointer { LevelShaper.isAudible(rms: BandMeter.rms($0)) })
        #expect(loud.withUnsafeBufferPointer { LevelShaper.isAudible(rms: BandMeter.rms($0)) })
    }

    @Test func barsJumpUpAndFallOverATenthOfASecond() {
        var shaper = LevelShaper(bands: 1)
        // A steady level settles mid-bar.
        var height = [0.0]
        for _ in 0..<300 { height = shaper.shape([0.05], seconds: 0.01) }
        #expect(abs(height[0] - 0.5) < 0.02)
        // 6 dB louder fills the bar at once.
        #expect(shaper.shape([0.1], seconds: 0.01)[0] == 1)
        // Back to the average, it falls about two thirds of the way in 0.1 s.
        let fallen = shaper.shape([0.05], seconds: 0.1)
        #expect(fallen[0] > 0.62 && fallen[0] < 0.72)
        // Silence empties it.
        let gone = shaper.shape([0], seconds: 0.5)
        #expect(gone[0] < 0.02)
    }

    @Test func quietTracksFillTheBarsToo() {
        var loud = LevelShaper(bands: 1)
        var quiet = LevelShaper(bands: 1)
        // The same pattern 30 dB apart: once each track's average is learnt, the bars match.
        for step in 0..<400 {
            let pulse = step % 50 < 5 ? 1.0 : 0.25
            let loudHeight = loud.shape([0.5 * pulse], seconds: 0.01)[0]
            let quietHeight = quiet.shape([0.016 * pulse], seconds: 0.01)[0]
            if step >= 300 { #expect(abs(loudHeight - quietHeight) < 0.02) }
            if step == 350 { #expect(quietHeight == 1) }  // On a pulse.
        }
    }

    /// A dense mix whose band only moves ±3 dB (hi-hats on eighth notes at 100 BPM) still moves
    /// the bars over a good part of their height, instead of quivering near the top, where the
    /// first design (against the band's peak) left them (review).
    @Test func aDenseMixStillMovesTheBars() {
        var shaper = LevelShaper(bands: 1)
        var heights: [Double] = []
        for step in 0..<600 {
            let db = -20 + (step / 15 % 2 == 0 ? 3.0 : -3.0)  // Up and down every 150 ms.
            let height = shaper.shape([pow(10, db / 20)], seconds: 0.01)[0]
            if step >= 450 { heights.append(height) }
        }
        #expect(heights.max()! > 0.72)
        #expect(heights.min()! < 0.4)
    }

    @Test func readingsWaitForTheSpeakers() {
        let levels = PlaybackLevels(latency: 0.2, clock: { 0 })
        for step in 0...100 {
            let time = Double(step) / 100
            levels.push([time], at: time, audible: true)
        }
        // At 1.0 s, what was played at 0.8 s is coming out.
        #expect(levels.levels(at: 1.0) == [0.8])
        // Nothing played yet is due before 0.2 s.
        #expect(levels.levels(at: 0.1) == nil)
        // Long after the last reading, the sound stopped coming.
        #expect(levels.levels(at: 2.0) == nil)
        #expect(levels.latency == 0.2)
        levels.setLatency(9)
        #expect(levels.latency == 3)  // AirPlay's two seconds fit; nothing longer is believed.
        levels.setLatency(.nan)
        #expect(levels.latency == 0)
    }

    @Test func soundIsHeardOnlyOnceSomethingIsAudible() {
        let levels = PlaybackLevels(clock: { 1 })
        levels.push([0, 0, 0, 0], at: 0.8, audible: false)
        #expect(!levels.hasHeardSound)
        #expect(!levels.receivedSound)
        #expect(levels.current() == [0, 0, 0, 0])
        levels.push([0.5, 0, 0, 0], at: 0.9, audible: true)
        #expect(levels.hasHeardSound)
        #expect(levels.current() == [0.5, 0, 0, 0])
    }

    /// Sound that's still on its way out (Bluetooth, AirPlay) isn't heard yet, so the bars keep
    /// animating instead of dropping flat until it's due (review).
    @Test func soundOnItsWayOutIsntHeardYet() {
        let levels = PlaybackLevels(latency: 0.5, clock: { 1 })
        levels.push([0, 0, 0, 0], at: 0.6, audible: false)
        levels.push([0.7, 0, 0, 0], at: 0.8, audible: true)
        #expect(levels.receivedSound)
        #expect(!levels.hasHeardSound)
        #expect(!levels.heard(at: 1.2))
        #expect(levels.heard(at: 1.3))
        #expect(levels.levels(at: 1.3) == [0.7, 0, 0, 0])
    }

    @Test func aLateBufferGoesInOrderAndOldOnesGo() {
        let levels = PlaybackLevels(clock: { 0 })
        levels.push([1], at: 1.0, audible: true)
        levels.push([3], at: 3.0, audible: true)
        levels.push([2], at: 2.5, audible: true)
        #expect(levels.levels(at: 2.6) == [2])
        #expect(levels.levels(at: 3.0) == [3])
        #expect(levels.levels(at: 1.1) == [1])
        // Four seconds on, the reading at 1 s has gone; 2.5 s is still kept.
        levels.push([6], at: 6.0, audible: true)
        #expect(levels.levels(at: 1.1) == nil)
        #expect(levels.levels(at: 2.6) == [2])
    }

    /// A 120 BPM kick (60 Hz, decaying) through the meter and shaper in 512-frame buffers, as the
    /// tap delivers it: the bass bar peaks on every beat, within a buffer or two of it.
    @Test func theBassBarPeaksOnTheBeat() {
        let beat = 0.5
        let total = 4.0
        let samples: [Float] = (0..<Int(total * Self.rate)).map { index in
            let t = Double(index) / Self.rate
            let sinceBeat = t.truncatingRemainder(dividingBy: beat)
            let kick = 0.8 * exp(-sinceBeat / 0.05) * sin(2 * .pi * 60 * sinceBeat)
            let hat = 0.02 * sin(2 * .pi * 7_000 * t)
            return Float(kick + hat)
        }
        var meter = BandMeter(sampleRate: Self.rate)
        var shaper = LevelShaper()
        var bass: [(time: Double, height: Double)] = []
        for start in stride(from: 0, to: samples.count, by: 512) {
            let chunk = Array(samples[start..<min(start + 512, samples.count)])
            let bands = chunk.withUnsafeBufferPointer { meter.measure($0) }
            let heights = shaper.shape(bands, seconds: Double(chunk.count) / Self.rate)
            bass.append((Double(start) / Self.rate, heights[0]))
        }
        // After the first second (the peak is learnt), each beat's highest bar is near its start,
        // and the bar is low just before the next beat.
        for beatStart in stride(from: 1.0, to: total, by: beat) {
            let window = bass.filter { $0.time >= beatStart - 0.02 && $0.time < beatStart + beat - 0.02 }
            let peak = window.max { $0.height < $1.height }!
            #expect(peak.time - beatStart < 0.06, "beat at \(beatStart)s peaked at \(peak.time)s")
            let before = bass.last { $0.time < beatStart + beat - 0.03 }!
            #expect(before.height < peak.height * 0.5, "beat at \(beatStart)s didn't fall: \(before.height) vs \(peak.height)")
        }
    }

    @Test func followingTheSoundIsOnUnlessTurnedOff() throws {
        let old = try JSONDecoder().decode(MindoraConfig.Shell.self, from: Data("{}".utf8))
        #expect(old.visualizerSound)
        var shell = MindoraConfig.Shell()
        shell.visualizerSound = false
        let back = try JSONDecoder().decode(MindoraConfig.Shell.self, from: JSONEncoder().encode(shell))
        #expect(!back.visualizerSound)
    }
}
