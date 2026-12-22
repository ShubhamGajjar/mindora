import AVFoundation
import Foundation
import MindoraCore
import Synchronization

/// Feeds an audio file through the meeting pipeline, as fast as it can be read or, with
/// `realTime`, at the pace it was spoken (to measure live captions): for offline transcription
/// (`Mindora --transcribe`) and tests. Chunk times start at `startTime`, so two files can be
/// lined up like live tracks.
public final class AudioFileSource: AudioSource, @unchecked Sendable {
    // @unchecked: `reading` is behind its lock; the rest is set once.

    public let url: URL
    public let startTime: Double
    public let realTime: Bool
    /// The read in progress, so `stop()` can end it.
    private let reading = Mutex<Task<Void, Never>?>(nil)
    /// Seconds of audio read ahead of what the listener has taken (Q3): a file decodes far faster
    /// than speech is recognized, and the whole track used to wait in memory (about 230 MB an hour).
    static let readAhead = 30.0

    public init(url: URL, startTime: Double = 0, realTime: Bool = false) {
        self.url = url
        self.startTime = startTime
        self.realTime = realTime
    }

    public func start(recording: URL?) throws -> AsyncStream<AudioChunk> {
        let file = try AVAudioFile(forReading: url)
        let (stream, continuation) = AsyncStream.makeStream(of: AudioChunk.self, bufferingPolicy: .unbounded)
        let processor = try TrackProcessor(continuation: continuation, recording: recording)
        let format = file.processingFormat
        let blockFrames = AVAudioFrameCount(format.sampleRate / 2)  // Half a second per read.
        let startTime = startTime
        let realTime = realTime
        let taken = Mutex(startTime)  // The end of the last chunk the listener took, in chunk time.
        let reader = Task.detached {
            let began = ContinuousClock.now
            var position: AVAudioFramePosition = 0
            while !Task.isCancelled, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockFrames) {
                do {
                    try file.read(into: buffer, frameCount: blockFrames)
                } catch {
                    break
                }
                guard buffer.frameLength > 0 else { break }
                let at = startTime + Double(position) / format.sampleRate
                if realTime {
                    // Handed over once it has been "said", as a microphone would.
                    let end = Double(position + AVAudioFramePosition(buffer.frameLength)) / format.sampleRate
                    try? await Task.sleep(until: began + .seconds(end), clock: .continuous)
                } else {
                    // At most `readAhead` seconds ahead of the listener (Q3).
                    while !Task.isCancelled, at - taken.withLock({ $0 }) > Self.readAhead {
                        try? await Task.sleep(for: .milliseconds(20))
                    }
                }
                processor.process(buffer, time: at)
                position += AVAudioFramePosition(buffer.frameLength)
            }
            processor.finish()
        }
        reading.withLock { $0 = reader }
        // The listener's side: each chunk taken lets the reader go on.
        let chunks = ChunkIterator(stream.makeAsyncIterator())
        return AsyncStream(unfolding: {
            guard let chunk = await chunks.next() else { return nil }
            taken.withLock { $0 = chunk.hostTime + chunk.duration }
            return chunk
        }, onCancel: { reader.cancel() })
    }

    /// Ends the read (Q3: it used to do nothing, so the whole file was always decoded).
    public func stop() {
        reading.withLock { $0 }?.cancel()
    }

    /// The processor's stream, read by one listener only.
    private final class ChunkIterator: @unchecked Sendable {
        // @unchecked: only the single listener of the returned stream calls `next`.
        private var iterator: AsyncStream<AudioChunk>.Iterator
        init(_ iterator: AsyncStream<AudioChunk>.Iterator) { self.iterator = iterator }
        func next() async -> AudioChunk? { await iterator.next() }
    }
}
