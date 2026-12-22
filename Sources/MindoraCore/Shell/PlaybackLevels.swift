import Foundation
import Synchronization

/// Listens to what one app plays and turns it into the visualizer's levels (N1 fix, 2026-12-20).
/// The macOS one taps only that app's audio processes, and only while it runs.
public protocol PlaybackMeter: AnyObject, Sendable {
    /// Starts listening to `app` (a player's bundle ID) and returns the levels to draw. The tap is
    /// built in the background, so this never blocks; an earlier run ends first.
    func start(app: String) -> PlaybackLevels
    /// Stops listening; the tap is taken down in the background.
    func stop()
}

/// What a playing app's sound is doing, for the visualizer's bars: four bands, bass to treble, as
/// 0…1 heights, each kept with the host time it was played at.
///
/// The tap pushes a reading per audio buffer from its own queue; the bars ask for `current()` on
/// every frame. A reading is shown `latency` seconds after it was played (the output device's own
/// delay: a few milliseconds on the speakers, a fraction of a second on Bluetooth, about two on
/// AirPlay), so the bars move with what you hear, not ahead of it.
public final class PlaybackLevels: Sendable {
    public static let bands = 4
    /// The longest output latency waited for, in seconds (AirPlay buffers about two).
    static let maxLatency = 3.0
    /// Readings kept, in seconds: more than the longest latency.
    static let window = maxLatency + 1
    /// A reading older than this when it's due counts as stale: the sound stopped coming.
    static let staleAfter = 0.3

    private struct Reading {
        var time: Double
        var levels: [Double]
    }

    private struct State {
        var readings: [Reading] = []
        var latency: Double
        /// When the first audible buffer was played, if one has been.
        var firstSound: Double?
    }

    private let state: Mutex<State>
    private let clock: @Sendable () -> Double

    /// `clock` gives now in the same host seconds the pushed readings use.
    public init(latency: Double = 0, clock: @escaping @Sendable () -> Double) {
        state = Mutex(State(latency: Self.clamped(latency)))
        self.clock = clock
    }

    /// Seconds between a buffer being played and its sound coming out (0…`maxLatency`).
    public var latency: Double { state.withLock { $0.latency } }

    public func setLatency(_ seconds: Double) {
        state.withLock { $0.latency = Self.clamped(seconds) }
    }

    /// Whether sound has come out of the speakers yet: an audible reading is due. Until then (no
    /// permission, the tap starting, or the first sound still on its way out) the bars keep their
    /// animation instead of lying flat.
    public var hasHeardSound: Bool { heard(at: clock()) }

    func heard(at now: Double) -> Bool {
        state.withLock { state in state.firstSound.map { $0 <= now - state.latency } ?? false }
    }

    /// Whether the tap has delivered any audible buffer, due or not: a run that never does is
    /// hearing silence (system audio recording turned off since, say).
    public var receivedSound: Bool { state.withLock { $0.firstSound != nil } }

    /// Adds the levels of audio played at host time `time` (seconds).
    public func push(_ levels: [Double], at time: Double, audible: Bool) {
        state.withLock { state in
            if audible, state.firstSound.map({ time < $0 }) ?? true { state.firstSound = time }
            // Kept in time order; a late, out-of-order buffer goes where it belongs.
            let reading = Reading(time: time, levels: levels)
            if let last = state.readings.last, last.time > time {
                let index = state.readings.firstIndex { $0.time > time } ?? state.readings.endIndex
                state.readings.insert(reading, at: index)
            } else {
                state.readings.append(reading)
            }
            let oldest = (state.readings.last?.time ?? time) - Self.window
            if let first = state.readings.first, first.time < oldest {
                let keep = state.readings.firstIndex { $0.time >= oldest } ?? state.readings.endIndex
                state.readings.removeFirst(keep)
            }
        }
    }

    /// The levels to draw now: the newest reading whose sound is coming out now. Nil when none is
    /// due yet or the newest due one is stale (the sound stopped).
    public func current() -> [Double]? {
        levels(at: clock())
    }

    func levels(at now: Double) -> [Double]? {
        state.withLock { state in
            let due = now - state.latency
            guard let reading = state.readings.last(where: { $0.time <= due }), due - reading.time <= Self.staleAfter else { return nil }
            return reading.levels
        }
    }

    private static func clamped(_ latency: Double) -> Double {
        latency.isFinite ? min(maxLatency, max(0, latency)) : 0
    }
}

/// Splits mono audio into the visualizer's four bands and measures each (N1 fix): bass below
/// 150 Hz, low mids around 500 Hz, high mids around 2 kHz, treble above 5 kHz. Biquad filters, so
/// it runs on the tap's queue at a few hundred thousand multiply-adds a second.
///
/// Each band's level is a running RMS that carries across buffers (40 ms for the bass, 20 ms for
/// the rest), not one buffer's: a tap buffer (about 10 ms) is shorter than a bass note's period, so
/// its own RMS would swing with the wave's phase and the bars would flicker off the beat (review).
public struct BandMeter: Sendable {
    /// Seconds each band's running RMS averages over, bass first.
    static let windows = [0.040, 0.020, 0.020, 0.020]
    private var filters: [Biquad]
    private var meanSquares: [Double]
    private let keeps: [Double]

    public init(sampleRate: Double) {
        let rate = sampleRate > 0 ? sampleRate : 48_000
        filters = [
            .lowPass(frequency: 150, q: 0.707, sampleRate: rate),
            .bandPass(frequency: 500, q: 0.9, sampleRate: rate),
            .bandPass(frequency: 2_000, q: 0.9, sampleRate: rate),
            .highPass(frequency: 5_000, q: 0.707, sampleRate: rate),
        ]
        meanSquares = [Double](repeating: 0, count: filters.count)
        keeps = Self.windows.map { exp(-1 / ($0 * rate)) }
    }

    /// Each band's running RMS level at the end of `samples` (linear, full scale 1), bass first.
    public mutating func measure(_ samples: UnsafeBufferPointer<Float>) -> [Double] {
        for sample in samples {
            let x = Double(sample)
            for index in filters.indices {
                let y = filters[index].process(x)
                meanSquares[index] = keeps[index] * meanSquares[index] + (1 - keeps[index]) * y * y
            }
        }
        return meanSquares.map { $0.squareRoot() }
    }

    /// The level of a whole buffer, for telling sound from silence.
    public static func rms(_ samples: UnsafeBufferPointer<Float>) -> Double {
        guard !samples.isEmpty else { return 0 }
        var sum = 0.0
        for sample in samples { sum += Double(sample) * Double(sample) }
        return (sum / Double(samples.count)).squareRoot()
    }
}

/// One second-order filter (RBJ's cookbook), transposed direct form II.
struct Biquad: Sendable {
    var b0, b1, b2, a1, a2: Double
    private var z1 = 0.0, z2 = 0.0

    init(b0: Double, b1: Double, b2: Double, a0: Double, a1: Double, a2: Double) {
        self.b0 = b0 / a0
        self.b1 = b1 / a0
        self.b2 = b2 / a0
        self.a1 = a1 / a0
        self.a2 = a2 / a0
    }

    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    private static func terms(_ frequency: Double, _ q: Double, _ sampleRate: Double) -> (cos: Double, alpha: Double) {
        let w0 = 2 * Double.pi * min(frequency, sampleRate * 0.45) / sampleRate
        return (cos(w0), sin(w0) / (2 * q))
    }

    static func lowPass(frequency: Double, q: Double, sampleRate: Double) -> Biquad {
        let (c, alpha) = terms(frequency, q, sampleRate)
        return Biquad(b0: (1 - c) / 2, b1: 1 - c, b2: (1 - c) / 2, a0: 1 + alpha, a1: -2 * c, a2: 1 - alpha)
    }

    static func highPass(frequency: Double, q: Double, sampleRate: Double) -> Biquad {
        let (c, alpha) = terms(frequency, q, sampleRate)
        return Biquad(b0: (1 + c) / 2, b1: -(1 + c), b2: (1 + c) / 2, a0: 1 + alpha, a1: -2 * c, a2: 1 - alpha)
    }

    /// Peak gain 0 dB at `frequency`.
    static func bandPass(frequency: Double, q: Double, sampleRate: Double) -> Biquad {
        let (c, alpha) = terms(frequency, q, sampleRate)
        return Biquad(b0: alpha, b1: 0, b2: -alpha, a0: 1 + alpha, a1: -2 * c, a2: 1 - alpha)
    }
}

/// Turns band levels into bar heights (N1 fix). Each band is read against its own recent average
/// in decibels (over about a second and a half): the average sits mid-bar, 6 dB louder fills it,
/// 6 dB quieter empties it. So quiet and loud tracks both move the bars, and in a dense mix the
/// beats stand out instead of every bar sitting near the top (review: against the band's peak,
/// a steady mix only quivered there). Bars rise at once and fall over a tenth of a second,
/// so a kick drum reads as a jump and not a flicker. Used on one queue at a time.
public struct LevelShaper: Sendable {
    /// Decibels from an empty bar to a full one, centred on the band's recent average.
    static let span = 12.0
    /// Seconds the recent average follows the band over.
    static let averaging = 1.5
    /// Seconds for a falling bar to lose about two thirds of its height.
    static let release = 0.1
    /// Below this level (dBFS) a buffer counts as silence, and a band shows nothing.
    public static let silenceDB = -70.0

    private var averages: [Double?]
    private var heights: [Double]

    public init(bands: Int = PlaybackLevels.bands) {
        averages = [Double?](repeating: nil, count: bands)
        heights = [Double](repeating: 0, count: bands)
    }

    /// The bars' heights (0…1) after `seconds` more audio whose band levels are `levels`.
    public mutating func shape(_ levels: [Double], seconds: Double) -> [Double] {
        let dt = max(0, seconds)
        for index in heights.indices {
            let level = index < levels.count ? levels[index] : 0
            let db = 20 * log10(max(level, 1e-9))
            var target = 0.0
            if db > Self.silenceDB {
                // Read against the average so far, then fold this buffer in.
                let average = averages[index] ?? db
                target = min(1, max(0, (db - (average - Self.span / 2)) / Self.span))
                averages[index] = average + (db - average) * (1 - exp(-dt / Self.averaging))
            }
            if target >= heights[index] {
                heights[index] = target
            } else {
                heights[index] = target + (heights[index] - target) * exp(-dt / Self.release)
            }
        }
        return heights
    }

    public static func isAudible(rms: Double) -> Bool {
        20 * log10(max(rms, 1e-12)) > silenceDB
    }
}
