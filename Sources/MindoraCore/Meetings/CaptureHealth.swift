import Foundation
import Synchronization

/// Something wrong with a track while it records, for the meeting UI (R3). Sources report it
/// through `AudioSource.problem` and `EchoCancelling.problem`; `MeetingRecorder` publishes changes.
public enum CaptureProblem: Sendable, Hashable {
    /// The track's file can't be written (the disk is full, say): its audio isn't being saved,
    /// though the live transcript carries on.
    case notSaving(track: Speaker, reason: String)
    /// The microphone stopped and couldn't be restarted yet; Mindora keeps trying.
    case microphoneLost(reason: String)
    /// The call's audio has been digital silence since the start (Q6): macOS gives the tap only
    /// zeros when Mindora isn't allowed to record system audio.
    case callSilent

    /// One line for the notch or the menu.
    public var message: String {
        switch self {
        case .notSaving(let track, let reason):
            "\(track == .me ? "Your microphone's" : "The call's") audio isn't being saved: \(reason)."
        case .microphoneLost(let reason):
            "The microphone stopped (\(reason)). Mindora keeps trying to restart it."
        case .callSilent:
            "The call's audio is silent, so the other side isn't being recorded. Check Privacy & Security → Screen & System Audio Recording."
        }
    }

    /// A passing notice's two ears: "Audio not saved" · "Your mic".
    public var title: String {
        switch self {
        case .notSaving: "Audio not saved"
        case .microphoneLost: "Mic stopped"
        case .callSilent: "Call is silent"
        }
    }

    /// The banner's line on what still works (UI3).
    public var stillWorks: String {
        switch self {
        case .notSaving: "The live transcript carries on."
        case .microphoneLost: "The call's audio is still recording."
        case .callSilent: "Your microphone is still recording."
        }
    }

    /// The banner's title: the problem in a few words (UI3).
    public var bannerTitle: String {
        switch self {
        case .notSaving(let track, _): track == .me ? "Your microphone's audio isn't being saved" : "The call's audio isn't being saved"
        case .microphoneLost: "The microphone stopped"
        case .callSilent: "The call is silent, so the other side isn't being recorded"
        }
    }

    /// The one button that fixes it, and the System Settings pane it opens.
    public var fix: (title: String, url: String) {
        switch self {
        case .notSaving: ("Open Storage Settings", "x-apple.systempreferences:com.apple.settings.Storage")
        case .microphoneLost: ("Open Sound Settings", "x-apple.systempreferences:com.apple.Sound-Settings.extension?input")
        case .callSilent: ("Open Privacy Settings", PermissionKind.systemAudio.settingsURL)
        }
    }

    public var shortDetail: String {
        switch self {
        case .notSaving(let track, _): track == .me ? "Your mic" : "The call"
        case .microphoneLost: "Retrying"
        case .callSilent: "Check access"
        }
    }
}

/// A track's write failures (R3), shared by the writer queue that reports them and the source
/// that turns them into a `CaptureProblem`. Thread-safe; never touched on an audio thread.
public final class TrackHealth: Sendable {
    /// What a failure means for the log.
    public struct Failure: Sendable, Equatable {
        /// Log this one: the first failure, then at most one line per `logInterval`.
        public var shouldLog: Bool
        /// Failures since the track started.
        public var total: Int
        /// Failures since the last logged line, this one included.
        public var sinceLastLog: Int
    }

    /// Seconds between log lines while writes keep failing.
    public static let logInterval: Double = 60

    private struct State {
        var total = 0
        var failing = false
        var reason: String?
        var lastLogged: Double?
        var sinceLastLog = 0
    }

    private let state = Mutex(State())

    public init() {}

    /// Records a failed write at `now` (seconds on any steady clock) and says whether to log it.
    public func writeFailed(reason: String, at now: Double) -> Failure {
        state.withLock { state in
            state.total += 1
            state.failing = true
            state.reason = reason
            state.sinceLastLog += 1
            let due = state.lastLogged.map { now - $0 >= Self.logInterval } ?? true
            let failure = Failure(shouldLog: due, total: state.total, sinceLastLog: state.sinceLastLog)
            if due {
                state.lastLogged = now
                state.sinceLastLog = 0
            }
            return failure
        }
    }

    /// Records a write that worked. Returns how many writes had failed if this ends a run of
    /// failures (log it once), else nil.
    @discardableResult
    public func writeSucceeded() -> Int? {
        state.withLock { state in
            guard state.failing else { return nil }
            state.failing = false
            return state.total
        }
    }

    /// Why writes are failing, while they are; nil once one works again.
    public var notSavingReason: String? {
        state.withLock { $0.failing ? $0.reason : nil }
    }

    /// Failures since the track started.
    public var failures: Int {
        state.withLock { $0.total }
    }
}

/// Whether a call track has carried anything but digital silence (Q6). Fed from the track's chunks,
/// read once a second by the recorder.
public final class CallSilence: Sendable {
    /// How long the call may be all zeros before it's reported: long enough for a lobby or a quiet
    /// start (review fix).
    public static let after: Double = 45

    private struct State {
        var samples = 0
        var heard = false
        var paused = false
    }

    private let state = Mutex(State())

    public init() {}

    /// While paused the track carries Mindora's own silence (review fix): it isn't counted.
    public func setPaused(_ paused: Bool) {
        state.withLock { $0.paused = paused }
    }

    public func note(_ chunk: AudioChunk) {
        let heard = chunk.samples.contains { abs($0) > 1e-6 }
        state.withLock { state in
            guard !state.paused else { return }
            state.samples += chunk.samples.count
            if heard { state.heard = true }
        }
    }

    public var problem: CaptureProblem? {
        state.withLock { state in
            !state.heard && Double(state.samples) >= Self.after * AudioChunk.sampleRate ? .callSilent : nil
        }
    }
}
