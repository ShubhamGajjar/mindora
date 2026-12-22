import Foundation

extension MeetingDetail {
    /// The meeting as Markdown, for Share and Export: summary, decisions, action items as task
    /// checkboxes, slides, then the transcript as `[mm:ss] Name: text` lines.
    public var markdown: String {
        var out = "# \(overview.title)\n\n"
        let date = overview.start.formatted(.dateTime.weekday(.wide).day().month(.wide).year().hour().minute())
        let people = overview.participants.map(\.name).joined(separator: ", ")
        out += "\(date) · \(overview.appName) · \(MeetingClock.duration(overview.duration)) · \(people)\n\n"
        out += "## Summary\n\n\(summary)\n"
        if !decisions.isEmpty {
            out += "\n## Decisions\n\n" + decisions.map { "- \($0)\n" }.joined()
        }
        if !actionItems.isEmpty {
            out += "\n## Action items\n\n"
            for item in actionItems {
                let owner = item.owner.map { "\($0): " } ?? ""
                // In the Mac's time zone (Q2): due dates are local midnight, and ISO's default zone, GMT,
                // put them a day early east of it.
                let due = item.due.map { " (due \($0.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())))" } ?? ""
                out += "- [\(item.isDone ? "x" : " ")] \(owner)\(item.task)\(due)\n"
            }
        }
        if !slides.isEmpty {
            out += "\n## Slides\n\n"
            for slide in slides {
                out += "- [\(MeetingClock.text(slide.shownAt))] Slide \(slide.number): \(slide.title). \(slide.caption)\n"
            }
        }
        out += "\n## Transcript\n\n"
        for line in transcript {
            out += "[\(MeetingClock.text(line.start))] \(participant(line.speakerID)?.name ?? "Unknown"): \(line.text)\n"
        }
        return out
    }
}
