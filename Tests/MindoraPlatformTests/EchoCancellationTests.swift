import Foundation
import MindoraCore
import Testing
@testable import MindoraPlatform

/// A voiced, speech-like signal: harmonics of a gliding pitch, in syllables of about 200 ms.
func speechLike(seconds: Double, pitch: ClosedRange<Double>, seed: Double) -> [Float] {
    let rate = AudioChunk.sampleRate
    var phase = 0.0
    return (0..<Int(seconds * rate)).map { i in
        let t = Double(i) / rate
        let f0 = pitch.lowerBound + (pitch.upperBound - pitch.lowerBound) * (0.5 + 0.5 * sin(2 * .pi * 0.7 * t + seed))
        phase += 2 * .pi * f0 / rate
        let syllable = max(0, sin(2 * .pi * 2.3 * t + seed * 3))  // On and off, like syllables.
        var v = 0.0
        for (k, weight) in [1.0, 0.8, 0.6, 0.5, 0.35, 0.25, 0.15].enumerated() {
            let formant = 1 + 0.6 * sin(2 * .pi * 0.9 * t + Double(k) + seed)  // A moving spectral shape.
            v += weight * formant * sin(Double(k + 1) * phase)
        }
        return Float(0.08 * syllable * v)
    }
}

@Suite(.serialized) struct EchoCancellationTests {
    static let modelPresent = FileManager.default.fileExists(atPath: EchoModels.shared.modelURL.path)

    /// Far end only for 4 s, then near end only for 4 s. The mic hears the far end 40 ms late
    /// through a little room (two reflections) at half its level.
    @Test(.enabled(if: modelPresent)) func removesASyntheticEcho() async throws {
        let rate = Int(AudioChunk.sampleRate)
        let far = speechLike(seconds: 4, pitch: 110...160, seed: 0) + [Float](repeating: 0, count: 4 * rate)
        let near = [Float](repeating: 0, count: 4 * rate) + speechLike(seconds: 4, pitch: 190...250, seed: 1.7)
        var mic = near
        for (delay, gain) in [(640, Float(0.5)), (800, 0.2), (1_120, 0.1)] {
            for i in delay..<mic.count { mic[i] += gain * far[i - delay] }
        }
        // The model alone (no gate, no residual mute), and then as meetings use it.
        let canceller = EchoCanceller(options: .init(maxBacklog: nil, waitForModel: true, gate: nil), makeModel: { try await EchoModels.shared.session() })
        let cleaned = try await EchoMeasurement.process(canceller, mic: mic, reference: far, shift: 0)
        #expect(cleaned.count == mic.count)
        func energy(_ x: [Float], _ range: Range<Int>) -> Double { range.reduce(0) { $0 + Double(x[$1] * x[$1]) } }
        func db(_ a: Double, _ b: Double) -> Double { 10 * log10(max(a, 1e-20) / max(b, 1e-20)) }
        let echoOnly = (1 * rate)..<(4 * rate)  // After the model's first second.
        let nearOnly = (Int(4.3 * Double(rate)))..<(8 * rate)
        let erle = db(energy(mic, echoOnly), energy(cleaned, echoOnly))
        let kept = db(energy(cleaned, nearOnly), energy(mic, nearOnly))
        print(String(format: "Synthetic echo: ERLE %.1f dB, near end %+.1f dB", erle, kept))
        #expect(erle > 20)
        #expect(kept > -6)
        let gated = try await EchoMeasurement.process(
            EchoCanceller(options: .init(maxBacklog: nil, waitForModel: true), makeModel: { try await EchoModels.shared.session() }),
            mic: mic, reference: far, shift: 0)
        #expect(db(energy(mic, echoOnly), energy(gated, echoOnly)) > 40)
        #expect(db(energy(gated, nearOnly), energy(mic, nearOnly)) > -1)  // The call is quiet: the raw mic.
    }

    /// The cleaned mic is the only copy of the Me track: if its file can't be created, `cancel` throws.
    @Test func throwsWhenTheMeTrackCantBeCreated() {
        let blocker = FileManager.default.temporaryDirectory.appending(path: "mindora-aec-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: blocker.path, contents: Data())  // A file where the folder should be.
        defer { try? FileManager.default.removeItem(at: blocker) }
        let (mic, _) = AsyncStream.makeStream(of: AudioChunk.self)
        let (reference, _) = AsyncStream.makeStream(of: AudioChunk.self)
        #expect(throws: (any Error).self) {
            _ = try LocalVqeEchoCanceller().cancel(mic: mic, reference: reference, recording: blocker.appending(path: "me.caf"))
        }
    }

    /// `MINDORA_AEC_FOLDER=<meeting folder> swift test --filter realRecording`: the ERLE report on a real meeting.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MINDORA_AEC_FOLDER"] != nil))
    func realRecording() async throws {
        let env = ProcessInfo.processInfo.environment
        let folder = URL(fileURLWithPath: env["MINDORA_AEC_FOLDER"]!, isDirectory: true)
        let gain = env["MINDORA_AEC_GAIN"].flatMap(Float.init).map { pow(10, $0 / 20) }
        let hpf = env["MINDORA_AEC_HPF"].flatMap(Float.init)
        let report = try await EchoMeasurement.run(
            folder: folder, output: env["MINDORA_AEC_OUT"].map(URL.init(fileURLWithPath:)),
            shift: env["MINDORA_AEC_SHIFT"].flatMap(Double.init),
            start: env["MINDORA_AEC_START"].flatMap(Double.init) ?? 0,
            limit: env["MINDORA_AEC_LIMIT"].flatMap(Double.init),
            words: env["MINDORA_AEC_WORDS"] != nil,
            gate: env["MINDORA_AEC_GATE"] == "off" ? nil : env["MINDORA_AEC_GATE"] == "nomute" ? EchoGate(residualFloorDBFS: nil) : EchoGate(),
            prepare: { x in
                var y = x
                if let hpf {
                    // One-pole-pair high-pass (2nd order Butterworth-ish via two one-pole stages).
                    let a = Float(exp(-2 * Double.pi * Double(hpf) / 16_000))
                    for _ in 0..<2 {
                        var prevX: Float = 0, prevY: Float = 0
                        for i in y.indices { let v = a * (prevY + y[i] - prevX); prevX = y[i]; prevY = v; y[i] = v }
                    }
                }
                if let gain { y = y.map { $0 * gain } }
                return y
            })
        print("AEC \(folder.lastPathComponent):\n\(report.text)")
    }
}
