import AVFoundation
import Foundation
import MindoraCore

/// Converts a meeting's crash-safe CAF tracks to compact AAC once it has stopped (M1.2):
/// `me.caf` becomes `me.m4a` (about a tenth of the size), then the CAF is deleted.
/// Running it again after an interruption is safe: it starts the conversion over.
public enum AudioFinalizer {
    /// Converts each track on its own, so one bad file doesn't hold up the other. A CAF that
    /// can't be read (a crash right at the start leaves just a header) is renamed `.broken` and
    /// reported as a permanent failure, since retrying can't fix it.
    public static func finalize(folder: URL) throws {
        var broken: [String] = []
        var lastError: (any Error)?
        for track in ["me", "them"] {
            let caf = folder.appending(path: "\(track).caf")
            guard FileManager.default.fileExists(atPath: caf.path) else { continue }
            let input: AVAudioFile
            do {
                input = try AVAudioFile(forReading: caf)
            } catch {
                try? FileManager.default.moveItem(at: caf, to: folder.appending(path: "\(track).caf.broken"))
                broken.append(track)
                continue
            }
            // A track with no audio (stopped at once) has nothing to keep: converting it would make
            // a file that can't open, and the check would retry forever (review fix).
            if input.length == 0 {
                try? FileManager.default.removeItem(at: caf)
                continue
            }
            do {
                try convert(input, track: track, in: folder)
                try FileManager.default.removeItem(at: caf)
            } catch {
                lastError = error  // Worth retrying: the disk was full, say.
            }
        }
        if let lastError { throw lastError }
        if !broken.isEmpty { throw PermanentJobFailure("unreadable audio set aside: \(broken.joined(separator: ", "))") }
    }

    private static func convert(_ input: AVAudioFile, track: String, in folder: URL) throws {
        let m4a = folder.appending(path: "\(track).m4a")
        // The temporary name keeps the real extension: AVAudioFile picks the container from it, and
        // ".partial" gave CAF files named .m4a, which no player opens (they never played back).
        let partial = folder.appending(path: ".\(track).partial.m4a")
        try? FileManager.default.removeItem(at: partial)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: input.processingFormat.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        do {
            // The output is closed (and its container written) when this scope ends.
            let output = try AVAudioFile(forWriting: partial, settings: settings, commonFormat: input.processingFormat.commonFormat, interleaved: false)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 16_000 * 10) else {
                throw ConversionFailure("no buffer to convert \(track)")
            }
            while input.framePosition < input.length {
                try input.read(into: buffer)
                if buffer.frameLength == 0 { break }
                try output.write(from: buffer)
            }
        }
        // Checked before the CAF can go (Q2): the container is written as the file closes, and an
        // error there (a full disk) is never reported.
        try verify(partial, lasts: Double(input.length) / input.processingFormat.sampleRate)
        if FileManager.default.fileExists(atPath: m4a.path) {
            _ = try FileManager.default.replaceItemAt(m4a, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: m4a)
        }
    }

    /// `finalize` off the caller's actor: converting an hour of audio mustn't hold up the meeting service.
    @concurrent public static func finalizeInBackground(folder: URL) async throws {
        try finalize(folder: folder)
    }

    /// Converts one recording (a voice note's .caf) to mono AAC at `output`, off the caller's actor.
    @concurrent public static func convertToAAC(from input: URL, to output: URL) async throws {
        try convertToAACNow(from: input, to: output)
    }

    static func convertToAACNow(from input: URL, to output: URL) throws {
        let file = try AVAudioFile(forReading: input)
        let partial = Self.partial(for: output)
        try? FileManager.default.removeItem(at: partial)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: file.processingFormat.sampleRate, AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        do {
            let out = try AVAudioFile(forWriting: partial, settings: settings, commonFormat: file.processingFormat.commonFormat, interleaved: false)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000 * 10) else {
                throw ConversionFailure("no buffer to convert \(input.lastPathComponent)")
            }
            while file.framePosition < file.length {
                try file.read(into: buffer)
                if buffer.frameLength == 0 { break }
                try out.write(from: buffer)
            }
        }
        try verify(partial, lasts: Double(file.length) / file.processingFormat.sampleRate)  // Before the original is replaced (Q2).
        if FileManager.default.fileExists(atPath: output.path) {
            _ = try FileManager.default.replaceItemAt(output, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: output)
        }
    }

    /// A conversion that didn't produce a whole file; the source is kept, and the job retries.
    struct ConversionFailure: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    /// The written file opens and lasts as long as its source, give or take half a second (AAC's
    /// padding is far less). Otherwise it's deleted and the conversion fails, keeping the source.
    static func verify(_ url: URL, lasts expected: Double) throws {
        let written: Double
        do {
            let file = try AVAudioFile(forReading: url)
            written = Double(file.length) / file.processingFormat.sampleRate
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw ConversionFailure("the converted audio doesn't open: \(error.localizedDescription)")
        }
        guard abs(written - expected) <= 0.5 else {
            try? FileManager.default.removeItem(at: url)
            throw ConversionFailure("the converted audio lasts \(Int(written)) s instead of \(Int(expected)) s")
        }
    }

    /// A temporary file beside `output` with the same extension (see `convert`).
    static func partial(for output: URL) -> URL {
        output.deletingLastPathComponent().appending(path: ".\(output.deletingPathExtension().lastPathComponent).partial.\(output.pathExtension)")
    }

    /// The file is CAF whatever its name says (its first bytes are "caff").
    public static func isCAF(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4)) == Data("caff".utf8)
    }

    /// Rewrites every .m4a in `folder` that is really a CAF (written before the fix) as a real MPEG-4
    /// file, in place. Returns how many were repaired.
    @discardableResult
    public static func repairContainers(in folder: URL) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var repaired = 0
        for file in files where file.pathExtension == "m4a" && isCAF(file) {
            if (try? convertToAACNow(from: file, to: file)) != nil { repaired += 1 }
        }
        return repaired
    }

    /// How long a track is, in seconds, or nil without one.
    public static func duration(folder: URL) -> Double? {
        let lengths = ["me.caf", "them.caf", "me.m4a", "them.m4a"].compactMap { name -> Double? in
            guard let file = try? AVAudioFile(forReading: folder.appending(path: name)) else { return nil }
            return Double(file.length) / file.processingFormat.sampleRate
        }
        return lengths.max()
    }
}
