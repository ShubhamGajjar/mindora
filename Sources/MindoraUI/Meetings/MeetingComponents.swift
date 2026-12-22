import Foundation
import MindoraCore
import ImageIO
import SwiftUI

/// Speaker name colours: "You" in teal-green, everyone else in blue, amber, purple, pink, cyan and
/// olive, in the order they're listed. Light and dark values, stronger with Increase Contrast.
enum SpeakerPalette {
    static func color(for id: Participant.ID, in participants: [Participant]) -> Color {
        if participants.first(where: { $0.id == id })?.isMe == true { return Palette.speakerYou }
        let others = participants.filter { !$0.isMe }
        guard let index = others.firstIndex(where: { $0.id == id }) else { return Palette.text }
        return Palette.speakers[index % Palette.speakers.count]
    }
}

extension MeetingApp {
    var systemImage: String {
        switch self {
        case .teams: "person.3.fill"
        case .meet: "video.fill"
        case .zoom: "video.circle.fill"
        case .other: "phone.fill"
        }
    }
}

/// "02:30", and "2 minutes 30 seconds" for VoiceOver.
enum Timestamp {
    static func text(_ seconds: TimeInterval) -> String { MeetingClock.text(seconds) }

    static func spoken(_ seconds: TimeInterval) -> String {
        Duration.seconds(MeetingClock.wholeSeconds(seconds)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }
}

/// How meetings read in headers and rows: "Teams · Today, 14:00 · 42 min · 4 people". Times are
/// the wall clock, in the reader's own 12- or 24-hour style.
enum MeetingFormat {
    /// "14:00" (or "2:00 PM"), for a moment in a meeting that started at `start`.
    static func clock(_ start: Date, plus seconds: TimeInterval = 0) -> Text {
        Text(start.addingTimeInterval(seconds), format: .dateTime.hour().minute())
    }

    /// The same moment, for VoiceOver.
    static func spokenClock(_ start: Date, plus seconds: TimeInterval = 0) -> String {
        start.addingTimeInterval(seconds).formatted(date: .omitted, time: .shortened)
    }

    /// "Today", "Yesterday", or "Tue 16 Dec".
    static func day(_ date: Date, calendar: Calendar = .current) -> Text {
        if calendar.isDateInToday(date) { return Text("Today") }
        if calendar.isDateInYesterday(date) { return Text("Yesterday") }
        let sameYear = calendar.isDate(date, equalTo: .now, toGranularity: .year)
        return sameYear
            ? Text(date, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated))
            : Text(date, format: .dateTime.day().month(.abbreviated).year())
    }

    /// "42 min", "1 hr, 5 min".
    static func duration(_ seconds: TimeInterval) -> Text {
        let minutes = max(1, Int((Double(MeetingClock.wholeSeconds(seconds)) / 60).rounded()))
        return Text(Duration.seconds(minutes * 60), format: .units(allowed: [.hours, .minutes], width: .abbreviated))
    }

    static func people(_ count: Int) -> String {
        count == 1 ? "1 person" : "\(count) people"
    }

    /// "Teams · Today, 14:00 · 42 min · 4 people", plus where an imported meeting came from.
    static func subtitle(_ overview: MeetingOverview) -> Text {
        var parts = [Text(overview.appName), Text("\(day(overview.start)), \(clock(overview.start))"), duration(overview.duration)]
        if !overview.participants.isEmpty { parts.append(Text(people(overview.participants.count))) }
        if let source = overview.sourceDescription { parts.append(Text(source)) }
        return parts.dropFirst().reduce(parts[0]) { Text("\($0) · \($1)") }
    }
}

/// The languages a transcript is in, for the chip beside its heading: "English · Hinglish".
/// Read from the text itself: Devanagari or Gujarati letters, or common Hindi words written in
/// Latin letters (Hinglish), or English.
enum TranscriptLanguages {
    /// Each line's language, by id with the text it was read from (Q3): the live view asked on every
    /// caption, and every line's words were split again each time.
    private static var known: [String: (text: String, language: String?)] = [:]

    static func label(_ lines: [TranscriptLine]) -> String? {
        var found: Set<String> = []
        if known.count > 20_000 { known.removeAll() }
        for line in lines {
            let language: String?
            if let cached = known[line.id], cached.text == line.text {
                language = cached.language
            } else {
                language = Self.language(of: line.text)
                known[line.id] = (line.text, language)
            }
            if let language { found.insert(language) }
        }
        let order = ["English", "Hinglish", "Hindi", "Gujarati"]
        let names = order.filter(found.contains)
        return names.isEmpty ? nil : names.joined(separator: " · ")
    }

    static func language(of text: String) -> String? {
        let scalars = text.unicodeScalars
        if scalars.contains(where: { (0x0900...0x097F).contains($0.value) }) { return "Hindi" }
        if scalars.contains(where: { (0x0A80...0x0AFF).contains($0.value) }) { return "Gujarati" }
        let words = text.lowercased().split { !$0.isLetter }.map(String.init)
        guard !words.isEmpty else { return nil }
        let strong = words.filter(hinglishWords.contains).count
        let weak = words.filter(hinglishParticles.contains).count
        return strong >= 1 || weak >= 2 ? "Hinglish" : "English"
    }

    /// Hindi words that are rarely English words.
    static let hinglishWords: Set<String> = [
        "hai", "hain", "nahi", "nahin", "kya", "karte", "karo", "karna", "karenge", "kar", "chahiye", "lagta", "thoda",
        "bas", "accha", "acha", "theek", "thik", "dunga", "denge", "haan", "yaar", "kuch", "abhi", "toh", "aur", "lekin",
        "matlab", "sahi", "bhi", "hum", "aap", "tum", "mujhe", "humein", "kal", "aaj", "itna", "itni", "wala", "wali",
    ]
    /// Short Hindi words that are also English words or names; two of them count.
    static let hinglishParticles: Set<String> = ["ko", "pe", "se", "ka", "ki", "ke", "mein", "par", "na", "ho"]
}

/// One transcript line: the time in a column of its own, then the speaker's name in their colour
/// over the text, which wraps (Hindi and English alike) and can be selected.
struct TranscriptLineRow: View {
    let line: TranscriptLine
    let speaker: Participant?
    let color: Color
    /// When the meeting started, for wall-clock times; nil shows the time into the meeting.
    var startDate: Date?
    var isHighlighted = false
    /// Plays the recording from this line; nil when there's no recording.
    var onPlay: (() -> Void)?
    @ScaledMetric(relativeTo: .callout) private var timeWidth: CGFloat = 54
    @State private var hoveringTime = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Group {
                if let onPlay {
                    Button(action: onPlay) {
                        time.underline(hoveringTime)
                    }
                    .buttonStyle(.plain)
                    .onHover { hoveringTime = $0 }
                    .help("Play from here")
                    .accessibilityLabel("Play from \(spokenTime)")
                } else {
                    time
                }
            }
                .windowText(.meta)
                .monospacedDigit()
                .foregroundStyle(hoveringTime ? Brand.blue : Palette.secondaryText)
                .frame(width: timeWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(speaker?.name ?? "Unknown speaker")
                    .windowText(.label)
                    .foregroundStyle(color)
                Text(line.text)
                    .windowText(.body)
                    .foregroundStyle(Palette.text)
                    .lineSpacing(bodyLineSpacing)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // The highlight reaches past the text without moving it.
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isHighlighted ? Brand.blue.opacity(0.12) : .clear))
        .padding(.vertical, -6)
        .padding(.horizontal, -10)
        .accessibilityElement(children: onPlay == nil ? .ignore : .contain)
        .accessibilityLabel("\(speaker?.name ?? "Unknown speaker"), at \(spokenTime)")
        .accessibilityValue(line.text)
    }

    private var time: Text {
        startDate.map { MeetingFormat.clock($0, plus: line.start) } ?? Text(Timestamp.text(line.start))
    }

    private var spokenTime: String {
        startDate.map { MeetingFormat.spokenClock($0, plus: line.start) } ?? Timestamp.spoken(line.start)
    }
}

/// A captured slide inside the transcript, at the moment it was shown, lined up with the text.
struct InlineSlideCard: View {
    let slide: CapturedSlide
    var startDate: Date?
    @ScaledMetric(relativeTo: .callout) private var timeWidth: CGFloat = 54
    @ScaledMetric(relativeTo: .body) private var thumbnailWidth: CGFloat = 110

    var body: some View {
        HStack(alignment: .center, spacing: 12.5) {
            SlideThumbnail(slide: slide)
                .frame(width: thumbnailWidth)
            VStack(alignment: .leading, spacing: 5) {
                Text("Slide captured · \(time)")
                    .windowText(.meta)
                    .foregroundStyle(Palette.secondaryText)
                Text(slide.caption.isEmpty ? slide.title : slide.caption)
                    .windowText(.body)
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10.5)
        .windowCard(cornerRadius: 12)
        .padding(.leading, timeWidth)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Slide \(slide.number), shown at \(spokenTime): \(slide.title)")
        .accessibilityValue(slide.caption)
    }

    private var time: Text {
        startDate.map { MeetingFormat.clock($0, plus: slide.shownAt) } ?? Text(Timestamp.text(slide.shownAt))
    }

    private var spokenTime: String {
        startDate.map { MeetingFormat.spokenClock($0, plus: slide.shownAt) } ?? Timestamp.spoken(slide.shownAt)
    }
}

/// A slide's picture: the captured image, or (sample data, or while it loads) a drawn page: a
/// coloured title bar over grey lines.
struct SlideThumbnail: View {
    let slide: CapturedSlide
    var isSelected = false
    /// Width over height: 16:9 inline; the side panel's grid uses wider cells.
    var aspectRatio: CGFloat = 16 / 9
    var cornerRadius: CGFloat = 6
    @State private var image: NSImage?

    var body: some View {
        Color.clear
            .aspectRatio(aspectRatio, contentMode: .fit)
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    DrawnSlide(slide: slide)
                }
            }
            .task(id: slide.imageURL) {
                guard let url = slide.imageURL else { return }
                image = await SlideThumbnails.shared.image(at: url)
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(isSelected ? Brand.blue : Palette.slideBorder, lineWidth: isSelected ? 2 : 1))
            .accessibilityHidden(true)
    }
}

/// A slide drawn as a light page: an accent bar (blue, red, teal or amber by slide number) and
/// three grey lines. Slides are light pages whatever the app's appearance, as shared decks are.
private struct DrawnSlide: View {
    let slide: CapturedSlide

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let inset = max(8, width * 0.075)
            VStack(alignment: .leading, spacing: 0) {
                Capsule()
                    .fill(Palette.slideAccents[(max(1, slide.number) - 1) % Palette.slideAccents.count])
                    .frame(width: width * 0.39, height: 5.5)
                    .padding(.bottom, 3)
                // Widths, heights and the space under each grey line.
                ForEach(Array([(0.855, 3.5, 3.0), (0.625, 3.5, 4.5), (0.49, 2.0, 0)].enumerated()), id: \.offset) { _, line in
                    Capsule()
                        .fill(Palette.slideLine)
                        .frame(width: width * line.0, height: line.1)
                        .padding(.bottom, line.2)
                }
            }
            .padding(.top, 6.5 + width * 0.012)
            .padding(.leading, inset)
            .frame(width: width, height: proxy.size.height, alignment: .topLeading)
        }
        .background(Color.white)
    }
}

/// Participants as a short list: "Priya Sharma, Arjun Mehta and You".
enum ParticipantList {
    static func text(_ participants: [Participant]) -> String {
        participants.map(\.name).formatted(.list(type: .and))
    }
}

// MARK: - Previews

private struct ComponentsPreview: View {
    let detail = SampleMeetings.weeklySync()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(detail.transcript.prefix(4)) { line in
                    TranscriptLineRow(
                        line: line, speaker: detail.participant(line.speakerID),
                        color: SpeakerPalette.color(for: line.speakerID, in: detail.overview.participants),
                        isHighlighted: line.id == "ws-2")
                }
                InlineSlideCard(slide: detail.slides[0])
                ForEach(detail.transcript.filter { $0.text.contains("PR") || $0.text.contains("Thursday pe") }) { line in
                    TranscriptLineRow(
                        line: line, speaker: detail.participant(line.speakerID),
                        color: SpeakerPalette.color(for: line.speakerID, in: detail.overview.participants))
                }
                HStack {
                    ForEach(detail.slides) { SlideThumbnail(slide: $0, isSelected: $0.number == 2).frame(width: 120) }
                }
            }
            .padding()
        }
        .frame(width: 560, height: 640)
        .background(Palette.surface)
    }
}

#Preview("Transcript components") {
    ComponentsPreview()
}

#Preview("Transcript components, dark") {
    ComponentsPreview().preferredColorScheme(.dark)
}

#Preview("Transcript components, large text") {
    ComponentsPreview().dynamicTypeSize(.accessibility2)
}

/// Slide pictures decoded at thumbnail size, once, and kept in a bounded cache (Q3): `AsyncImage`
/// decoded each full capture (1920 px wide, about 8 MB in memory) for a 110–300 pt tile, every
/// time a tile appeared.
@MainActor
final class SlideThumbnails {
    static let shared = SlideThumbnails()
    /// Twice the widest tile, for Retina screens.
    static let maxPixels = 640
    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.countLimit = 300
    }

    func image(at url: URL) async -> NSImage? {
        if let cached = cache.object(forKey: url.path as NSString) { return cached }
        let maxPixels = Self.maxPixels
        guard let decoded = await Task.detached(priority: .utility, operation: { Self.decode(url, maxPixels: maxPixels) }).value else {
            return nil
        }
        let image = NSImage(cgImage: decoded, size: .zero)
        cache.setObject(image, forKey: url.path as NSString)
        return image
    }

    nonisolated private static func decode(_ url: URL, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
