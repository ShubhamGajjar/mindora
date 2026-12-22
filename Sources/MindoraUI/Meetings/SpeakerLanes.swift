import AppKit
import MindoraCore
import SwiftUI
import UniformTypeIdentifiers

/// Who spoke, and when (B5, BMeetingDetail): a lane per speaker with their turns, diamonds where
/// decisions were made and squares where slides appeared. It's also the scrubber: click or drag to
/// move the playhead, and the transcript and the recording follow. A tick under the finger as the
/// playhead crosses a decision.
struct SpeakerLanes: View {
    let detail: MeetingDetail
    /// The lanes, worked out once per transcript (`SpeakerLaneLayout.lanes`).
    let lanes: [SpeakerLaneLayout.Lane]
    /// Where each decision was said, in seconds (matched to the transcript).
    let decisionTimes: [TimeInterval]
    /// The playhead, in seconds.
    let playhead: TimeInterval
    /// Moves the playhead (and the recording) while you drag.
    var scrub: (TimeInterval) -> Void
    /// The drag ended here: the transcript follows (B5 review: following every step scrolled the
    /// lanes out of view mid-drag).
    var scrubEnded: (TimeInterval) -> Void = { _ in }
    @State private var lastScrub: TimeInterval?
    @ScaledMetric(relativeTo: .caption) private var laneHeight: CGFloat = 14

    private var duration: TimeInterval { max(1, detail.overview.duration, (detail.transcript.map(\.start).max() ?? 0) + 5) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Who spoke, and when")
                    .font(.system(size: 11, weight: .semibold)).textCase(.uppercase)
                    .foregroundStyle(Palette.secondaryText)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text("Diamonds: decisions · squares: slides").windowText(.meta).foregroundStyle(Palette.secondaryText)
            }
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .trailing, spacing: 6) {
                    ForEach(lanes) { lane in
                        Text(lane.name).windowText(.meta).foregroundStyle(Palette.text).lineLimit(1).frame(height: laneHeight)
                    }
                    Color.clear.frame(height: 10)
                }
                .frame(width: 70, alignment: .trailing)
                GeometryReader { proxy in
                    let width = proxy.size.width
                    ZStack(alignment: .topLeading) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(lanes) { lane in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Palette.track).frame(height: 4).frame(maxHeight: .infinity)
                                    ForEach(lane.turns, id: \.start) { turn in
                                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                                            .fill(lane.color)
                                            .frame(width: max(2, width * (turn.end - turn.start) / duration), height: laneHeight - 4)
                                            .offset(x: width * turn.start / duration)
                                    }
                                }
                                .frame(height: laneHeight)
                            }
                            // Markers: decisions (diamonds) and slides (squares).
                            ZStack(alignment: .leading) {
                                ForEach(Array(decisionTimes.enumerated()), id: \.offset) { _, time in
                                    Rectangle().fill(Brand.success).frame(width: 7, height: 7).rotationEffect(.degrees(45))
                                        .offset(x: width * time / duration - 3.5)
                                }
                                ForEach(detail.slides) { slide in
                                    Rectangle().fill(Palette.secondaryText).frame(width: 6, height: 6)
                                        .offset(x: width * slide.shownAt / duration - 3)
                                }
                            }
                            .frame(height: 10)
                        }
                        // The playhead.
                        Rectangle()
                            .fill(Brand.blue)
                            .frame(width: 2)
                            .offset(x: min(width - 2, max(0, width * playhead / duration - 1)))
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let time = min(duration, max(0, value.location.x / max(1, width) * duration))
                                crossed(from: lastScrub, to: time)
                                lastScrub = time
                                scrub(time)
                            }
                            .onEnded { value in
                                lastScrub = nil
                                scrubEnded(min(duration, max(0, value.location.x / max(1, width) * duration)))
                            })
                }
                .frame(height: CGFloat(lanes.count) * (laneHeight + 6) + 10)
            }
            HStack {
                Text("0:00")
                Spacer()
                Text("\(Timestamp.text(playhead)) · now playing").foregroundStyle(Palette.text)
                Spacer()
                Text(Timestamp.text(duration))
            }
            .windowText(.meta)
            .monospacedDigit()
            .foregroundStyle(Palette.secondaryText)
            .padding(.leading, 78)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Who spoke, and when: \(lanes.map(\.name).joined(separator: ", "))")
        .accessibilityValue("At \(Timestamp.spoken(playhead)) of \(Timestamp.spoken(duration))")
        .accessibilityAdjustableAction { direction in
            let step = duration / 20
            let time = min(duration, max(0, playhead + (direction == .increment ? step : -step)))
            scrub(time)
            scrubEnded(time)
        }
    }

    /// A tick as the playhead crosses where a decision was made, while scrubbing.
    private func crossed(from old: TimeInterval?, to new: TimeInterval) {
        guard let old else { return }
        let (low, high) = (min(old, new), max(old, new))
        if decisionTimes.contains(where: { $0 > low && $0 <= high }) { Feedback.commit(.tick) }
    }
}

/// The lanes with their playhead (B5 review): only this follows the recording's time, so the page
/// around it isn't redrawn four times a second; the lanes and decisions are worked out once.
struct PlayingLanes: View {
    let detail: MeetingDetail
    let player: MeetingAudioPlayer?
    @Binding var cursor: TimeInterval
    /// Scrolls the transcript to a moment.
    var jump: (TimeInterval) -> Void
    @State private var lanes: [SpeakerLaneLayout.Lane] = []
    @State private var decisions: [TimeInterval] = []

    /// What the lanes are made from: who's who (renames, merges), who said each line, and the
    /// decisions (B6 review: counts alone missed a rename).
    static func key(_ detail: MeetingDetail) -> String {
        var hasher = Hasher()
        for person in detail.overview.participants {
            hasher.combine(person.id)
            hasher.combine(person.name)
        }
        for line in detail.transcript { hasher.combine(line.speakerID) }
        hasher.combine(detail.decisions)
        return "\(detail.id)-\(detail.transcript.count)-\(hasher.finalize())"
    }

    var body: some View {
        SpeakerLanes(
            detail: detail, lanes: lanes, decisionTimes: decisions, playhead: player?.currentTime ?? cursor,
            scrub: { time in
                if let player { player.seek(to: time) } else { cursor = time }
            },
            scrubEnded: jump)
            .task(id: Self.key(detail)) {
                lanes = SpeakerLaneLayout.lanes(detail)
                decisions = SpeakerLaneLayout.decisionTimes(detail)
            }
    }
}

/// How the lanes are worked out: a lane per speaker, the busiest first (at most five, the rest as
/// "Others"); each line runs until the next line starts (at most 30 s).
enum SpeakerLaneLayout {
    struct Turn: Hashable {
        var start: TimeInterval
        var end: TimeInterval
    }

    struct Lane: Identifiable {
        var id: String
        var name: String
        var color: Color
        var turns: [Turn]
        var talk: TimeInterval
    }

    static let maxLanes = 5

    static func lanes(_ detail: MeetingDetail) -> [Lane] {
        let lines = detail.transcript.sorted { $0.start < $1.start }
        var bySpeaker: [Participant.ID: [Turn]] = [:]
        for (index, line) in lines.enumerated() {
            let next = index + 1 < lines.count ? lines[index + 1].start : line.start + 6
            let end = min(next, line.start + 30)
            bySpeaker[line.speakerID, default: []].append(Turn(start: line.start, end: max(end, line.start + 1)))
        }
        var lanes = bySpeaker.map { id, turns in
            Lane(
                id: id, name: detail.participant(id)?.name ?? "Speaker",
                color: SpeakerPalette.color(for: id, in: detail.overview.participants), turns: turns,
                talk: turns.reduce(0) { $0 + $1.end - $1.start })
        }
        .sorted { ($0.talk, $1.name) > ($1.talk, $0.name) }
        if lanes.count > maxLanes {
            let rest = lanes[(maxLanes - 1)...]
            lanes = Array(lanes.prefix(maxLanes - 1)) + [
                Lane(id: "others", name: "Others", color: Palette.secondaryText, turns: rest.flatMap(\.turns), talk: rest.reduce(0) { $0 + $1.talk })
            ]
        }
        return lanes
    }

    /// Where each decision was said: the line sharing the most words with it (three at least).
    static func decisionTimes(_ detail: MeetingDetail) -> [TimeInterval] {
        func words(_ text: String) -> Set<String> {
            Set(text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count > 2 })
        }
        let lines = detail.transcript.map { ($0.start, words($0.text)) }
        return detail.decisions.compactMap { decision in
            let wanted = words(decision)
            let best = lines.map { (time: $0.0, shared: $0.1.intersection(wanted).count) }.max { $0.shared < $1.shared }
            guard let best, best.shared >= 3 else { return nil }
            return best.time
        }
    }
}

/// The Export menu's files (B5): the transcript as captions, and the meeting as a PDF.
extension MeetingExport {
    /// WebVTT captions, with each speaker named.
    static func vtt(_ detail: MeetingDetail) -> String {
        var out = "WEBVTT\n\n"
        for cue in cues(detail) {
            out += "\(stamp(cue.start, separator: ".")) --> \(stamp(cue.end, separator: "."))\n<v \(cue.speaker)>\(cue.text)\n\n"
        }
        return out
    }

    /// SubRip captions, numbered, "Name: text".
    static func srt(_ detail: MeetingDetail) -> String {
        var out = ""
        for (index, cue) in cues(detail).enumerated() {
            out += "\(index + 1)\n\(stamp(cue.start, separator: ",")) --> \(stamp(cue.end, separator: ","))\n\(cue.speaker): \(cue.text)\n\n"
        }
        return out
    }

    static func cues(_ detail: MeetingDetail) -> [(start: TimeInterval, end: TimeInterval, speaker: String, text: String)] {
        let lines = detail.transcript.sorted { $0.start < $1.start }
        return lines.enumerated().map { index, line in
            let next = index + 1 < lines.count ? lines[index + 1].start : line.start + 4
            let end = max(line.start + 0.5, min(next, line.start + 15))
            return (line.start, end, detail.participant(line.speakerID)?.name ?? "Speaker", line.text)
        }
    }

    /// "00:01:02.500" (VTT) or "00:01:02,500" (SRT).
    static func stamp(_ seconds: TimeInterval, separator: String) -> String {
        let millis = Int((max(0, seconds) * 1_000).rounded())
        return String(format: "%02d:%02d:%02d%@%03d", millis / 3_600_000, millis / 60_000 % 60, millis / 1_000 % 60, separator, millis % 1_000)
    }

    /// Asks where, then writes `text` there.
    @MainActor
    static func save(_ text: String, name: String, type: UTType) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = name
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Asks where, then copies the meeting's recording there.
    @MainActor
    static func saveAudio(_ detail: MeetingDetail) {
        guard let source = detail.recordingURL else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Audio]
        panel.nameFieldStringValue = "\(detail.overview.title).m4a"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.copyItem(at: source, to: url)
    }

    /// Asks where, then prints the notes and transcript to a PDF there, pages and all.
    @MainActor
    static func savePDF(_ detail: MeetingDetail) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = "\(detail.overview.title).pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let info = NSPrintInfo()
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.topMargin = 48
        info.bottomMargin = 48
        info.leftMargin = 54
        info.rightMargin = 54
        let width = info.paperSize.width - info.leftMargin - info.rightMargin
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        // Black text on white paper, even in Dark Mode (B5 review).
        view.appearance = NSAppearance(named: .aqua)
        view.drawsBackground = false
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        view.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textStorage?.setAttributedString(document(detail))
        // Sized to the laid-out text, so every page prints (B6 review: it stopped at 100 pt).
        if let layout = view.layoutManager, let container = view.textContainer {
            layout.ensureLayout(for: container)
            view.setFrameSize(NSSize(width: width, height: ceil(layout.usedRect(for: container).height) + 20))
        } else {
            view.sizeToFit()
        }
        let operation = NSPrintOperation(view: view, printInfo: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        operation.run()
    }

    /// The meeting as text for the PDF: the title, summary, decisions, to-dos and transcript.
    static func document(_ detail: MeetingDetail) -> NSAttributedString {
        let out = NSMutableAttributedString()
        func add(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .black, after: CGFloat = 6) {
            let style = NSMutableParagraphStyle()
            style.paragraphSpacing = after
            out.append(NSAttributedString(
                string: text + "\n", attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: style]))
        }
        add(detail.overview.title, size: 20, weight: .semibold, after: 2)
        add("\(detail.overview.start.formatted(date: .long, time: .shortened)) · \(detail.overview.appName)", size: 10, color: .darkGray, after: 14)
        if !detail.summary.isEmpty {
            add("Summary", size: 13, weight: .semibold)
            add(detail.summary, size: 11, after: 12)
        }
        if !detail.decisions.isEmpty {
            add("Decided", size: 13, weight: .semibold)
            for decision in detail.decisions { add("• \(decision)", size: 11, after: 3) }
            add("", size: 6)
        }
        if !detail.actionItems.isEmpty {
            add("To do", size: 13, weight: .semibold)
            for item in detail.actionItems { add("\(item.isDone ? "☑" : "☐") \(ActionItemsList.text(item))", size: 11, after: 3) }
            add("", size: 6)
        }
        if !detail.transcript.isEmpty {
            add("Transcript", size: 13, weight: .semibold)
            add(transcript(detail), size: 10, color: .darkGray)
        }
        return out
    }
}
