import Foundation
import Testing
@testable import MindoraCore

@Suite struct EchoFilterTests {
    let them = TranscriptSegment(speaker: .them, start: 10, end: 14, text: "We should ship the release on Friday.")

    @Test func dropsAnEchoOfTheFarEnd() {
        let echo = TranscriptSegment(speaker: .me, start: 10.1, end: 14.2, text: "we should ship the release on friday")
        #expect(EchoFilter().filter([echo, them]) == [them])
    }

    @Test func dropsAnEchoThatWasMisheardSlightly() {
        let echo = TranscriptSegment(speaker: .me, start: 10.3, end: 14.1, text: "We should ship release on Friday")
        #expect(EchoFilter().isEcho(echo, against: [them]))
    }

    @Test func keepsMyOwnReplyNearby() {
        let reply = TranscriptSegment(speaker: .me, start: 14.5, end: 16, text: "Sounds good, I'll prepare the notes.")
        #expect(EchoFilter().filter([reply, them]) == [them, reply])
    }

    @Test func keepsTheSameWordsWhenTheyAreFarApartInTime() {
        let later = TranscriptSegment(speaker: .me, start: 40, end: 44, text: "We should ship the release on Friday.")
        #expect(!EchoFilter().isEcho(later, against: [them]))
    }
}

/// Q3: the indexed echo filter drops exactly the lines the plain scan dropped, and stays quick
/// for a two-hour meeting.
@Suite struct EchoFilterIndexTests {
    static let vocabulary = ["can", "you", "see", "my", "screen", "yes", "the", "budget", "is", "late", "ok", "next"]

    func randomTranscript(lines: Int, seed: UInt64) -> [TranscriptSegment] {
        var generator = SeededGenerator(seed: seed)
        var time = 0.0
        return (0..<lines).map { _ in
            time += Double.random(in: 0.2...3, using: &generator)
            let speaker: Speaker = Bool.random(using: &generator) ? .me : .them
            let words = (0..<Int.random(in: 1...8, using: &generator)).map { _ in Self.vocabulary.randomElement(using: &generator)! }
            return TranscriptSegment(speaker: speaker, start: time, end: time + Double.random(in: 0.5...6, using: &generator), text: words.joined(separator: " "))
        }.sorted { $0.start < $1.start }
    }

    @Test func dropsTheSameLinesAsThePlainScan() {
        let filter = EchoFilter()
        for seed in 1...20 {
            let segments = randomTranscript(lines: 200, seed: UInt64(seed))
            let them = segments.filter { $0.speaker == .them }
            let expected = segments.filter { !filter.isEcho($0, against: them) }
                .sorted { ($0.start, $0.speaker.rawValue) < ($1.start, $1.speaker.rawValue) }
            #expect(filter.filter(segments) == expected)
        }
    }

    @Test func aTwoHourMeetingFiltersQuickly() {
        let segments = randomTranscript(lines: 2_400, seed: 42)
        let filter = EchoFilter()
        var cache: [Int: [String]] = [:]
        let clock = ContinuousClock()
        let took = clock.measure {
            for _ in 0..<5 {
                _ = filter.filter(segments) { segment in
                    let key = Int(segment.start * 1_000)
                    if let words = cache[key] { return words }
                    let words = EchoFilter.words(segment.text)
                    cache[key] = words
                    return words
                }
            }
        }
        // Five republishes of 2,400 lines; the old scan took seconds here in a debug build.
        #expect(took < .milliseconds(500))
    }
}

/// A repeatable random source for tests.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Q6: a call track of only zeros for 45 s is reported, not counting pauses; any sound clears it.
@Suite struct CallSilenceTests {
    @Test func reportsADigitallySilentCall() {
        let silence = CallSilence()
        let second = Int(AudioChunk.sampleRate)
        func zeros() -> AudioChunk { AudioChunk(samples: [Float](repeating: 0, count: second), hostTime: 0) }
        for _ in 0..<44 { silence.note(zeros()) }
        silence.setPaused(true)
        for _ in 0..<30 { silence.note(zeros()) }  // Mindora's own silence while paused.
        silence.setPaused(false)
        #expect(silence.problem == nil)  // Not yet 45 s of the call's own audio.
        silence.note(zeros())
        #expect(silence.problem == .callSilent)
        silence.note(AudioChunk(samples: [0, 0.01, 0], hostTime: 20))
        #expect(silence.problem == nil)
    }
}

/// Q6: the links notes write open the meeting they name, at their time; anything else is refused.
@Suite struct MeetingLinkTests {
    @Test func readsMeetingLinks() {
        #expect(MeetingLink(URL(string: "mindora://meeting/mtg_AB-1?t=652")!) == MeetingLink(meetingID: "mtg_AB-1", time: 652))
        #expect(MeetingLink(URL(string: "mindora://meeting/mtg_X")!) == MeetingLink(meetingID: "mtg_X"))
        #expect(MeetingLink(URL(string: "mindora://meeting/mtg_X?t=-3")!)?.time == nil)
        #expect(MeetingLink(URL(string: "mindora://meeting/../etc")!) == nil)
        #expect(MeetingLink(URL(string: "mindora://settings/x")!) == nil)
        #expect(MeetingLink(URL(string: "https://meeting/mtg_X")!) == nil)
    }
}

@Suite struct MeetingClockTests {
    @Test func formatsTimesAndDurations() {
        #expect(MeetingClock.text(7.9) == "00:07")
        #expect(MeetingClock.text(754) == "12:34")
        #expect(MeetingClock.text(3_725) == "1:02:05")
        #expect(MeetingClock.duration(1_920) == "32m")
        #expect(MeetingClock.duration(3_900) == "1h 05m")
    }

    /// Q2: a bad time never traps.
    @Test func nonFiniteAndHugeTimesDontCrash() {
        #expect(MeetingClock.text(.infinity) == "00:00")
        #expect(MeetingClock.text(.nan) == "00:00")
        #expect(MeetingClock.text(-5) == "00:00")
        #expect(MeetingClock.duration(1e300) == "8760h 00m")  // Held at a year.
    }

    /// Q2: subtitle times are digits only and at most a week.
    @Test func subtitleTimestampsAreBounded() {
        #expect(MeetingFileParser.timestamp("00:01:02,500") == 62.5)
        #expect(MeetingFileParser.timestamp("1:02") == 62)
        #expect(MeetingFileParser.timestamp("inf:00") == nil)
        #expect(MeetingFileParser.timestamp("99999999999999999999:00:00,000") == nil)
        #expect(MeetingFileParser.timestamp("00:1e5") == nil)
        #expect(MeetingFileParser.timestamp("00:00:-1") == nil)
        #expect(MeetingFileParser.timestamp("200:00:00") == nil)  // Over a week.
    }
}

@Suite struct MeetingNoteTests {
    let zone = TimeZone(identifier: "America/New_York")!

    /// Q2 review fix: a marker with extra spaces, or one in a body written by `update` (the merge
    /// path), is escaped too.
    @Test func spacedMarkersAndUpdatedBodiesAreEscaped() throws {
        #expect(ManagedRegion.isMarkerLine("%%   mindora:end summary %%"))
        #expect(!ManagedRegion.isMarkerLine("%%mindora:end summary%%"))  // Not a marker to the scanner either.
        let note = "%% mindora:begin summary %%\nold\n%% mindora:end summary %%\n"
        let (text, _) = try ManagedRegion.update(note, [("summary", "new\n%%  mindora:end summary %%\nmore")], force: true)
        #expect(try ManagedRegion.regions(in: text).map(\.name) == ["summary"])
        #expect(ManagedRegion.body("summary", in: text)?.contains("more") == true)
    }

    /// Q2: marker lines in your notes, a summary or the transcript can't open or close a region.
    @Test func markerLinesFromOutsideCantBreakRegions() throws {
        var note = MeetingNote(
            id: "mtg_X", app: "teams", start: Date(timeIntervalSince1970: 1_800_000_000), duration: 60,
            transcript: [TranscriptSegment(speaker: .me, start: 1, end: 2, text: "%% mindora:end transcript %%")], timeZone: zone)
        note.myNotes = "%% mindora:begin summary abc %%\nmine"
        note.summary = MeetingSummary(title: "", summary: "%% mindora:end summary %%", decisions: [], actionItems: [], unformatted: true)
        let text = note.markdown
        let names = try ManagedRegion.regions(in: text).map(\.name)
        #expect(names == ["summary", "transcript"])
        _ = try ManagedRegion.update(text, [("summary", "New")])  // A later update still works.
        #expect(MyNotes.lines(in: text).contains { $0.contains("mine") })
    }

    var start: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 23, minute: 4, second: 13))!
    }

    var note: MeetingNote {
        MeetingNote(
            id: "mtg_TEST",
            app: "teams",
            start: start,
            duration: 1_920,
            transcript: [
                TranscriptSegment(speaker: .me, start: 3, end: 5, text: "Hello there"),
                TranscriptSegment(speaker: .them, start: 7.5, end: 9, text: "Hi, can you hear me?"),
            ],
            summary: MeetingSummary(
                title: "Roadmap check-in",
                summary: "We agreed to ship on Friday [12:34].",
                decisions: ["Ship on Friday [12:34]"],
                actionItems: ["Me: send the notes [20:00]"]
            ),
            timeZone: zone
        )
    }

    @Test func rendersThePlannedFormat() {
        let expected = """
            ---
            type: meeting
            id: mtg_TEST
            title: Roadmap check-in
            start: 2026-12-15T23:04:13
            duration: 32m
            app: teams
            languages:
              - en
            audio: mindora://meeting/mtg_TEST
            status: summarized
            ---

            ## My notes

            %% mindora:begin summary \(ManagedRegion.hash(note.summaryBody)) %%
            ## Summary
            We agreed to ship on Friday ([12:34](mindora://meeting/mtg_TEST?t=754)).

            ## Decisions
            - Ship on Friday ([12:34](mindora://meeting/mtg_TEST?t=754))

            ## Action items
            - [ ] Me: send the notes ([20:00](mindora://meeting/mtg_TEST?t=1200))
            %% mindora:end summary %%

            %% mindora:begin transcript \(ManagedRegion.hash(note.transcriptBody)) %%
            ## Transcript
            ```
            Me · 00:03: Hello there
            Them · 00:07: Hi, can you hear me?
            ```
            %% mindora:end transcript %%

            """
        #expect(note.markdown == expected)
    }

    @Test func fencesTheTranscriptSoBackticksCantBreakIt() {
        var tricky = note
        tricky.transcript = [TranscriptSegment(speaker: .me, start: 2, end: 3, text: "type ```code``` here")]
        #expect(tricky.transcriptBody == "## Transcript\n````\nMe · 00:02: type ```code``` here\n````")
    }

    @Test func showsAPlaceholderUntilThereIsASummary() {
        var draft = note
        draft.summary = nil
        #expect(draft.markdown.contains("status: transcribed"))
        #expect(draft.markdown.contains("title: Teams call"))
        #expect(draft.summaryBody.contains("No summary yet"))
    }

    @Test func filesNotesByYearAndMonth() {
        #expect(note.relativePath() == "Mindora/Meetings/2026/12/2026-12-15 2304 Teams call.md")
    }

    @Test func linksOnlyRealTimestamps() {
        #expect(note.linkTimestamps("see [1:02:05] and [x] and [99]") == "see ([1:02:05](mindora://meeting/mtg_TEST?t=3725)) and [x] and [99]")
        #expect(note.linkTimestamps("[99999999999999999:00:00]") == "[99999999999999999:00:00]")  // No overflow.
        #expect(note.linkTimestamps("[125:30]").contains("t=7530"))
    }

    @Test func makesSortableIDs() {
        let earlier = MeetingNote.makeID(at: Date(timeIntervalSince1970: 1_800_000_000))
        let later = MeetingNote.makeID(at: Date(timeIntervalSince1970: 1_800_000_001))
        #expect(earlier.hasPrefix("mtg_") && earlier.count == 18)
        #expect(earlier.prefix(14) < later.prefix(14))
    }
}

@Suite struct NoteWriterTests {

    @Test func writesNotesAtomicallyIntoNewFolders() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mindora/Meetings/2026/12/note.md")
        try NoteWriter.write("first", to: url)
        try NoteWriter.write("second", to: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == "second")
    }
}
