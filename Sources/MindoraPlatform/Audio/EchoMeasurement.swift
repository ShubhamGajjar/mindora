import Accelerate
import AVFoundation
import Foundation
import MindoraCore

/// Measures echo cancellation on a recorded meeting (`Mindora --aec <folder>`, M1.8): runs the
/// same canceller the recorder uses over `me.*` with `them.*` as the reference and reports the
/// echo return loss enhancement (ERLE) and how much of your own speech is kept.
///
/// Frames are 20 ms. "Them only" frames are where the call is loud and the mic is mostly its echo
/// (the mic correlates with the call audio at the echo delay); "Me only" frames are where the
/// mic is loud and the call has been quiet for a while. ERLE is the mic's energy over the
/// cleaned mic's in Them-only frames. LocalVQE also suppresses noise, which counts towards ERLE
/// in those frames too; the report gives the residual level so that can be judged.
public enum EchoMeasurement {
    public struct Report: Sendable {
        public var seconds: Double
        /// How far the echo in the mic lags the call track, in ms, before any shift.
        public var echoDelayMs: Double
        /// The shift applied to the call track's times, in ms.
        public var shiftMs: Double
        public var themOnlySeconds: Double
        public var meOnlySeconds: Double
        /// Mic level over call level in Them-only frames (dB): how loud the echo is.
        public var echoGainDB: Double
        public var erleDB: Double
        /// ERLE over Them-only frames, median of per-second values (robust to a few loud frames).
        public var medianErleDB: Double
        /// 10th percentile of the per-second ERLE.
        public var lowErleDB: Double
        /// The seconds with the least ERLE (second, dB), for listening.
        public var worst: [(second: Int, erle: Double)]
        /// Level of the cleaned mic in Them-only frames, dBFS.
        public var residualDBFS: Double
        /// Cleaned over raw energy in Me-only frames (dB; 0 = all kept).
        public var nearEndChangeDB: Double
        /// Correlation of cleaned and raw mic in Me-only frames (1 = untouched).
        public var nearEndCorrelation: Double
        public var processingSeconds: Double
        public var passedThrough: [EchoCanceller.Event]
        /// What the speech model hears, raw and cleaned (`words`).
        public var words: WordCheck?

        public var text: String {
            String(
                format: """
                    %.0f s of audio; echo lags the call track by %.0f ms (shifted by %.0f ms)
                    Them only: %.0f s, echo at %.1f dB relative to the call
                      ERLE %.1f dB (per second: median %.1f dB, 10th percentile %.1f dB), residual %.1f dBFS
                      least at %@
                    Me only: %.0f s, level change %+.1f dB, correlation with raw %.3f
                    Processed in %.1f s (%.0fx real time)%@
                    """,
                seconds, echoDelayMs, shiftMs, themOnlySeconds, echoGainDB, erleDB, medianErleDB, lowErleDB, residualDBFS,
                worst.map { String(format: "%d s (%.0f dB)", $0.second, $0.erle) }.joined(separator: ", "),
                meOnlySeconds, nearEndChangeDB, nearEndCorrelation, processingSeconds, seconds / max(processingSeconds, 0.001),
                passedThrough.isEmpty ? "" : "\nRaw mic passed through: \(passedThrough)") + (words.map { "\n" + $0.text } ?? "")
        }
    }

    /// Words Parakeet finds in the raw and the cleaned mic: where only you talk (the call quiet),
    /// cleaning should keep them; where only the call talks, they're echo and should go.
    public struct WordCheck: Sendable {
        public var meSeconds: Double
        public var meWordsRaw: Int
        public var meWordsCleaned: Int
        /// Raw words also found in the cleaned transcript.
        public var meRecall: Double
        public var echoSeconds: Double
        public var echoWordsRaw: Int
        public var echoWordsCleaned: Int
        /// Stretches that lost the most words: (start second, raw, cleaned).
        public var losses: [(second: Int, raw: String, cleaned: String)]
        /// Echo stretches whose cleaned version still had words: (start second, text).
        public var echoLeft: [(second: Int, text: String)] = []

        public var text: String {
            String(
                format: "Words, you only (%.0f s, call quiet): %d raw, %d cleaned, %.0f%% of raw words kept\nWords, call only (%.0f s, echo): %d raw, %d cleaned",
                meSeconds, meWordsRaw, meWordsCleaned, meRecall * 100, echoSeconds, echoWordsRaw, echoWordsCleaned)
                + losses.map { "\n  at \($0.second) s raw: \($0.raw)\n         cleaned: \($0.cleaned)" }.joined()
                + echoLeft.map { "\n  echo left at \($0.second) s: \($0.text)" }.joined()
        }
    }

    static let rate = AudioChunk.sampleRate
    static let frame = 320  // 20 ms

    /// - Parameters:
    ///   - shift: milliseconds added to the call track's times; nil lines the echo up
    ///     automatically (`autoDelayMs` of echo delay left, as a live tap would have).
    ///   - limit: only the first `limit` seconds.
    public static func run(
        folder: URL, output: URL? = nil, shift: Double? = nil, autoDelayMs: Double = 20, start: Double = 0, limit: Double? = nil,
        words: Bool = false, gate: EchoGate? = EchoGate(), models: EchoModels = .shared, prepare: (@Sendable ([Float]) -> [Float])? = nil
    ) async throws -> Report {
        func find(_ names: [String]) throws -> URL {
            guard let url = names.map({ folder.appending(path: $0) }).first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: folder.appending(path: names[0]).path])
            }
            return url
        }
        let skip = Int(start * rate)
        let maxSamples = limit.map { Int($0 * rate) + skip }
        var mic = Array(try load(find(["me.m4a", "me.caf", "me.wav"]), maxSamples: maxSamples).dropFirst(skip))
        var them = Array(try load(find(["them.m4a", "them.caf", "them.wav", "them-teams.wav", "them-all.wav"]), maxSamples: maxSamples).dropFirst(skip))
        let count = min(mic.count, them.count)
        mic.removeLast(mic.count - count)
        them.removeLast(them.count - count)

        let delay = estimateDelay(mic: mic, reference: them)
        let shiftSamples = shift.map { Int($0 / 1000 * rate) } ?? (delay - Int(autoDelayMs / 1000 * rate))

        let events = EventLog()
        let canceller = EchoCanceller(
            options: EchoCanceller.Options(maxBacklog: nil, waitForModel: true, gate: gate),
            makeModel: { try await models.session() },
            onEvent: { events.add($0) })
        _ = try await models.load()  // Not timed: a live meeting has it loaded already.
        let started = ContinuousClock.now
        let cleaned = try await process(canceller, mic: prepare?(mic) ?? mic, reference: them, shift: shiftSamples)
        let took = (ContinuousClock.now - started) / .seconds(1)
        if let output { try write(cleaned, to: output) }

        // The call track lined up with the echo in the mic, for classifying frames.
        let aligned = shifted(them, by: delay)
        var (report, echoOnly, quiet) = measure(mic: mic, cleaned: cleaned, reference: aligned)
        if words {
            report.words = try await compareWords(mic: mic, cleaned: cleaned, echoOnly: echoOnly, quiet: quiet)
        }
        report.echoDelayMs = Double(delay) / rate * 1000
        report.shiftMs = Double(shiftSamples) / rate * 1000
        report.processingSeconds = took
        report.passedThrough = events.events
        return report
    }

    /// Feeds both tracks through `canceller` as live chunks would arrive (mic in 85 ms chunks,
    /// the call in 32 ms ones, in time order), without running far ahead of the output.
    static func process(_ canceller: EchoCanceller, mic: [Float], reference: [Float], shift: Int) async throws -> [Float] {
        let (micStream, micIn) = AsyncStream.makeStream(of: AudioChunk.self, bufferingPolicy: .unbounded)
        let (refStream, refIn) = AsyncStream.makeStream(of: AudioChunk.self, bufferingPolicy: .unbounded)
        let out = canceller.run(mic: micStream, reference: refStream)
        let progress = Progress()
        let feeder = Task {
            let (micStep, refStep) = (1_365, 512)
            var (m, r) = (0, 0)
            while m < mic.count {
                // The call track's chunk at sample r plays at time (r + shift).
                while r < reference.count, r + shift <= m + micStep {
                    let end = min(r + refStep, reference.count)
                    refIn.yield(AudioChunk(samples: Array(reference[r..<end]), hostTime: Double(r + shift) / rate))
                    r = end
                }
                let end = min(m + micStep, mic.count)
                micIn.yield(AudioChunk(samples: Array(mic[m..<end]), hostTime: Double(m) / rate))
                m = end
                while m - progress.value > 20 * Int(rate) { try? await Task.sleep(for: .milliseconds(2)) }
            }
            refIn.finish()
            micIn.finish()
        }
        var cleaned: [Float] = []
        cleaned.reserveCapacity(mic.count)
        for await chunk in out {
            cleaned += chunk.samples
            progress.set(cleaned.count)
        }
        await feeder.value
        return cleaned
    }

    /// Lag (samples) of the echo in `mic` behind `reference`: coarse on 10 ms envelopes over
    /// ±1.5 s, then exact on the loudest stretches of the call.
    static func estimateDelay(mic: [Float], reference: [Float]) -> Int {
        let hop = 160
        func envelope(_ x: [Float]) -> [Float] {
            var e = [Float](repeating: 0, count: x.count / hop)
            x.withUnsafeBufferPointer { p in
                for i in e.indices { vDSP_rmsqv(p.baseAddress! + i * hop, 1, &e[i], vDSP_Length(hop)) }
            }
            var mean: Float = 0
            vDSP_meanv(e, 1, &mean, vDSP_Length(e.count))
            return e.map { $0 - mean }
        }
        let (em, er) = (envelope(mic), envelope(reference))
        let span = 150
        var best = (lag: 0, score: -Float.infinity)
        for lag in -span...span {
            let from = max(0, -lag), to = min(er.count, em.count - lag)
            guard to - from > 100 else { continue }
            var score: Float = 0
            em.withUnsafeBufferPointer { m in
                vDSP_dotpr(m.baseAddress! + from + lag, 1, er.withUnsafeBufferPointer { $0.baseAddress! + from }, 1, &score, vDSP_Length(to - from))
            }
            if score > best.score { best = (lag, score) }
        }
        // Refine to the sample on the loudest seconds.
        let coarse = best.lag * hop
        let window = Int(rate)
        let loud = stride(from: 0, to: max(0, reference.count - window), by: window).map { start -> (Int, Float) in
            var rms: Float = 0
            reference.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress! + start, 1, &rms, vDSP_Length(window)) }
            return (start, rms)
        }.sorted { $0.1 > $1.1 }.prefix(30).map(\.0)
        var scores = [Float](repeating: 0, count: 2 * hop * 2 + 1)
        for start in loud {
            for (k, lag) in (coarse - 2 * hop...coarse + 2 * hop).enumerated() {
                let m = start + lag
                guard m >= 0, m + window <= mic.count else { continue }
                var dot: Float = 0
                mic.withUnsafeBufferPointer { mp in
                    reference.withUnsafeBufferPointer { rp in
                        vDSP_dotpr(mp.baseAddress! + m, 1, rp.baseAddress! + start, 1, &dot, vDSP_Length(window))
                    }
                }
                scores[k] += abs(dot)
            }
        }
        guard let peak = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[peak] > 0 else { return coarse }
        return coarse - 2 * hop + peak
    }

    /// `x` delayed by `lag` samples (advanced when negative), same length.
    static func shifted(_ x: [Float], by lag: Int) -> [Float] {
        var y = [Float](repeating: 0, count: x.count)
        for i in max(0, lag)..<min(x.count, x.count + lag) { y[i] = x[i - lag] }
        return y
    }

    /// Classifies 20 ms frames and compares raw and cleaned mic energy in them.
    static func measure(mic: [Float], cleaned: [Float], reference: [Float]) -> (report: Report, echoOnly: [Int], quiet: [Bool]) {
        let n = min(mic.count, cleaned.count, reference.count) / frame
        func energies(_ x: [Float]) -> [Float] {
            var e = [Float](repeating: 0, count: n)
            x.withUnsafeBufferPointer { p in
                for i in 0..<n { vDSP_svesq(p.baseAddress! + i * frame, 1, &e[i], vDSP_Length(frame)) }
            }
            return e
        }
        let (em, ec, er) = (energies(mic), energies(cleaned), energies(reference))
        func db(_ e: Float) -> Float { 10 * log10(max(e / Float(frame), 1e-12)) }
        func floor(_ e: [Float]) -> Float {
            let sorted = e.map(db).sorted()
            return sorted.isEmpty ? -120 : sorted[sorted.count / 10]
        }
        let (micFloor, refFloor) = (floor(em), floor(er))
        // Echo-dominated: the mic matches the call over 320 ms (normalized correlation, ±2 ms).
        func correlation(_ i: Int) -> Float {
            let half = 8 * frame
            let start = max(0, i * frame - half), end = min(n * frame, i * frame + frame + half)
            var best: Float = 0
            for lag in stride(from: -32, through: 32, by: 4) {
                let a = max(start, start + lag), b = min(end, end + lag)
                guard b - a > frame else { continue }
                var dot: Float = 0, mm: Float = 0, rr: Float = 0
                mic.withUnsafeBufferPointer { mp in
                    reference.withUnsafeBufferPointer { rp in
                        vDSP_dotpr(mp.baseAddress! + a, 1, rp.baseAddress! + a - lag, 1, &dot, vDSP_Length(b - a))
                        vDSP_svesq(mp.baseAddress! + a, 1, &mm, vDSP_Length(b - a))
                        vDSP_svesq(rp.baseAddress! + a - lag, 1, &rr, vDSP_Length(b - a))
                    }
                }
                if mm > 0, rr > 0 { best = max(best, abs(dot) / (mm * rr).squareRoot()) }
            }
            return best
        }
        // The call loud, and the mic hearing it: candidates for Them only.
        var candidates: [(index: Int, excess: Float, correlation: Float)] = []
        var strong: [Float] = []
        for i in 0..<n {
            let refDB = db(er[i]), micDB = db(em[i])
            guard refDB > refFloor + 20, refDB > -50, micDB > micFloor + 10 else { continue }
            let c = correlation(i)
            guard c > 0.5 else { continue }
            candidates.append((i, micDB - refDB, c))
            if c > 0.8 { strong.append(micDB - refDB) }
        }
        // How loud the echo is relative to the call, from the frames where the mic is clearly just echo.
        let pool = (strong.count >= 50 ? strong : candidates.map(\.excess)).sorted()
        let echoGain = pool.isEmpty ? 0 : pool[pool.count / 2]
        // More mic than the echo explains means you're talking too (double talk): not Them only.
        let themOnly = candidates.filter { $0.excess <= echoGain + 3 }.map(\.index)
        // Surely echo alone, for the word check: double talk lowers the correlation.
        let echoOnly = candidates.filter { $0.excess <= echoGain + 2 && $0.correlation > 0.75 }.map(\.index)
        var meOnly: [Int] = []
        let quiet = (0..<n).map { db(er[$0]) < max(refFloor + 10, -60) }
        let margin = 15  // 300 ms of quiet call around a Me-only frame.
        for i in 0..<n where db(em[i]) > micFloor + 15 && db(em[i]) > -50 {
            if (max(0, i - margin)...min(n - 1, i + margin)).allSatisfy({ quiet[$0] }) { meOnly.append(i) }
        }
        func sum(_ e: [Float], _ frames: [Int]) -> Double { frames.reduce(0) { $0 + Double(e[$1]) } }
        // Capped at 100 dB: muted residual echo is digital silence.
        func ratioDB(_ a: Double, _ b: Double) -> Double { min(100, 10 * log10(max(a, 1e-20) / max(b, 1e-20))) }
        // Per-second ERLE for the median.
        let bySecond = Dictionary(grouping: themOnly) { $0 / 50 }
        let seconds = bySecond.filter { $0.value.count >= 10 }.map { (second: $0.key, erle: ratioDB(sum(em, $0.value), sum(ec, $0.value))) }
            .sorted { $0.erle < $1.erle }
        let perSecond = seconds.map(\.erle)
        var dot: Double = 0, mm: Double = 0, cc: Double = 0
        for i in meOnly {
            for k in i * frame..<(i + 1) * frame {
                dot += Double(mic[k] * cleaned[k])
                mm += Double(mic[k] * mic[k])
                cc += Double(cleaned[k] * cleaned[k])
            }
        }
        let report = Report(
            seconds: Double(mic.count) / rate, echoDelayMs: 0, shiftMs: 0,
            themOnlySeconds: Double(themOnly.count) * Double(frame) / rate,
            meOnlySeconds: Double(meOnly.count) * Double(frame) / rate,
            echoGainDB: ratioDB(sum(em, themOnly), sum(er, themOnly)),
            erleDB: ratioDB(sum(em, themOnly), sum(ec, themOnly)),
            medianErleDB: perSecond.isEmpty ? 0 : perSecond[perSecond.count / 2],
            lowErleDB: perSecond.isEmpty ? 0 : perSecond[perSecond.count / 10],
            worst: Array(seconds.prefix(5)),
            residualDBFS: 10 * log10(max(sum(ec, themOnly) / Double(max(themOnly.count * frame, 1)), 1e-12)),
            nearEndChangeDB: ratioDB(cc, mm),
            nearEndCorrelation: mm > 0 && cc > 0 ? dot / (mm * cc).squareRoot() : 0,
            processingSeconds: 0, passedThrough: [])
        return (report, echoOnly, quiet)
    }

    static func compareWords(mic: [Float], cleaned: [Float], echoOnly: [Int], quiet: [Bool]) async throws -> WordCheck {
        try await SpeechEngine.shared.prepare()
        let framesPerSecond = Int(rate) / frame
        // Runs of frames, at least 1.5 s long, cut into pieces of at most 15 s, trimmed 0.3 s at each end.
        func runs(_ member: (Int) -> Bool) -> [Range<Int>] {
            var result: [Range<Int>] = []
            var i = 0
            while i < quiet.count {
                guard member(i) else { i += 1; continue }
                var j = i
                while j < quiet.count, member(j) { j += 1 }
                let (a, b) = (i + 15, j - 15)
                if b - a >= framesPerSecond * 3 / 2 {
                    var s = a
                    while s < b {
                        let e = min(b, s + 15 * framesPerSecond)
                        if e - s >= framesPerSecond { result.append(s..<e) }
                        s = e
                    }
                }
                i = j
            }
            return result
        }
        func words(_ text: String) -> [String] {
            text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
        }
        func transcribe(_ x: [Float], _ r: Range<Int>) async -> String {
            (try? await SpeechEngine.shared.transcribe(Array(x[(r.lowerBound * frame)..<min(x.count, r.upperBound * frame)]))) ?? ""
        }
        var check = WordCheck(meSeconds: 0, meWordsRaw: 0, meWordsCleaned: 0, meRecall: 1, echoSeconds: 0, echoWordsRaw: 0, echoWordsCleaned: 0, losses: [])
        var kept = 0
        var losses: [(second: Int, raw: String, cleaned: String, lost: Int)] = []
        for r in runs({ quiet[$0] }) {
            let (raw, clean) = (await transcribe(mic, r), await transcribe(cleaned, r))
            let (rw, cw) = (words(raw), words(clean))
            guard !rw.isEmpty else { continue }
            check.meSeconds += Double(r.count) / Double(framesPerSecond)
            check.meWordsRaw += rw.count
            check.meWordsCleaned += cw.count
            var pool = Dictionary(cw.map { ($0, 1) }, uniquingKeysWith: +)
            var found = 0
            for w in rw where (pool[w] ?? 0) > 0 {
                pool[w]! -= 1
                found += 1
            }
            kept += found
            losses.append((r.lowerBound / framesPerSecond, raw, clean, rw.count - found))
        }
        check.meRecall = check.meWordsRaw == 0 ? 1 : Double(kept) / Double(check.meWordsRaw)
        check.losses = losses.sorted { $0.lost > $1.lost }.prefix(3).filter { $0.lost > 0 }.map { ($0.second, $0.raw, $0.cleaned) }
        // Them-only frames and the 200 ms around each (syllables have gaps).
        var echo = Set<Int>()
        for i in echoOnly { for j in max(0, i - 10)...min(quiet.count - 1, i + 10) { echo.insert(j) } }
        for r in runs({ echo.contains($0) }) {
            check.echoSeconds += Double(r.count) / Double(framesPerSecond)
            let (raw, clean) = (await transcribe(mic, r), await transcribe(cleaned, r))
            check.echoWordsRaw += words(raw).count
            check.echoWordsCleaned += words(clean).count
            if !words(clean).isEmpty, check.echoLeft.count < 3 { check.echoLeft.append((r.lowerBound / framesPerSecond, clean)) }
        }
        return check
    }

    /// A file as 16 kHz mono.
    public static func load(_ url: URL, maxSamples: Int? = nil) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        guard let converter = AVAudioConverter(from: file.processingFormat, to: target) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
        }
        converter.downmix = true
        let block = AVAudioFrameCount(file.processingFormat.sampleRate)
        var samples: [Float] = []
        var ended = false
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(rate) * 4) else { break }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if ended {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: block),
                    (try? file.read(into: buffer, frameCount: block)) != nil, buffer.frameLength > 0
                else {
                    ended = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return buffer
            }
            if let error { throw error }
            if output.frameLength > 0, let channel = output.floatChannelData?[0] {
                samples += UnsafeBufferPointer(start: channel, count: Int(output.frameLength))
            }
            if let maxSamples, samples.count >= maxSamples { return Array(samples.prefix(maxSamples)) }
            if status == .endOfStream || status == .error { break }
        }
        return samples
    }

    /// 16-bit 16 kHz mono WAV.
    static func write(_ samples: [Float], to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        var offset = 0
        while offset < samples.count {
            let n = min(Int(rate) * 10, samples.count - offset)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)), let channel = buffer.floatChannelData?[0] else { break }
            buffer.frameLength = AVAudioFrameCount(n)
            samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress! + offset, count: n) }
            try file.write(from: buffer)
            offset += n
        }
    }

    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [EchoCanceller.Event] = []
        var events: [EchoCanceller.Event] { lock.withLock { list } }
        func add(_ event: EchoCanceller.Event) { lock.withLock { list.append(event) } }
    }

    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func set(_ value: Int) { lock.withLock { count = value } }
    }
}
