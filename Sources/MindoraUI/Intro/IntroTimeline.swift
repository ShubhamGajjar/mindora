import Foundation

/// The first-launch intro's score (`docs/specs/REL1.md`): what happens when, in seconds from the start.
/// Pure, so the view draws any moment from the time alone and the tests check the order.
///
/// The story: every screen fades to black; a point of light drops out of the notch and writes the
/// Mindora m; its echoes ripple out; the name and a line; five short chapters, one per thing
/// Mindora does; the privacy promise; then the black drains back into the notch, where Mindora
/// lives, and Setup is underneath.
nonisolated enum IntroTimeline {
    enum Beat: CaseIterable {
        case blackout, spark, drawM, echoes, wordmark, settle, chapters, promise, handoff
    }

    static let duration: Double = 15.4
    /// Where Skip jumps to: the handoff still plays, quickly, so the story ends where Mindora lives.
    static let handoffStart: Double = 13.8

    static func window(_ beat: Beat) -> ClosedRange<Double> {
        switch beat {
        case .blackout: 0.0...0.8
        case .spark: 0.7...1.6
        case .drawM: 1.5...2.9
        case .echoes: 2.7...3.6
        case .wordmark: 3.3...4.6
        case .settle: 5.2...5.8
        case .chapters: chaptersStart...(chaptersStart + Double(Chapter.allCases.count) * chapterLength)
        case .promise: 12.6...13.8
        case .handoff: handoffStart...duration
        }
    }

    /// 0 before the beat, 1 after it, linear in between.
    static func progress(_ beat: Beat, at time: Double) -> Double {
        let span = window(beat)
        guard span.upperBound > span.lowerBound else { return time >= span.upperBound ? 1 : 0 }
        return min(max((time - span.lowerBound) / (span.upperBound - span.lowerBound), 0), 1)
    }

    static let chaptersStart: Double = 5.6
    static let chapterLength: Double = 1.4

    /// One thing Mindora does, with its line.
    enum Chapter: Int, CaseIterable {
        case meetings, dictation, autocomplete, assistant, notch

        var line: String {
            switch self {
            case .meetings: "Remembers every meeting."
            case .dictation: "Types what you say, in the languages you speak."
            case .autocomplete: "Finishes your sentences."
            case .assistant: "Answers, acts, and asks first."
            case .notch: "Lives in your notch."
            }
        }
    }

    /// The chapter on screen and how far into it, or nil between chapters' run.
    static func chapter(at time: Double) -> (chapter: Chapter, progress: Double)? {
        guard time >= chaptersStart else { return nil }
        let index = Int((time - chaptersStart) / chapterLength)
        guard let chapter = Chapter(rawValue: index) else { return nil }
        let start = chaptersStart + Double(index) * chapterLength
        return (chapter, (time - start) / chapterLength)
    }

    static let tagline = "A private mind for your Mac."
    static let promise = "Everything stays on this Mac."
    static let promiseDetail = "Nothing leaves it unless you say so."

    /// Smooth start and end (cubic), for the moves.
    static func ease(_ x: Double) -> Double {
        let x = min(max(x, 0), 1)
        return x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
    }

    /// Quick start, gentle end, for things arriving.
    static func easeOut(_ x: Double) -> Double {
        let x = min(max(x, 0), 1)
        return 1 - pow(1 - x, 3)
    }

    /// A fade in over the first `fade` and out over the last `fade` of 0…1 (a chapter's line).
    static func inOut(_ x: Double, fade: Double = 0.18) -> Double {
        guard x > 0, x < 1 else { return 0 }
        return min(min(x / fade, 1), min((1 - x) / fade, 1))
    }
}
