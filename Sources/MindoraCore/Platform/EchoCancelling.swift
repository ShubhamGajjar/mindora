import Foundation

/// Removes the call's sound (the far end, heard through the speakers) from the microphone,
/// so the other side's words don't land in Me lines (M1.8, echo cancellation stage 2).
public protocol EchoCancelling: Sendable {
    /// The mic with the call's sound taken out: every mic sample comes out once, in order,
    /// with the mic's host times. `reference` is the call app's audio (the Them track). With
    /// `recording`, the cleaned track is saved there, crash-safe like a source's track; it throws
    /// when that file can't be created (it's the only copy of the Me track), so the meeting doesn't start.
    func cancel(mic: AsyncStream<AudioChunk>, reference: AsyncStream<AudioChunk>, recording: URL?) throws -> AsyncStream<AudioChunk>
    /// The cleaned track's problem, when it saves one (R3): its file isn't being written.
    var problem: CaptureProblem? { get }
}

extension EchoCancelling {
    /// Cancellers that save nothing have nothing to report.
    public var problem: CaptureProblem? { nil }
}

/// One echo-cancelling model session on 16 kHz mono audio (`AudioChunk.sampleRate`).
public protocol EchoModel: Sendable {
    /// Feeds equal-length mic and reference audio and returns the cleaned samples that are
    /// done. Output is sample-aligned with input since the session began (or since `reset`)
    /// but may lag behind it: the total returned never exceeds the total fed.
    func enhance(mic: [Float], reference: [Float]) async throws -> [Float]
    /// Returns every cleaned sample still held back and ends the session.
    func flush() async throws -> [Float]
    /// Forgets held audio and state; the next `enhance` starts a new session.
    func reset() async throws
}
