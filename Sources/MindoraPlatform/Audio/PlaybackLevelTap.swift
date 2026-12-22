import AVFoundation
import CoreAudio
import Darwin
import Foundation
import MindoraCore
import os

/// Taps the playing app's sound for the visualizer's bars (N1 fix, 2026-12-20).
///
/// - Only the player's own audio processes: its bundle ID and its helpers (`<id>.helper…`). Never
///   every app: with no match, nothing is tapped and the bars keep their animation. Safari plays
///   through WebKit's GPU process, which every app with a web view has one of under the same
///   bundle ID, so Safari isn't tapped (review): its bars animate.
/// - Rebuilt when the process list changes (a helper that starts playing), like the call tap.
/// - Nothing is kept: each buffer becomes four numbers on the tap's queue and is gone.
/// - The bars lag each buffer by the latency of the device the player sends its sound to (AirPlay
///   or a per-app output included), read again when the tap is rebuilt, when the default output
///   changes and every two seconds while it runs (a player can move its own output, and a
///   device's latency can change), so they move with what you hear.
public final class PlaybackLevelTap: PlaybackMeter, @unchecked Sendable {
    private let system = AudioHardwareSystem.shared
    private let ioQueue = DispatchQueue(label: "dev.mindora.playback-tap.io", qos: .userInitiated)
    private let controlQueue = DispatchQueue(label: "dev.mindora.playback-tap.control")
    // Everything below is read and written only on `controlQueue`.
    private var lifecycle = TapLifecycle()
    private var app: String?
    private var levels: PlaybackLevels?
    private var tap: AudioHardwareTap?
    private var aggregate: AudioHardwareAggregateDevice?
    private var procID: AudioDeviceIOProcID?
    private var tapped: Set<AudioObjectID> = []
    private var listeners: [(selector: AudioObjectPropertySelector, block: AudioObjectPropertyListenerBlock)] = []
    private var latencyTimer: (any DispatchSourceTimer)?

    public init() {}

    public func start(app: String) -> PlaybackLevels {
        let levels = PlaybackLevels(clock: { HostClock.now() })
        controlQueue.async { [self] in
            endRun()
            let generation = lifecycle.start()
            self.app = app
            self.levels = levels
            listen(generation: generation)
            rebuild(generation: generation)
        }
        return levels
    }

    public func stop() {
        controlQueue.async { [self] in endRun() }
    }

    /// Whether a process with `bundleID` plays `app`'s sound: the app itself or one of its helpers.
    /// Never for a WebKit browser, whose own processes play nothing (review): a tap there would
    /// only hear silence while macOS shows its recording indicator.
    static func plays(_ app: String, bundleID: String?) -> Bool {
        guard let bundleID, !app.isEmpty else { return false }
        let (app, id) = (app.lowercased(), bundleID.lowercased())
        guard !webKitBrowsers.contains(app) else { return false }
        return id == app || id.hasPrefix(app + ".")
    }

    /// Browsers whose sound comes out of WebKit's GPU process, shared by every app with a web view.
    private static let webKitBrowsers: Set<String> = ["com.apple.safari", "com.apple.safaritechnologypreview"]

    // MARK: Runs (on `controlQueue`)

    /// Ends the current run: listeners off, tap down. Work made for it does nothing from now on.
    private func endRun() {
        lifecycle.stop()
        for (selector, block) in listeners {
            var address = Self.address(selector)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, controlQueue, block)
        }
        listeners = []
        latencyTimer?.cancel()
        latencyTimer = nil
        teardown()
        (app, levels) = (nil, nil)
    }

    /// Follows the process list (to tap a helper that starts playing) and the default output
    /// device (whose latency the bars wait for).
    private func listen(generation: Int) {
        let processes: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.rebuild(generation: generation)
        }
        let output: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.lifecycle.isCurrent(generation) else { return }
            self.levels?.setLatency(Self.outputLatency(of: Array(self.tapped)))
        }
        for (selector, block) in [(kAudioHardwarePropertyProcessObjectList, processes), (kAudioHardwarePropertyDefaultOutputDevice, output)] {
            var address = Self.address(selector)
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, controlQueue, block) == noErr {
                listeners.append((selector, block))
            }
        }
        // Also every two seconds: the player may move its own output (Music's AirPlay menu), or
        // move only after the default output's notice arrived.
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self, self.lifecycle.isCurrent(generation), !self.tapped.isEmpty else { return }
            self.levels?.setLatency(Self.outputLatency(of: Array(self.tapped)))
        }
        timer.resume()
        latencyTimer = timer
    }

    /// Taps the app's audio processes now, if they changed; with none, nothing is tapped.
    private func rebuild(generation: Int) {
        guard lifecycle.isCurrent(generation), let app, let levels else { return }
        let own = getpid()
        let processes = (try? system.processes) ?? []
        let matching = processes.filter { process in
            guard let pid = try? process.pid, pid != own else { return false }
            return Self.plays(app, bundleID: try? process.bundleID)
        }
        let objects = Set(matching.map(\.id))
        if objects == tapped, tap != nil || objects.isEmpty { return }
        teardown()
        guard !objects.isEmpty else { return }
        do {
            let built = try makeTap(objects: objects, levels: levels)
            do {
                try built.aggregate.start(IOProcID: built.procID)
            } catch {
                destroy(built)
                throw error
            }
            (tap, aggregate, procID, tapped) = (built.tap, built.aggregate, built.procID, objects)
            levels.setLatency(Self.outputLatency(of: Array(objects)))
            Logger(subsystem: "dev.mindora", category: "notch").info(
                "Visualizer listening to \(app, privacy: .public) (\(objects.count) processes)")
        } catch {
            Logger(subsystem: "dev.mindora", category: "notch").error(
                "Visualizer tap failed: \(String(describing: error), privacy: .public)")
        }
    }

    private struct Built {
        var tap: AudioHardwareTap
        var aggregate: AudioHardwareAggregateDevice
        var procID: AudioDeviceIOProcID
    }

    /// A private tap of `objects`, its aggregate device and an IOProc that feeds `levels`, not yet
    /// started. Cleans up after itself on failure.
    private func makeTap(objects: Set<AudioObjectID>, levels: PlaybackLevels) throws -> Built {
        let description = CATapDescription(stereoMixdownOfProcesses: Array(objects))
        description.name = "Mindora visualizer"
        description.uuid = UUID()
        description.isPrivate = true
        guard let tap = try system.makeProcessTap(description: description) else { throw AudioCaptureError.tapUnavailable }
        var aggregate: AudioHardwareAggregateDevice?
        do {
            var streamDescription = try tap.format
            guard let format = AVAudioFormat(streamDescription: &streamDescription) else { throw AudioCaptureError.tapUnavailable }
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Mindora visualizer",
                kAudioAggregateDeviceUIDKey: "dev.mindora.playback-tap.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: try tap.uid, kAudioSubTapDriftCompensationKey: true]],
            ]
            guard let made = try system.makeAggregateDevice(description: composition) else { throw AudioCaptureError.tapUnavailable }
            aggregate = made
            let processor = LevelProcessor(format: format, levels: levels)
            var procID: AudioDeviceIOProcID?
            let status = AudioDeviceCreateIOProcIDWithBlock(&procID, made.id, ioQueue) { _, input, inputTime, _, _ in
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil) else { return }
                processor.process(buffer, hostTime: inputTime.pointee.mHostTime)
            }
            guard status == noErr, let procID else { throw AudioCaptureError.tapUnavailable }
            return Built(tap: tap, aggregate: made, procID: procID)
        } catch {
            if let aggregate { try? system.destroyAggregateDevice(aggregate) }
            try? system.destroyProcessTap(tap)
            throw error
        }
    }

    private func destroy(_ built: Built) {
        AudioDeviceDestroyIOProcID(built.aggregate.id, built.procID)
        try? system.destroyAggregateDevice(built.aggregate)
        try? system.destroyProcessTap(built.tap)
    }

    private func teardown() {
        if let aggregate, let procID {
            try? aggregate.stop(IOProcID: procID)
            AudioDeviceDestroyIOProcID(aggregate.id, procID)
        }
        if let aggregate { try? system.destroyAggregateDevice(aggregate) }
        if let tap { try? system.destroyProcessTap(tap) }
        (tap, aggregate, procID, tapped) = (nil, nil, nil, [])
        ioQueue.sync {}  // Let a buffer in flight finish with the old processor.
    }

    // MARK: Output latency

    /// Seconds from a buffer being played to its sound coming out: the longest latency among the
    /// output devices `processes` play to (a player can send its sound to AirPlay or another
    /// device than the default), else the default output device's.
    static func outputLatency(of processes: [AudioObjectID] = []) -> Double {
        let devices = Set(processes.flatMap { objects(kAudioProcessPropertyDevices, of: $0, scope: kAudioObjectPropertyScopeOutput) })
        if !devices.isEmpty { return devices.map(latency(of:)).max() ?? 0 }
        var device = AudioObjectID(kAudioObjectUnknown)
        guard read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, &device),
            device != AudioObjectID(kAudioObjectUnknown)
        else { return 0 }
        return latency(of: device)
    }

    /// One output device's latency: its own and its first stream's, its safety offset and one I/O
    /// buffer.
    static func latency(of device: AudioObjectID) -> Double {
        var rate: Float64 = 0
        guard read(device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, &rate), rate > 0 else { return 0 }
        var latency: UInt32 = 0, safety: UInt32 = 0, frames: UInt32 = 0, stream: UInt32 = 0
        _ = read(device, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, &latency)
        _ = read(device, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput, &safety)
        _ = read(device, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeOutput, &frames)
        if let first = objects(kAudioDevicePropertyStreams, of: device, scope: kAudioObjectPropertyScopeOutput).first {
            _ = read(first, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal, &stream)
        }
        return Double(latency) / rate + Double(safety) / rate + Double(frames) / rate + Double(stream) / rate
    }

    /// A property that lists audio objects (a device's streams, a process's devices).
    private static func objects(_ selector: AudioObjectPropertySelector, of object: AudioObjectID, scope: AudioObjectPropertyScope) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter { $0 != AudioObjectID(kAudioObjectUnknown) }
    }

    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ value: inout T) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
}

/// Turns the tap's buffers into the bars' levels. Used only on the tap's I/O queue.
private final class LevelProcessor: @unchecked Sendable {
    private let levels: PlaybackLevels
    private let channels: Int
    private let rate: Double
    private var meter: BandMeter
    private var shaper = LevelShaper()
    private var mono: [Float] = []

    init(format: AVAudioFormat, levels: PlaybackLevels) {
        self.levels = levels
        channels = max(1, Int(format.channelCount))
        rate = format.sampleRate > 0 ? format.sampleRate : 48_000
        meter = BandMeter(sampleRate: rate)
    }

    func process(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let data = buffer.floatChannelData else { return }
        if mono.count != frames { mono = [Float](repeating: 0, count: frames) }
        // The channels averaged, interleaved (one pointer, `stride` apart) or not (one per channel).
        let stride = buffer.stride
        let scale = 1 / Float(channels)
        mono.withUnsafeMutableBufferPointer { out in
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in 0..<channels {
                    sum += stride > 1 ? data[0][frame * stride + channel] : data[channel][frame]
                }
                out[frame] = sum * scale
            }
        }
        let (bands, rms) = mono.withUnsafeBufferPointer { (meter.measure($0), BandMeter.rms($0)) }
        let heights = shaper.shape(bands, seconds: Double(frames) / rate)
        let time = hostTime == 0 ? HostClock.now() : HostClock.seconds(hostTime)
        levels.push(heights, at: time, audible: LevelShaper.isAudible(rms: rms))
    }
}
