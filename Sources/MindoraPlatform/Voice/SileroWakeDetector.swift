import FluidAudio
import Foundation
import MindoraCore

/// The wake listener's voice detector (M5.2): Silero VAD through the shared speech engine, at live
/// priority (each call is about a millisecond), with its own stream state. Quiet frames skip the
/// model: below about -50 dBFS nothing is speech, so a silent room costs almost nothing.
public actor SileroWakeDetector: WakeVoiceDetecting {
    public nonisolated let frameLength = 4_096
    private let engine: SpeechEngine
    private var state: VadStreamState?
    private var inSpeech = false
    /// RMS below this is silence (-50 dBFS).
    static let quiet: Float = 0.003

    public init(engine: SpeechEngine = .shared) { self.engine = engine }

    public func prepare() async throws { try await engine.prepareVoice() }

    public func reset() async throws {
        state = try await engine.newVoiceState()
        inSpeech = false
    }

    public func process(_ frame: [Float]) async throws -> VoiceEdge? {
        if !inSpeech, Self.rms(frame) < Self.quiet { return nil }
        if state == nil { state = try await engine.newVoiceState() }
        guard let current = state else { return nil }
        let result = try await engine.detectVoice(frame, state: current, priority: .live)
        state = result.state
        switch result.event?.kind {
        case .speechStart?:
            inSpeech = true
            return .started
        case .speechEnd?:
            inSpeech = false
            return .ended
        case nil:
            return nil
        }
    }

    static func rms(_ frame: [Float]) -> Float {
        guard !frame.isEmpty else { return 0 }
        return (frame.reduce(0) { $0 + $1 * $1 } / Float(frame.count)).squareRoot()
    }
}
