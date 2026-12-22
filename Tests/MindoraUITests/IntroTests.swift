import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import MindoraUI

/// The first-launch intro (REL1): its score, its sound, and when it plays.
@MainActor
struct IntroTests {
    @Test func theStoryRunsInOrderAndEndsAtTheNotch() {
        let beats = IntroTimeline.Beat.allCases.map(IntroTimeline.window)
        // Each beat starts no earlier than the one before, and the handoff is last, at the end.
        for (earlier, later) in zip(beats, beats.dropFirst()) { #expect(earlier.lowerBound <= later.lowerBound) }
        #expect(IntroTimeline.window(.handoff).upperBound == IntroTimeline.duration)
        #expect(IntroTimeline.window(.handoff).lowerBound == IntroTimeline.handoffStart)
        #expect(IntroTimeline.window(.chapters).upperBound <= IntroTimeline.window(.promise).lowerBound)
        // Short enough to sit through, long enough to say what Mindora does.
        #expect((12...20).contains(IntroTimeline.duration))
        #expect(IntroTimeline.progress(.drawM, at: 0) == 0)
        #expect(IntroTimeline.progress(.drawM, at: 99) == 1)
    }

    @Test func eachChapterHasItsTurn() {
        let start = IntroTimeline.chaptersStart, length = IntroTimeline.chapterLength
        #expect(IntroTimeline.chapter(at: start - 0.1) == nil)
        for chapter in IntroTimeline.Chapter.allCases {
            let middle = start + (Double(chapter.rawValue) + 0.5) * length
            #expect(IntroTimeline.chapter(at: middle)?.chapter == chapter)
            #expect(abs((IntroTimeline.chapter(at: middle)?.progress ?? 0) - 0.5) < 0.001)
            #expect(!chapter.line.isEmpty)
        }
        #expect(IntroTimeline.chapter(at: start + Double(IntroTimeline.Chapter.allCases.count) * length + 0.01) == nil)
        // A line fades in and out, and is fully there in its middle.
        #expect(IntroTimeline.inOut(0.5) == 1)
        #expect(IntroTimeline.inOut(0) == 0)
        #expect(IntroTimeline.inOut(1) == 0)
    }

    @Test func theSoundIsQuietAndNeverClips() {
        let rendered = IntroSound.render()
        let rate = IntroSound.sampleRate
        #expect(rendered.story.left.count == Int((IntroTimeline.duration + 1.5) * rate))
        #expect(rendered.story.left.count == rendered.story.right.count)
        for samples in [rendered.story.left, rendered.story.right, rendered.handoff.left, rendered.handoff.right] {
            let peak = samples.map(abs).max() ?? 0
            #expect(peak <= 0.2501)
            #expect(peak > 0.1)  // Not silent.
        }
        // Silent before the pad comes in, so the black fade starts in quiet.
        #expect(rendered.story.left.prefix(Int(0.25 * rate)).allSatisfy { $0 == 0 })
    }

    @Test func itPlaysOnceOnAFreshInstall() throws {
        let defaults = try #require(UserDefaults(suiteName: "intro-tests-\(UUID().uuidString)"))
        #expect(IntroController.shouldPlay(firstRun: true, defaults: defaults))
        #expect(!IntroController.shouldPlay(firstRun: false, defaults: defaults))
        defaults.set(true, forKey: IntroController.playedKey)
        #expect(!IntroController.shouldPlay(firstRun: true, defaults: defaults))
    }

    @Test func theNotchIsWhereTheStoryEnds() {
        // The m's writing line covers the whole glyph: up, over both humps, down, then the middle stem.
        let line = MindoraMarkLayer(.mCentreline).path(in: CGRect(x: 0, y: 0, width: 672, height: 672))
        let glyph = MindoraMarkLayer(.m).path(in: CGRect(x: 0, y: 0, width: 672, height: 672))
        #expect(abs(line.boundingRect.minX - glyph.boundingRect.minX - 30) < 1)  // Half the stroke in from the edge.
        #expect(abs(line.boundingRect.maxY - glyph.boundingRect.maxY) < 1)
    }
}

/// The intro's sound graph (2026-12-21): both players connected, so starting either can't raise.
@MainActor
@Suite struct IntroSoundGraphTests {
    @Test func bothPlayersReachTheReverb() throws {
        let sound = try #require(IntroSound(IntroSound.render()))
        #expect(sound.playersConnected)
    }
}
