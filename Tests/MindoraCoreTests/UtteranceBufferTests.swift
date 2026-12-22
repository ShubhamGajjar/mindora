import Testing
@testable import MindoraCore

@Suite struct UtteranceBufferTests {
    /// 16 Hz "audio" keeps the numbers readable: sample i holds the value i.
    func buffer() -> UtteranceBuffer {
        UtteranceBuffer(frameLength: 4, sampleRate: 16, preRoll: 0.25)
    }

    func chunk(from first: Int, count: Int, at time: Double) -> AudioChunk {
        AudioChunk(samples: (first..<(first + count)).map(Float.init), hostTime: time)
    }

    /// Q3: a line that never pauses is split at `longestUtterance`, and the speech goes on.
    @Test func splitsSpeechThatNeverPauses() {
        var buffer = buffer()  // 16 Hz: 30 s is 480 samples.
        buffer.append(chunk(from: 0, count: 600, at: 100))
        buffer.speechStarted(at: 0)
        while !buffer.isOpenTooLong, buffer.nextFrame() != nil {}
        #expect(buffer.isOpenTooLong)
        let first = buffer.split()
        #expect(first?.samples.count == 480)
        #expect(buffer.isInUtterance)  // The next line is open at once.
        #expect(buffer.speechEnded(at: 600)?.startTime == 130)
    }

    /// Q3: without voice detection, only the newest audio is kept, and the detector skips ahead.
    @Test func keepsOnlyTheNewestAudioWhileNothingIsExamined() {
        var buffer = buffer()
        buffer.append(chunk(from: 0, count: 16 * 120, at: 100))  // Two minutes, never examined.
        buffer.discardUnexamined(keeping: 60)
        #expect(buffer.nextFrame()?.first == Float(16 * 60))  // Detection resumes at the last minute.
    }

    /// Q3: a frame the detector couldn't take comes back, so later indices stay in step.
    @Test func aReturnedFrameIsHandedOutAgain() {
        var buffer = buffer()
        buffer.append(chunk(from: 0, count: 8, at: 100))
        #expect(buffer.nextFrame() == [0, 1, 2, 3])
        buffer.returnFrame()
        #expect(buffer.nextFrame() == [0, 1, 2, 3])
    }

    @Test func handsOutFramesInOrderOnceEnoughAudioArrived() {
        var buffer = buffer()
        buffer.append(chunk(from: 0, count: 6, at: 100))
        #expect(buffer.nextFrame() == [0, 1, 2, 3])
        #expect(buffer.nextFrame() == nil)
        buffer.append(chunk(from: 6, count: 2, at: 100.375))
        #expect(buffer.nextFrame() == [4, 5, 6, 7])
    }

    @Test func cutsTheUtteranceWithItsHostTimes() {
        var buffer = buffer()
        buffer.append(chunk(from: 0, count: 16, at: 100))
        buffer.speechStarted(at: 4)
        let utterance = buffer.speechEnded(at: 12)
        #expect(utterance?.samples == (4..<12).map(Float.init))
        #expect(utterance?.startTime == 100.25)
        #expect(utterance?.endTime == 100.75)
        #expect(buffer.speechEnded(at: 14) == nil)  // Nothing open any more.
    }

    @Test func usesEachChunksOwnTimeAcrossAGap() {
        var buffer = buffer()
        buffer.append(chunk(from: 0, count: 8, at: 100))
        buffer.append(chunk(from: 8, count: 8, at: 200))  // The source paused for a while.
        #expect(buffer.time(at: 4) == 100.25)
        #expect(buffer.time(at: 12) == 200.25)
    }

    @Test func trimsOldAudioButKeepsThePreRoll() {
        var buffer = buffer()
        buffer.append(chunk(from: 0, count: 16, at: 100))
        for _ in 0..<4 {
            _ = buffer.nextFrame()
        }
        buffer.trim()
        buffer.speechStarted(at: 12)  // Speech found inside the last frame, within the pre-roll.
        #expect(buffer.finish()?.samples == (12..<16).map(Float.init))
    }

    @Test func closesAnOpenUtteranceWhenTheAudioEnds() {
        var buffer = buffer()
        buffer.append(chunk(from: 0, count: 10, at: 0))
        buffer.speechStarted(at: 6)
        #expect(buffer.finish()?.samples == [6, 7, 8, 9])
    }
}
