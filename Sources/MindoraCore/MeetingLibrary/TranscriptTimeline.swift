import Foundation

/// One thing in the transcript column: a spoken line, or a slide at the moment it appeared.
public enum TranscriptEntry: Sendable, Hashable, Identifiable {
    case line(TranscriptLine)
    case slide(CapturedSlide)

    public var id: String {
        switch self {
        case .line(let line): "line-\(line.id)"
        case .slide(let slide): "slide-\(slide.id)"
        }
    }

    public var time: TimeInterval {
        switch self {
        case .line(let line): line.start
        case .slide(let slide): slide.shownAt
        }
    }

    /// The entry ID a slide gets in the timeline, for scrolling to it.
    public static func id(for slide: CapturedSlide) -> String { "slide-\(slide.id)" }
    public static func id(for line: TranscriptLine) -> String { "line-\(line.id)" }
}

/// Puts slides into the transcript where they were shown, and finds the moment a slide belongs to.
public enum TranscriptTimeline {
    /// Lines and slides in time order. A slide shown at the same second a line starts comes first,
    /// since that line is usually about it. Equal times otherwise keep their input order.
    public static func entries(lines: [TranscriptLine], slides: [CapturedSlide]) -> [TranscriptEntry] {
        let tagged = slides.enumerated().map { (entry: TranscriptEntry.slide($1), rank: 0, index: $0) }
            + lines.enumerated().map { (entry: TranscriptEntry.line($1), rank: 1, index: $0) }
        return tagged.sorted { a, b in
            if a.entry.time != b.entry.time { return a.entry.time < b.entry.time }
            if a.rank != b.rank { return a.rank < b.rank }
            return a.index < b.index
        }.map(\.entry)
    }

    /// The line being spoken when the slide appeared: the last one that started at or before it,
    /// or the first line when the slide came before anyone spoke. Nil for an empty transcript.
    public static func line(for slide: CapturedSlide, in lines: [TranscriptLine]) -> TranscriptLine? {
        let ordered = lines.sorted { $0.start < $1.start }
        return ordered.last { $0.start <= slide.shownAt } ?? ordered.first
    }

    /// The slide on screen at a moment: the last one shown at or before it.
    public static func slide(at time: TimeInterval, in slides: [CapturedSlide]) -> CapturedSlide? {
        slides.sorted { $0.shownAt < $1.shownAt }.last { $0.shownAt <= time }
    }
}
