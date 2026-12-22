import Foundation
import Logging

/// Lines the mic up with the call's audio (the far-end reference) on their host times, so an
/// echo canceller sees each stretch of mic with the call audio that was playing at that moment.
///
/// The two tracks arrive in different chunk sizes, the call tap usually starts a little later,
/// and either can skip (a device change, a rebuilt tap). Mic samples are counted from the first
/// one; each mic chunk whose host time doesn't follow on from the last (by more than
/// `micJitter`) starts a new anchor. Reference chunks are laid on a timeline from the first
/// one: small jitter is ignored, a gap is filled with silence, an overlap overwrites.
public struct EchoAlignment: Sendable {
    public let sampleRate: Double
    /// How long (seconds) the mic may lag the reference; bounds the reference kept while no mic waits.
    public let maxReferenceWait: Double
    /// A mic chunk this far (seconds) from where the last one ended starts a new anchor.
    public static let micJitter = 0.02
    /// A reference chunk this many samples from where the last one ended is just appended.
    public static let referenceTolerance = 32
    /// Reference audio kept from before the oldest mic sample still waiting, in seconds.
    public static let referenceHistory = 1.0

    private struct Anchor: Sendable {
        var index: Int
        var time: Double
    }

    /// Mic samples `taken..<received`.
    private var mic: [Float] = []
    public private(set) var received = 0
    public private(set) var taken = 0
    private var anchors: [Anchor] = []
    private var reference: [Float] = []
    /// Host time of `reference[0]`.
    private var referenceStart: Double?
    public private(set) var referenceEnded = false

    public init(sampleRate: Double = AudioChunk.sampleRate, maxReferenceWait: Double = 0.3) {
        self.sampleRate = sampleRate
        self.maxReferenceWait = maxReferenceWait
    }

    public mutating func addMic(_ chunk: AudioChunk) {
        guard !chunk.samples.isEmpty else { return }
        if let expected = time(at: received), abs(chunk.hostTime - expected) <= Self.micJitter {
            // Follows on: no new anchor.
        } else {
            anchors.append(Anchor(index: received, time: chunk.hostTime))
        }
        mic += chunk.samples
        received += chunk.samples.count
    }

    public mutating func addReference(_ chunk: AudioChunk) {
        guard !chunk.samples.isEmpty else { return }
        guard let start = referenceStart else {
            referenceStart = chunk.hostTime
            reference = chunk.samples
            return
        }
        let expected = Int(((chunk.hostTime - start) * sampleRate).rounded())
        let drift = expected - reference.count
        let window = Int(((Self.referenceHistory + maxReferenceWait) * sampleRate).rounded(.up))
        if drift > window {
            // A gap longer than anything a mic chunk could still need (Q3): what would be kept is all
            // silence, so start there, instead of making every second of it (77 MB for 20 minutes)
            // only to trim it again.
            reference = [Float](repeating: 0, count: window)
            referenceStart = chunk.hostTime - Double(window) / sampleRate
        } else if drift > Self.referenceTolerance {
            reference += [Float](repeating: 0, count: drift)  // A gap: silence.
        } else if drift < -Self.referenceTolerance {
            reference.removeLast(min(reference.count, -drift))  // An overlap: the newer audio wins.
        }
        reference += chunk.samples
        // With no mic waiting (it stalled, or hasn't started), `take` never trims: keep only what
        // a late mic chunk could still need, trimming a second's worth at a time.
        if received == taken {
            let keep = Int(((Self.referenceHistory + maxReferenceWait) * sampleRate).rounded(.up))
            if reference.count > keep + Int(sampleRate) {
                let drop = reference.count - keep
                reference.removeFirst(drop)
                referenceStart = (referenceStart ?? start) + Double(drop) / sampleRate  // Moved by a long gap, maybe.
            }
        }
    }

    /// Reference samples held (tests).
    var referenceCount: Int { reference.count }

    public mutating func endReference() {
        referenceEnded = true
    }

    /// Host time of mic sample `index` (absolute), or nil before any mic audio.
    public func time(at index: Int) -> Double? {
        guard let first = anchors.first else { return nil }
        let anchor = anchors.last { $0.index <= index } ?? first
        return anchor.time + Double(index - anchor.index) / sampleRate
    }

    /// The first anchor after `index`: a mic discontinuity.
    public func nextAnchor(after index: Int) -> Int? {
        anchors.first { $0.index > index }?.index
    }

    /// Host time just past the newest reference sample.
    public var referenceEndTime: Double? {
        referenceStart.map { $0 + Double(reference.count) / sampleRate }
    }

    /// How many mic samples, from `taken` on, can go to the canceller now: those the reference
    /// already covers, plus any older than `maxWait` seconds behind the newest mic sample (the
    /// tap is late or silent: its part counts as silence). Everything, once the reference ended.
    public func ready(maxWait: Double) -> Int {
        let waiting = received - taken
        guard waiting > 0, let start = time(at: taken), let micEnd = time(at: received) else { return 0 }
        if referenceEnded { return waiting }
        let threshold = max(referenceEndTime ?? -.infinity, micEnd - maxWait)
        let count = Int(((threshold - start) * sampleRate).rounded(.down))
        return min(max(count, 0), waiting)
    }

    /// Takes up to `count` waiting mic samples with the reference that lines up with them
    /// (silence where there's none). Stops early at a mic discontinuity.
    public mutating func take(_ count: Int) -> (mic: [Float], reference: [Float]) {
        var n = min(count, received - taken)
        if let next = nextAnchor(after: taken) { n = min(n, next - taken) }
        guard n > 0, let start = time(at: taken) else { return ([], []) }
        let samples = Array(mic[0..<n])
        mic.removeFirst(n)
        taken += n
        var aligned = [Float](repeating: 0, count: n)
        if let referenceStart {
            let offset = Int(((start - referenceStart) * sampleRate).rounded())
            let from = max(offset, 0)
            let to = min(offset + n, reference.count)
            if from < to {
                for j in from..<to { aligned[j - offset] = reference[j] }
            }
            // Old reference audio is no longer needed.
            let stale = Int(((start - Self.referenceHistory - referenceStart) * sampleRate).rounded(.down))
            if stale > 0 {
                let drop = min(stale, reference.count)
                reference.removeFirst(drop)
                self.referenceStart = referenceStart + Double(drop) / sampleRate
            }
        }
        return (samples, aligned)
    }

    /// Forgets anchors only needed for samples before `index`.
    public mutating func prune(before index: Int) {
        while anchors.count > 1, anchors[1].index <= index { anchors.removeFirst() }
    }
}

/// Decides, sample by sample, how much of the cleaned mic to use: all of it while the call is
/// making sound (and for `hold` after, while its echo dies away), none while it's quiet. With no
/// call sound there's no echo to remove, and the raw mic keeps your voice exactly as captured;
/// the model can treat soft or distant speech as noise.
///
/// While the call is making sound, cleaned audio quieter than `residualFloor` is muted: it's
/// what's left of the echo, and speech models normalize their input, so even echo 50 dB down
/// would still be transcribed as your words.
public struct EchoGate: Sendable {
    /// Call audio quieter than this (RMS per 16 ms) counts as silence.
    public var threshold: Float
    /// Samples the cleaned mic stays in use after the call goes quiet.
    public var hold: Int
    /// Per-sample smoothing towards the cleaned mic (fast) and back to raw (slow).
    public var attack: Float
    public var release: Float
    /// Cleaned audio quieter than this (RMS per 16 ms) while the call talks is muted; nil keeps it.
    public var residualFloor: Float?
    /// Samples the mute stays open after the cleaned audio was last above the floor.
    public var residualHold: Int
    private var sinceActive = Int.max / 2
    private var level: Float = 0
    private var sinceLoud = Int.max / 2
    private var open: Float = 1

    public init(
        thresholdDBFS: Float = -60, hold: Double = 0.4, attack: Double = 0.005, release: Double = 0.05,
        residualFloorDBFS: Float? = -55, residualHold: Double = 0.2, sampleRate: Double = AudioChunk.sampleRate
    ) {
        threshold = pow(10, thresholdDBFS / 20)
        self.hold = Int(hold * sampleRate)
        self.attack = Float(1 / (attack * sampleRate))
        self.release = Float(1 / (release * sampleRate))
        residualFloor = residualFloorDBFS.map { pow(10, $0 / 20) }
        self.residualHold = Int(residualHold * sampleRate)
    }

    /// The output: `cleaned` where the call talks (muted where it's only residual echo), `raw`
    /// where it's quiet, by `weights` from `weights(for:)`. All three the same length.
    public mutating func mix(cleaned: [Float], raw: ArraySlice<Float>, weights: ArraySlice<Float>) -> [Float] {
        var out = cleaned
        let (raw, weights) = (Array(raw), Array(weights))
        var start = 0
        while start < out.count {
            let end = min(start + 256, out.count)
            var energy: Float = 0
            var weight: Float = 0
            for i in start..<end {
                energy += cleaned[i] * cleaned[i]
                weight += weights[i]
            }
            let count = Float(end - start)
            if let floor = residualFloor, weight / count > 0.5, (energy / count).squareRoot() < floor {
                sinceLoud += end - start
            } else {
                sinceLoud = 0
            }
            let target: Float = sinceLoud < residualHold ? 1 : 0
            for i in start..<end {
                open += (target - open) * (target > open ? attack * 2 : release / 2)
                if abs(target - open) < 0.001 { open = target }
                let w = weights[i]
                out[i] = w * open * cleaned[i] + (1 - w) * raw[i]
            }
            start = end
        }
        return out
    }

    /// The weight of the cleaned mic for each sample of `reference` (lined up with the mic).
    public mutating func weights(for reference: [Float]) -> [Float] {
        var result = [Float]()
        result.reserveCapacity(reference.count)
        var start = 0
        while start < reference.count {
            let end = min(start + 256, reference.count)
            var energy: Float = 0
            for i in start..<end { energy += reference[i] * reference[i] }
            if (energy / Float(end - start)).squareRoot() > threshold {
                sinceActive = 0
            } else {
                sinceActive += end - start
            }
            let target: Float = sinceActive < hold ? 1 : 0
            for _ in start..<end {
                level += (target - level) * (target > level ? attack : release)
                if abs(target - level) < 0.001 { level = target }
                result.append(level)
            }
            start = end
        }
        return result
    }
}

/// Echo cancellation for a meeting's mic (M1.8, stage 2): lines the mic up with the call's
/// audio and runs an `EchoModel` over it, off the real-time audio threads (the streams are
/// already async).
///
/// It never loses or reorders mic audio: while the model loads, if it can't load or fails, or
/// when it falls more than `maxBacklog` behind, the raw mic is passed through instead (logged
/// once), and the duplicate-line filter (stage 1) still catches echoes.
public struct EchoCanceller: Sendable {
    public struct Options: Sendable {
        /// How long (seconds of mic audio) to wait for the call's audio before treating it as silence.
        public var maxReferenceWait: Double
        /// Ready audio (seconds) waiting for the model beyond which it's passed through raw; nil never.
        public var maxBacklog: Double?
        /// Mic samples per model call (LocalVQE: 4,096 = 256 ms).
        public var step: Int
        /// Hold the mic while the model loads instead of passing it through (offline runs).
        public var waitForModel: Bool
        /// Uses the raw mic while the call is quiet; nil always uses the cleaned mic.
        public var gate: EchoGate?

        public init(
            maxReferenceWait: Double = 0.3, maxBacklog: Double? = 1.0, step: Int = 4_096, waitForModel: Bool = false,
            gate: EchoGate? = EchoGate()
        ) {
            self.maxReferenceWait = maxReferenceWait
            self.maxBacklog = maxBacklog
            self.step = step
            self.waitForModel = waitForModel
            self.gate = gate
        }
    }

    /// Why raw mic audio was passed through.
    public enum Event: Sendable, Equatable {
        case modelUnavailable(String)
        case modelFailed(String)
        case fellBehind
    }

    public let options: Options
    private let makeModel: @Sendable () async throws -> any EchoModel
    private let onEvent: (@Sendable (Event) -> Void)?

    /// - Parameters:
    ///   - makeModel: loads (downloading if needed) and opens a model session; raw mic passes through meanwhile.
    ///   - onEvent: told each time raw audio is passed through for a reason (tests; it's logged anyway).
    public init(
        options: Options = Options(),
        makeModel: @escaping @Sendable () async throws -> any EchoModel,
        onEvent: (@Sendable (Event) -> Void)? = nil
    ) {
        self.options = options
        self.makeModel = makeModel
        self.onEvent = onEvent
    }

    /// The cleaned mic. Ends after `mic` ends and the model has handed back its last samples.
    public func run(mic: AsyncStream<AudioChunk>, reference: AsyncStream<AudioChunk>) -> AsyncStream<AudioChunk> {
        let (output, continuation) = AsyncStream.makeStream(of: AudioChunk.self, bufferingPolicy: .unbounded)
        let (wake, waker) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let session = EchoSession(output: continuation, waker: waker, options: options, onEvent: onEvent)
        let makeModel = makeModel
        let loading = Task {
            do {
                let model = try await makeModel()
                await session.modelReady(model)
            } catch {
                await session.modelUnavailable(String(describing: error))
            }
        }
        let micTask = Task {
            for await chunk in mic { await session.addMic(chunk) }
            await session.endMic()
        }
        let referenceTask = Task {
            for await chunk in reference { await session.addReference(chunk) }
            await session.endReference()
        }
        let pump = Task {
            for await _ in wake { await session.drain() }
        }
        continuation.onTermination = { _ in
            loading.cancel()
            micTask.cancel()
            referenceTask.cancel()
            pump.cancel()
            waker.finish()
        }
        return output
    }
}

/// One run's state. Intake (`addMic`, `addReference`) only buffers and wakes the pump, so it's
/// never held up by the model; `drain` runs on the pump task, one at a time.
private actor EchoSession {
    private enum Mode {
        case loading
        case running(any EchoModel)
        case passthrough
    }

    private let output: AsyncStream<AudioChunk>.Continuation
    private let waker: AsyncStream<Void>.Continuation
    private let options: EchoCanceller.Options
    private let onEvent: (@Sendable (EchoCanceller.Event) -> Void)?
    private let log = Logger(label: "echo")
    private var mode = Mode.loading
    private var alignment: EchoAlignment
    /// Raw mic handed to the model whose cleaned version hasn't come back yet, from `emitted` on.
    private var inFlight: [Float] = []
    /// The cleaned mic's weight for each in-flight sample (`EchoGate`).
    private var inFlightWeights: [Float] = []
    private var gate: EchoGate?
    private var emitted = 0
    private var micEnded = false
    private var finished = false
    private var reportedBehind = false

    init(
        output: AsyncStream<AudioChunk>.Continuation, waker: AsyncStream<Void>.Continuation,
        options: EchoCanceller.Options, onEvent: (@Sendable (EchoCanceller.Event) -> Void)?
    ) {
        self.output = output
        self.waker = waker
        self.options = options
        self.onEvent = onEvent
        gate = options.gate
        alignment = EchoAlignment(maxReferenceWait: options.maxReferenceWait)
    }

    func addMic(_ chunk: AudioChunk) {
        alignment.addMic(chunk)
        waker.yield()
    }

    func addReference(_ chunk: AudioChunk) {
        alignment.addReference(chunk)
        waker.yield()
    }

    func endMic() async {
        micEnded = true
        waker.yield()
        // The call track normally ends with the mic; if it doesn't, stop waiting for it.
        try? await Task.sleep(for: .seconds(1))
        endReference()
    }

    func endReference() {
        alignment.endReference()
        waker.yield()
    }

    func modelReady(_ model: any EchoModel) {
        guard case .loading = mode else { return }
        mode = .running(model)
        log.info("Echo cancellation on")
        waker.yield()
    }

    func modelUnavailable(_ reason: String) {
        guard case .loading = mode else { return }
        mode = .passthrough
        log.warning("Echo cancellation unavailable; the raw microphone is used", metadata: ["reason": "\(reason)"])
        onEvent?(.modelUnavailable(reason))
        waker.yield()
    }

    func drain() async {
        guard !finished else { return }
        while true {
            switch mode {
            case .loading where options.waitForModel:
                break
            case .loading, .passthrough:
                // Raw, at once: nothing to wait for.
                guard passRaw(alignment.received - alignment.taken) else { break }
                continue
            case .running(let model):
                let ready = alignment.ready(maxWait: options.maxReferenceWait)
                if let limit = options.maxBacklog, ready > Int(limit * alignment.sampleRate) {
                    if !reportedBehind {
                        reportedBehind = true
                        log.warning("Echo cancellation fell behind; passing the raw microphone through", metadata: ["backlog": "\(Double(ready) / alignment.sampleRate) s"])
                    }
                    onEvent?(.fellBehind)
                    emit(inFlight)
                    inFlight = []
                    inFlightWeights = []
                    _ = passRaw(ready)
                    try? await model.reset()
                    continue
                }
                guard ready > 0 else { break }
                let (mic, reference) = alignment.take(min(ready, options.step))
                inFlight += mic
                if gate != nil { inFlightWeights += gate!.weights(for: reference) }
                do {
                    emitCleaned(try await model.enhance(mic: mic, reference: reference))
                } catch {
                    mode = .passthrough
                    log.warning("Echo cancellation failed; the raw microphone is used from here", metadata: ["error": "\(error)"])
                    onEvent?(.modelFailed(String(describing: error)))
                    emit(inFlight)
                    inFlight = []
                    inFlightWeights = []
                }
                continue
            }
            break
        }
        guard micEnded, alignment.taken == alignment.received, !finished else { return }
        if case .loading = mode, options.waitForModel { return }
        if case .running(let model) = mode, !inFlight.isEmpty, let rest = try? await model.flush() {
            emitCleaned(rest)
        }
        emit(inFlight)  // Whatever the model didn't hand back.
        inFlight = []
        inFlightWeights = []
        finished = true
        output.finish()
        waker.finish()
    }

    /// Passes up to `count` waiting mic samples through untouched. False when there were none.
    private func passRaw(_ count: Int) -> Bool {
        var left = count
        while left > 0 {
            let (mic, _) = alignment.take(left)
            guard !mic.isEmpty else { break }
            emit(mic)
            left -= mic.count
        }
        return left < count
    }

    private func emitCleaned(_ samples: [Float]) {
        let n = min(samples.count, inFlight.count)
        guard n > 0 else { return }
        var out = n == samples.count ? samples : Array(samples.prefix(n))
        if gate != nil, inFlightWeights.count >= n {
            out = gate!.mix(cleaned: out, raw: inFlight[0..<n], weights: inFlightWeights[0..<n])
            inFlightWeights.removeFirst(n)
        }
        inFlight.removeFirst(n)
        emit(out)
    }

    /// Yields samples starting at `emitted`, split where the mic skipped, with the mic's host times.
    private func emit(_ samples: [Float]) {
        var offset = 0
        while offset < samples.count {
            let index = emitted + offset
            let end = alignment.nextAnchor(after: index).map { min($0 - emitted, samples.count) } ?? samples.count
            output.yield(AudioChunk(samples: Array(samples[offset..<end]), hostTime: alignment.time(at: index) ?? 0))
            offset = end
        }
        emitted += samples.count
        alignment.prune(before: emitted)
    }
}
