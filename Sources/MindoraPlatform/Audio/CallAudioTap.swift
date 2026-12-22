import AVFoundation
import CoreAudio
import Darwin
import Foundation
import MindoraCore
import Synchronization
import os

/// Records what a call app plays, through a Core Audio process tap (Them).
///
/// Follows the rules from spike S1 (docs/specs/S1.md):
/// - tap the app's process objects, not its bundle IDs, and rebuild the tap when its
///   process list changes;
/// - put only the tap in the aggregate device (no output-device clock), which keeps
///   working when voice processing is on;
/// - if the app has no audio processes, record every app except Mindora.
public final class CallAudioTap: AudioSource, @unchecked Sendable {
    /// Which processes belong to the call app.
    public struct App: Sendable {
        public var name: String
        public var matches: @Sendable (_ bundleID: String?, _ path: String?) -> Bool

        public init(name: String, matches: @escaping @Sendable (_ bundleID: String?, _ path: String?) -> Bool) {
            self.name = name
            self.matches = matches
        }

        public static let teams = App(name: "teams") { bundleID, path in
            (bundleID?.hasPrefix("com.microsoft.teams") ?? false) || (path?.contains("/Microsoft Teams.app/") ?? false)
        }

        /// The tap for a detected call's app (M1.1). Apps without their own entry, such as a
        /// browser for Meet, match nothing, so the tap records every app but Mindora.
        public static func forCall(_ id: String) -> App {
            switch id {
            case "teams": return .teams
            case "zoom": return App(name: "zoom") { bundleID, _ in bundleID?.hasPrefix("us.zoom.") ?? false }
            case "webex": return App(name: "webex") { bundleID, _ in (bundleID?.hasPrefix("com.cisco.webex") ?? false) || (bundleID?.hasPrefix("com.webex.") ?? false) }
            case "slack": return App(name: "slack") { bundleID, _ in bundleID?.hasPrefix("com.tinyspeck.slackmacgap") ?? false }
            case "discord": return App(name: "discord") { bundleID, _ in bundleID?.hasPrefix("com.hnc.Discord") ?? false }
            default: return App(name: id) { _, _ in false }
            }
        }
    }

    public let app: App
    private let system = AudioHardwareSystem.shared
    private let ioQueue = DispatchQueue(label: "dev.mindora.call-tap.io", qos: .userInitiated)
    private let controlQueue = DispatchQueue(label: "dev.mindora.call-tap.control")
    /// Write failures of the Them track (R3), read by `problem`; thread-safe.
    private let health = TrackHealth()
    // Everything below is read and written only on `controlQueue` (R3: `listener` and `processor`
    // used to be written on the caller's thread while retries read them there).
    private var lifecycle = TapLifecycle()
    private var tap: AudioHardwareTap?
    private var aggregate: AudioHardwareAggregateDevice?
    private var procID: AudioDeviceIOProcID?
    private var tapped: Set<AudioObjectID> = []
    private var processor: TrackProcessor?
    private var listener: AudioObjectPropertyListenerBlock?
    private var recordingAllApps = false
    private static let processListAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    /// True while recording every app because the call app had no audio processes. Don't read it
    /// from `controlQueue` itself.
    public var isRecordingAllApps: Bool { controlQueue.sync { recordingAllApps } }

    public init(app: App = .teams) {
        self.app = app
    }

    /// The Them track's file isn't being written (a full disk, say).
    public var problem: CaptureProblem? {
        health.notSavingReason.map { .notSaving(track: .them, reason: $0) }
    }

    public func start(recording: URL?) throws -> AsyncStream<AudioChunk> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: AudioChunk.self, bufferingPolicy: .bufferingNewest(AudioChunk.liveBufferLimit))
        let processor = try TrackProcessor(continuation: continuation, recording: recording, health: health)
        try controlQueue.sync {
            let generation = lifecycle.start()
            self.processor = processor
            do {
                try rebuild(force: true, generation: generation)
            } catch {
                lifecycle.stop()
                self.processor = nil
                processor.finish()
                throw error
            }
            // Delivered on `controlQueue`; the generation makes a callback from an ended run do nothing.
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.rebuildLogging(generation: generation)
            }
            listener = block
            var address = Self.processListAddress
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, controlQueue, block)
        }
        return stream
    }

    public func setPaused(_ paused: Bool) {
        let processor = controlQueue.sync { self.processor }
        processor?.setPaused(paused)
    }

    /// A rebuild after the app's processes changed. Runs on `controlQueue`. A failure is logged and
    /// retried in two seconds while there's no working tap, so the other side never goes silent
    /// unnoticed; a retry made for a run that has since stopped does nothing (R3).
    private func rebuildLogging(generation: Int) {
        guard lifecycle.isCurrent(generation) else { return }
        do {
            try rebuild(force: false, generation: generation)
        } catch {
            Logger(subsystem: "dev.mindora", category: "capture").error("Call tap rebuild failed: \(String(describing: error), privacy: .public)")
            if lifecycle.shouldRetry(generation, hasTap: tap != nil) {
                controlQueue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.rebuildLogging(generation: generation) }
            }
        }
    }

    public func stop() {
        // Ends the run first, on the queue every retry and callback runs on, so none of them can
        // build a tap after this; then tears down whatever is there.
        let (listener, processor) = controlQueue.sync { () -> (AudioObjectPropertyListenerBlock?, TrackProcessor?) in
            lifecycle.stop()
            teardown()
            defer {
                self.listener = nil
                self.processor = nil
            }
            return (self.listener, self.processor)
        }
        if let listener {
            var address = Self.processListAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, controlQueue, listener)
        }
        ioQueue.sync {}  // Let in-flight buffers land.
        processor?.finish()
    }

    /// Recreates the tap when the call app's audio processes changed. Runs on `controlQueue`, and
    /// only for the current run.
    ///
    /// The new tap and aggregate device are made before the old ones go, so a failure leaves the
    /// working tap in place instead of silence; anything half-made is destroyed, never leaked.
    private func rebuild(force: Bool, generation: Int) throws {
        guard lifecycle.isCurrent(generation), let processor else { return }
        let own = getpid()
        let processes = (try? system.processes) ?? []
        let matching = processes.filter { process in
            guard let pid = try? process.pid, pid != own else { return false }
            return app.matches(try? process.bundleID, Self.executablePath(of: pid))
        }
        let objects = Set(matching.map(\.id))
        guard force || objects != tapped || tap == nil else { return }
        let built = try makeTap(objects: objects, own: own, processor: processor)
        // A tap made for a run that has ended is destroyed, never adopted.
        guard lifecycle.adopts(generation) else {
            destroy(built)
            return
        }
        teardown()
        do {
            try built.aggregate.start(IOProcID: built.procID)
        } catch {
            destroy(built)
            if force { throw error }
            try rebuild(force: true, generation: generation)  // Once more from scratch.
            return
        }
        (self.tap, self.aggregate, self.procID, tapped, recordingAllApps) = (built.tap, built.aggregate, built.procID, objects, objects.isEmpty)
        let pids = matching.compactMap { try? $0.pid }.map(String.init).joined(separator: " ")
        Logger(subsystem: "dev.mindora", category: "capture").notice(
            "Call tap on \(objects.isEmpty ? "all apps (no \(self.app.name) audio processes)" : "\(self.app.name) pids \(pids)", privacy: .public)")
    }

    private struct Built {
        var tap: AudioHardwareTap
        var aggregate: AudioHardwareAggregateDevice
        var procID: AudioDeviceIOProcID
    }

    /// A tap, its aggregate device and an IOProc, not yet started. Cleans up after itself on failure.
    private func makeTap(objects: Set<AudioObjectID>, own: pid_t, processor: TrackProcessor) throws -> Built {
        let description: CATapDescription
        if objects.isEmpty {
            let ownObject = (try? system.process(for: own))?.id
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: ownObject.map { [$0] } ?? [])
        } else {
            description = CATapDescription(stereoMixdownOfProcesses: Array(objects))
        }
        description.name = "Mindora \(app.name)"
        description.uuid = UUID()
        description.isPrivate = true
        guard let tap = try system.makeProcessTap(description: description) else { throw AudioCaptureError.tapUnavailable }
        var aggregate: AudioHardwareAggregateDevice?
        do {
            var streamDescription = try tap.format
            guard let format = AVAudioFormat(streamDescription: &streamDescription) else { throw AudioCaptureError.tapUnavailable }
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Mindora \(app.name)",
                kAudioAggregateDeviceUIDKey: "dev.mindora.call-tap.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: try tap.uid, kAudioSubTapDriftCompensationKey: true]],
            ]
            guard let made = try system.makeAggregateDevice(description: composition) else { throw AudioCaptureError.tapUnavailable }
            aggregate = made
            // The chunk size and rate the live queue is sized by (R3, item 7d), once per tap.
            let sizeNoted = Atomic<Bool>(false)
            let appName = app.name
            var procID: AudioDeviceIOProcID?
            let status = AudioDeviceCreateIOProcIDWithBlock(&procID, made.id, ioQueue) { _, input, inputTime, _, _ in
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil) else { return }
                if !sizeNoted.exchange(true, ordering: .relaxed) {
                    let (frames, rate, channels) = (buffer.frameLength, Int(format.sampleRate), format.channelCount)
                    DispatchQueue.global(qos: .utility).async {  // Logged off the audio path.
                        Logger(subsystem: "dev.mindora", category: "capture").notice(
                            "Call tap buffers (\(appName, privacy: .public)): \(frames) frames at \(rate) Hz, \(channels) channels")
                    }
                }
                processor.process(buffer, time: HostClock.seconds(inputTime.pointee.mHostTime))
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

    /// Stops and removes the current tap. Runs on `controlQueue`.
    private func teardown() {
        if let aggregate, let procID {
            try? aggregate.stop(IOProcID: procID)
            AudioDeviceDestroyIOProcID(aggregate.id, procID)
        }
        if let aggregate {
            try? system.destroyAggregateDevice(aggregate)
        }
        if let tap {
            try? system.destroyProcessTap(tap)
        }
        (tap, aggregate, procID, tapped) = (nil, nil, nil, [])
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// A capture source's run bookkeeping (R3: the call tap and the mic), apart from Core Audio so it
/// can be tested. Each `start` begins a new generation and `stop` ends it; retries and callbacks
/// carry the generation they were made for and do nothing once it's over, so a retry scheduled
/// before Stop can never build a tap (or an engine) after it. Used only on the source's control queue.
struct TapLifecycle: Sendable, Equatable {
    private(set) var generation = 0
    private(set) var isRunning = false

    /// Begins a run; returns its generation.
    mutating func start() -> Int {
        generation += 1
        isRunning = true
        return generation
    }

    /// Ends the run: every generation handed out so far is stale from now on.
    mutating func stop() {
        generation += 1
        isRunning = false
    }

    /// Whether work made for `generation` may still act.
    func isCurrent(_ generation: Int) -> Bool {
        isRunning && generation == self.generation
    }

    /// After a failed rebuild: try again only for the current run, and only while there's no working tap.
    func shouldRetry(_ generation: Int, hasTap: Bool) -> Bool {
        isCurrent(generation) && !hasTap
    }

    /// Whether a tap just built for `generation` may be kept; otherwise it's destroyed at once.
    func adopts(_ generation: Int) -> Bool {
        isCurrent(generation)
    }
}

public enum AudioCaptureError: Error, Sendable, CustomStringConvertible {
    case tapUnavailable
    case microphoneUnavailable(String)

    public var description: String {
        switch self {
        case .tapUnavailable: "Core Audio couldn't create the call-audio tap."
        case .microphoneUnavailable(let reason): "The microphone couldn't start (\(reason))."
        }
    }

    /// The reason in a few words, for messages that say the rest themselves.
    var reason: String {
        switch self {
        case .tapUnavailable: "Core Audio couldn't create the call-audio tap"
        case .microphoneUnavailable(let reason): reason
        }
    }
}
