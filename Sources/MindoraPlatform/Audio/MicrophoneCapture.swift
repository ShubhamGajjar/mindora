import AVFoundation
import CoreAudio
import Foundation
import MindoraCore
import Synchronization
import os

/// Records the default microphone (Me).
///
/// Voice processing is off by default: in spike S1 it removed about 50 dB of
/// speaker echo but turned the call down by about 9 dB. It's available as an
/// experiment, with advanced ducking (only while someone talks). Start the mic
/// before any `CallAudioTap`, because turning voice processing on reconfigures
/// the audio devices.
///
/// R3: the mic follows device changes. When its engine's configuration changes, or the default
/// input device changes, the engine is rebuilt on the device that's current then, with its
/// hardware format (`TrackProcessor` converts whatever comes to 16 kHz mono), and the gap is
/// filled with silence in host time, so Me stays in step with Them. A restart that fails is
/// retried with backoff until Stop; from the second failure `problem` says the mic stopped.
public final class MicrophoneCapture: AudioSource, @unchecked Sendable {
    public let voiceProcessing: Bool
    /// Seconds to wait after a change before restarting, so a burst of notifications (a device
    /// appearing, becoming the default, changing its rate) gives one restart.
    static let settle = 0.3

    private let controlQueue = DispatchQueue(label: "dev.mindora.mic.control")
    /// Write failures of the Me track; thread-safe.
    private let health = TrackHealth()
    /// Why the mic is down, once the meeting UI should hear about it; thread-safe.
    private let lost = Mutex<String?>(nil)
    private let log = Logger(subsystem: "dev.mindora", category: "capture")
    // Everything below is read and written only on `controlQueue`.
    private var lifecycle = TapLifecycle()
    private var engine: AVAudioEngine?
    /// The hardware format the running engine's tap was installed with.
    private var tapFormat: AVAudioFormat?
    private var processor: TrackProcessor?
    private var configurationObserver: (any NSObjectProtocol)?
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var backoff = RestartBackoff()
    /// Only the newest scheduled restart runs; each schedule takes a new token.
    private var restartToken = 0
    /// Whether a change waiting to be handled needs a new engine even if the old one still runs
    /// (the default device changed), rather than only if it stopped (a configuration change).
    private var restartForced = false
    private static let defaultInputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    public init(voiceProcessing: Bool = false) {
        self.voiceProcessing = voiceProcessing
    }

    /// The mic stopped and hasn't come back yet, or the Me track's file isn't being written.
    public var problem: CaptureProblem? {
        if let reason = lost.withLock({ $0 }) { return .microphoneLost(reason: reason) }
        return health.notSavingReason.map { .notSaving(track: .me, reason: $0) }
    }

    public func start(recording: URL?) throws -> AsyncStream<AudioChunk> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: AudioChunk.self, bufferingPolicy: .bufferingNewest(AudioChunk.liveBufferLimit))
        let processor = try TrackProcessor(continuation: continuation, recording: recording, health: health)
        lost.withLock { $0 = nil }
        try controlQueue.sync {
            let generation = lifecycle.start()
            do {
                try startEngine(processor: processor, generation: generation)
            } catch {
                lifecycle.stop()
                processor.finish()  // Closes the track and ends the stream.
                throw error
            }
            self.processor = processor
            backoff = RestartBackoff()
            // The default input changing doesn't move a running engine: follow it with a fresh one.
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.scheduleRestart(generation: generation, reason: "the default microphone changed", force: true)
            }
            deviceListener = block
            var address = Self.defaultInputAddress
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, controlQueue, block)
        }
        return stream
    }

    public func setPaused(_ paused: Bool) {
        let processor = controlQueue.sync { self.processor }
        processor?.setPaused(paused)
    }

    public func stop() {
        // Ends the run on the queue restarts run on, so none can start an engine after this.
        let (listener, processor) = controlQueue.sync { () -> (AudioObjectPropertyListenerBlock?, TrackProcessor?) in
            lifecycle.stop()
            restartToken += 1
            stopEngine()
            defer {
                deviceListener = nil
                self.processor = nil
            }
            return (deviceListener, self.processor)
        }
        if let listener {
            var address = Self.defaultInputAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, controlQueue, listener)
        }
        processor?.finish()
        lost.withLock { $0 = nil }
    }

    /// A fresh engine on the current default input, tapped into `processor`. Runs on `controlQueue`.
    private func startEngine(processor: TrackProcessor, generation: Int) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if voiceProcessing {
            try input.setVoiceProcessingEnabled(true)
            input.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                enableAdvancedDucking: true,
                duckingLevel: .min
            )
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioCaptureError.microphoneUnavailable("no microphone is available")
        }
        // macOS 27's throwing tap (the old one is deprecated): its Swift name is the refined
        // `__installTap`, as this SDK has no wrapper for it yet. A refused tap is a microphone that
        // can't be used, said so, rather than a silent recording. The block only hands buffers on:
        // no locks, no waiting.
        // Imported as throwing, with an `error: ()` placeholder (its NSError** isn't the last argument).
        do {
            try input.__installTap(onBus: 0, bufferSize: 4_096, format: format, error: ()) { buffer, when in
                processor.process(buffer, time: HostClock.seconds(when.isHostTimeValid ? when.hostTime : 0))
            }
        } catch {
            throw AudioCaptureError.microphoneUnavailable(error.localizedDescription)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw AudioCaptureError.microphoneUnavailable(error.localizedDescription)
        }
        // This engine's own changes only; a dictation's engine has its own observer.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            controlQueue.async { self.scheduleRestart(generation: generation, reason: "the audio configuration changed", force: false) }
        }
        self.engine = engine
        tapFormat = format
        log.notice("Microphone on at \(Int(format.sampleRate)) Hz, \(format.channelCount) channels")
    }

    /// Removes the tap and stops the engine. Runs on `controlQueue`.
    private func stopEngine() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        tapFormat = nil
    }

    /// Restarts after `settle` (longer while restarts keep coming), replacing any restart already
    /// waiting. `force`: restart even if the engine still runs in the same format. Runs on `controlQueue`.
    private func scheduleRestart(generation: Int, reason: String, force: Bool) {
        guard lifecycle.isCurrent(generation) else { return }
        restartForced = restartForced || force
        restartToken += 1
        let token = restartToken
        let delay = backoff.settleDelay(at: HostClock.now(), settle: Self.settle)
        controlQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.restart(generation: generation, token: token, reason: reason)
        }
    }

    /// Rebuilds the engine; on failure, tries again after the backoff. Runs on `controlQueue`.
    private func restart(generation: Int, token: Int, reason: String) {
        guard lifecycle.isCurrent(generation), token == restartToken, let processor else { return }
        // A configuration change stops the engine (or changes its format); a notification while it
        // still runs as before (an engine's own start can post one) needs nothing, and acting on it
        // could loop.
        if !restartForced, let engine, engine.isRunning, let tapFormat, engine.inputNode.outputFormat(forBus: 0) == tapFormat {
            return
        }
        restartForced = false
        backoff.restarted(at: HostClock.now())
        stopEngine()
        do {
            try startEngine(processor: processor, generation: generation)
            backoff.succeeded()
            if lost.withLock({ $0 }) != nil { log.notice("Microphone back") }
            lost.withLock { $0 = nil }
            log.notice("Microphone restarted: \(reason, privacy: .public)")
        } catch {
            let delay = backoff.failed()
            let why = (error as? AudioCaptureError).map(\.reason) ?? error.localizedDescription
            log.error("Microphone restart failed (\(self.backoff.failures) in a row): \(why, privacy: .public); next try in \(delay) s")
            if backoff.shouldWarn { lost.withLock { $0 = why } }
            restartForced = true  // There's no engine now: the retry must build one.
            restartToken += 1
            let next = restartToken
            controlQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.restart(generation: generation, token: next, reason: reason)
            }
        }
    }
}

/// When to try restarting the mic again, and when to tell the person it stopped (R3): 0.5, 1, 2,
/// 4 and 8 seconds, then every 10 seconds until Stop; the meeting UI hears from the second failure.
/// Restarts that keep coming (a device that keeps changing, an engine whose start reports a change)
/// are spaced out, so they can't loop.
struct RestartBackoff: Sendable, Equatable {
    static let delays: [Double] = [0.5, 1, 2, 4, 8]
    static let longest: Double = 10
    /// Failed restarts in a row before the meeting UI is told.
    static let warnAfter = 2
    /// More than `burstLimit` restarts within `burstWindow` seconds count as a loop.
    static let burstWindow: Double = 10
    static let burstLimit = 3
    private(set) var failures = 0
    /// When the recent restarts were made (host seconds).
    private(set) var recent: [Double] = []

    /// Records a restart made at `now`.
    mutating func restarted(at now: Double) {
        recent.removeAll { now - $0 > Self.burstWindow }
        recent.append(now)
    }

    /// Seconds to wait before restarting for a change seen at `now`: `settle`, doubling for each
    /// restart past `burstLimit` in the last `burstWindow` seconds, never more than `longest`.
    func settleDelay(at now: Double, settle: Double) -> Double {
        let count = recent.filter { now - $0 <= Self.burstWindow }.count
        guard count >= Self.burstLimit else { return settle }
        return min(Self.longest, settle * pow(2, Double(count - Self.burstLimit + 1)))
    }

    /// Records a failed restart; returns the seconds to wait before the next one.
    mutating func failed() -> Double {
        failures += 1
        return Self.delay(afterFailure: failures)
    }

    mutating func succeeded() {
        failures = 0
    }

    /// Whether the mic has been down long enough to say so.
    var shouldWarn: Bool { failures >= Self.warnAfter }

    static func delay(afterFailure count: Int) -> Double {
        count >= 1 && count <= delays.count ? delays[count - 1] : longest
    }
}
