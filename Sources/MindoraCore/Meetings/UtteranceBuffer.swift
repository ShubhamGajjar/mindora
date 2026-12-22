import Foundation

/// Keeps a track's recent audio and cuts out utterances at the sample indices a
/// voice-activity detector reports. Indices count from the track's first sample.
public struct UtteranceBuffer: Sendable {
    public struct Utterance: Sendable, Equatable {
        public var samples: [Float]
        /// Host-clock seconds.
        public var startTime: Double
        public var endTime: Double
    }

    /// Samples per detector frame (Silero VAD: 256 ms at 16 kHz).
    public let frameLength: Int
    public let sampleRate: Double
    /// Audio kept before the current position, in case speech turns out to have started there.
    private let preRoll: Int
    /// Audio from `baseIndex` on lives at `storage[head...]`; trimming moves `head` and the
    /// array is compacted only now and then, so trimming stays cheap with a long backlog.
    private var storage: [Float] = []
    private var head = 0
    private var baseIndex = 0
    private var nextFrameIndex = 0
    private var anchors: [Anchor] = []
    private var openStart: Int?
    /// How far into the open utterance a streaming recognizer has been fed.
    private var fedIndex: Int?

    private struct Anchor: Sendable {
        var index: Int
        var time: Double
    }

    public init(frameLength: Int = 4_096, sampleRate: Double = AudioChunk.sampleRate, preRoll: Double = 0.5) {
        self.frameLength = frameLength
        self.sampleRate = sampleRate
        self.preRoll = Int(preRoll * sampleRate)
    }

    /// Index one past the newest sample.
    public var endIndex: Int { baseIndex + storage.count - head }

    /// Samples `from..<to`, absolute indices within what's kept.
    private func slice(_ from: Int, _ to: Int) -> [Float] {
        Array(storage[(head + from - baseIndex)..<(head + to - baseIndex)])
    }
    public var isInUtterance: Bool { openStart != nil }

    public mutating func append(_ chunk: AudioChunk) {
        guard !chunk.samples.isEmpty else { return }
        anchors.append(Anchor(index: endIndex, time: chunk.hostTime))
        storage += chunk.samples
    }

    /// The next frame for the detector, once enough audio has arrived.
    public mutating func nextFrame() -> [Float]? {
        guard nextFrameIndex + frameLength <= endIndex else { return nil }
        let start = nextFrameIndex
        nextFrameIndex += frameLength
        return slice(start, start + frameLength)
    }

    public mutating func speechStarted(at index: Int) {
        openStart = max(baseIndex, min(index, endIndex))
        fedIndex = nil
    }

    /// The open utterance's audio not handed out yet, up to what the detector has looked at,
    /// for streaming recognizers (M1.3). Nil outside an utterance.
    public mutating func takeOpenAudio() -> [Float]? {
        guard let start = openStart else { return nil }
        let from = max(fedIndex ?? start, baseIndex)
        let to = min(nextFrameIndex, endIndex)
        guard to > from else { return [] }
        fedIndex = to
        return slice(from, to)
    }

    /// Index one past the last sample `takeOpenAudio` handed out, while an utterance is open.
    public var openAudioEnd: Int? { openStart == nil ? nil : fedIndex }

    /// Samples of the open utterance already handed out by `takeOpenAudio`.
    public var openAudioTaken: Int {
        guard let start = openStart, let fed = fedIndex else { return 0 }
        return max(0, fed - start)
    }

    /// The longest a line runs before it's split (Q3): speech that never pauses for the detector
    /// (music, a talk) kept all its audio, unstored, for as long as it went on.
    public static let longestUtterance = 30.0

    /// Samples in the open utterance, up to what the detector has looked at.
    public var openLength: Int { openStart.map { max(0, min(nextFrameIndex, endIndex) - $0) } ?? 0 }

    /// Whether the open utterance has run past `longestUtterance`.
    public var isOpenTooLong: Bool { openLength >= Int(Self.longestUtterance * sampleRate) }

    /// Ends the open utterance where the detector has got to and opens the next one right there, so
    /// the speech goes on in a new line (Q3).
    public mutating func split() -> Utterance? {
        guard openStart != nil else { return nil }
        let at = min(nextFrameIndex, endIndex)
        let utterance = speechEnded(at: at)
        speechStarted(at: at)
        return utterance
    }

    /// Without voice detection nothing is examined, so nothing is trimmed: this keeps only the
    /// newest `seconds` (Q3; the rest was kept, 230 MB an hour per track) and skips the detector past
    /// what's dropped, for when it comes back.
    public mutating func discardUnexamined(keeping seconds: Double) {
        guard openStart == nil else { return }
        let keepFrom = endIndex - Int(seconds * sampleRate)
        guard keepFrom > nextFrameIndex else { return }
        nextFrameIndex = keepFrom
        trim()
    }

    /// Where the detector has got to: the next frame starts here. A new detector state counts its
    /// samples from 0, so events from it are offset by this (review fix).
    public var examinedIndex: Int { nextFrameIndex }

    /// Gives back the last frame handed out, when the detector couldn't take it, so the detector's
    /// sample count stays in step with the buffer's (Q3: a skipped frame shifted every later line).
    public mutating func returnFrame() {
        nextFrameIndex = max(baseIndex, nextFrameIndex - frameLength)
    }

    /// The utterance that just ended, or nil if none was open.
    public mutating func speechEnded(at index: Int) -> Utterance? {
        guard let start = openStart else { return nil }
        openStart = nil
        fedIndex = nil
        let end = max(start, min(index, endIndex))
        let utterance = Utterance(
            samples: slice(start, end),
            startTime: time(at: start),
            endTime: time(at: end)
        )
        trim()
        return utterance
    }

    /// Closes an utterance still open when the audio ends.
    public mutating func finish() -> Utterance? {
        speechEnded(at: endIndex)
    }

    /// Host-clock seconds of a sample, from the chunk it arrived in.
    public func time(at index: Int) -> Double {
        guard let anchor = anchors.last(where: { $0.index <= index }) ?? anchors.first else { return 0 }
        return anchor.time + Double(index - anchor.index) / sampleRate
    }

    /// Drops audio that no utterance can need any more. Call after each frame.
    public mutating func trim() {
        let keepFrom = max(baseIndex, (openStart ?? nextFrameIndex) - preRoll)
        guard keepFrom > baseIndex else { return }
        head += keepFrom - baseIndex
        baseIndex = keepFrom
        if head >= 1 << 16, head * 2 >= storage.count {
            storage.removeFirst(head)
            head = 0
        }
        if let last = anchors.lastIndex(where: { $0.index <= keepFrom }), last > 0 {
            anchors.removeFirst(last)
        }
    }
}
