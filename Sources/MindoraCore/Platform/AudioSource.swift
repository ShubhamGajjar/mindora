import Foundation

/// Mono audio at `AudioChunk.sampleRate`, the rate speech models expect.
public struct AudioChunk: Sendable {
    public static let sampleRate = 16_000.0
    /// Chunks every live audio queue holds while its reader waits (R3, docs/specs/R3.md §7d). Capture
    /// sends chunks of at least 50 ms (`TrackProcessor.minimumChunk`), so 12,000 are at least 10
    /// minutes of audio, far past the longest realistic wait for the speech models, whatever the
    /// device's buffer size; at 16 kHz that's under 40 MB for a stalled track.
    public static let liveBufferLimit = 12_000

    public var samples: [Float]
    /// When the first sample was captured, in seconds on the platform's host clock.
    public var hostTime: Double

    public init(samples: [Float], hostTime: Double) {
        self.samples = samples
        self.hostTime = hostTime
    }

    public var duration: Double {
        Double(samples.count) / Self.sampleRate
    }
}

/// One side of a meeting: the call app's sound, or the microphone.
public protocol AudioSource: AnyObject, Sendable {
    /// Starts capturing. Chunks arrive on the stream until `stop()`. With a
    /// `recording` URL, the track is also saved there.
    func start(recording: URL?) throws -> AsyncStream<AudioChunk>
    func stop()
    /// While paused, captured audio is dropped: not saved, not transcribed.
    func setPaused(_ paused: Bool)
    /// What's wrong with this track right now, for the meeting UI (R3): its audio isn't being
    /// saved, or the microphone stopped. Nil while it records normally. Never read on an audio thread.
    var problem: CaptureProblem? { get }
}

extension AudioSource {
    /// Sources that can't pause (a file being transcribed) ignore it.
    public func setPaused(_ paused: Bool) {}

    /// Sources without a file or a device to lose have nothing to report.
    public var problem: CaptureProblem? { nil }
}

/// Turns one track's audio into transcript text. Implementations keep their own
/// state per track, so Me and Them each get a transcriber.
public protocol SpeechTranscriber: Sendable {
    /// Transcribes `chunks` as they arrive and yields one segment per utterance.
    /// Segment times are seconds after `origin` on the host clock.
    func transcribe(_ chunks: AsyncStream<AudioChunk>, speaker: Speaker, origin: Double) -> AsyncStream<TranscriptSegment>
}

