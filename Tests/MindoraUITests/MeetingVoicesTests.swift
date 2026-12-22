import Foundation
import MindoraCore
import Testing

@testable import MindoraUI

// UI3: renaming and merging voices where they show, invitees offered first, and the Export menu.

@MainActor
@Suite struct MeetingVoicesTests {
    func firstMeeting() async throws -> (MeetingDetailModel, SampleMeetingStore) {
        let store = SampleMeetingStore(clock: { Date(timeIntervalSince1970: 1_800_000_000) })
        let id = try #require(try await store.meetings(matching: MeetingQuery()).first { $0.participants.contains { $0.id == "priya" } }?.id)
        let model = MeetingDetailModel(id: id, store: store)
        await model.load()
        await model.loadVoices()
        return (model, store)
    }

    @Test func voicesAreListedWithTheirLines() async throws {
        let (model, _) = try await firstMeeting()
        #expect(model.voices.map(\.name).sorted() == ["Arjun Mehta", "Priya Sharma"])
        #expect(model.voices.allSatisfy { $0.lines > 0 && $0.sourceText == "from the call window" })
        #expect(model.suggestedNames.isEmpty)  // Both invitees already name a voice.
    }

    @Test func renamingFollowsEveryLine() async throws {
        let (model, _) = try await firstMeeting()
        let priya = try #require(model.voices.first { $0.label == "priya" })
        await model.rename(priya, to: "  Priya S.  ")
        #expect(model.voices.first { $0.label == "priya" }?.name == "Priya S.")
        #expect(model.detail?.participant("priya")?.name == "Priya S.")
        // Blank or unchanged: nothing happens.
        await model.rename(try #require(model.voices.first { $0.label == "priya" }), to: " ")
        #expect(model.voices.first { $0.label == "priya" }?.name == "Priya S.")
        #expect(model.voiceError == nil)
    }

    @Test func mergingJoinsTheLines() async throws {
        let (model, _) = try await firstMeeting()
        let arjun = try #require(model.voices.first { $0.label == "arjun" })
        let priya = try #require(model.voices.first { $0.label == "priya" })
        let before = arjun.lines + priya.lines
        await model.merge(arjun, into: priya)
        #expect(model.voices.map(\.label) == ["priya"])
        #expect(model.voices.first?.lines == before)
        #expect(model.detail?.transcript.allSatisfy { $0.speakerID != "arjun" } == true)
    }

    @Test func exportTexts() async throws {
        let (model, _) = try await firstMeeting()
        let detail = try #require(model.detail)
        let summary = MeetingExport.summary(detail)
        #expect(summary.hasPrefix(detail.overview.title))
        if !detail.actionItems.isEmpty { #expect(summary.contains("Action items\n- [")) }
        let transcript = MeetingExport.transcript(detail)
        #expect(transcript.hasPrefix("[00:"))
        #expect(transcript.contains("Priya Sharma: "))
        #expect(MeetingExport.link(detail) == "mindora://meeting/\(detail.id)")
        #expect(MeetingLink(URL(string: MeetingExport.link(detail))!)?.meetingID == detail.id)
    }
}

// UI3: the live screen's notes and capture banner.
@MainActor
@Suite struct LiveMeetingExtrasTests {
    @Test func notesAreKeptWhileRecording() async throws {
        let store = SampleMeetingStore(recording: true, lineInterval: .seconds(60))
        let model = MeetingLibraryModel(store: store)
        await model.addLiveNote("  Release notes: me  ")
        await model.addLiveNote("   ")
        #expect(model.liveNotes == ["Release notes: me"])
        #expect(model.noteError == nil)
        let idle = MeetingLibraryModel(store: SampleMeetingStore())
        await idle.addLiveNote("nothing records")
        #expect(idle.liveNotes.isEmpty && idle.noteError != nil)
    }

    @Test func theBannerSaysWhatStillWorksAndHowToFixIt() {
        let silent = CaptureProblem.callSilent
        #expect(silent.bannerTitle.hasPrefix("The call is silent"))
        #expect(silent.stillWorks == "Your microphone is still recording.")
        #expect(silent.fix.title == "Open Privacy Settings" && silent.fix.url == PermissionKind.systemAudio.settingsURL)
        #expect(CaptureProblem.microphoneLost(reason: "unplugged").fix.title == "Open Sound Settings")
        #expect(CaptureProblem.notSaving(track: .me, reason: "disk full").stillWorks == "The live transcript carries on.")
    }
}

// UI3: the library grouped by day.
@MainActor
@Suite struct MeetingDayGroupsTests {
    func meeting(_ id: String, _ start: Date) -> MeetingOverview {
        MeetingOverview(id: id, title: id, start: start, app: .teams, duration: 60, participants: [], slideCount: 0)
    }

    @Test func groupedByDayWhenSortedByDate() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-18T15:00:00Z"))  // A Friday.
        let day: TimeInterval = 86_400
        let meetings = [
            meeting("a", now.addingTimeInterval(-3_600)), meeting("b", now.addingTimeInterval(-7_200)),
            meeting("c", now.addingTimeInterval(-day)), meeting("d", now.addingTimeInterval(-4 * day)),
            meeting("e", now.addingTimeInterval(-30 * day)),
        ]
        let groups = MeetingDayGroups.groups(meetings, sort: .newest, now: now, calendar: calendar)
        #expect(groups.map(\.title) == ["TODAY", "YESTERDAY", "MONDAY", MeetingDayGroups.title(for: calendar.startOfDay(for: now.addingTimeInterval(-30 * day)), now: now, calendar: calendar)])
        #expect(groups.first?.meetings.map(\.id) == ["a", "b"])
        // Other orders: one list, no headings.
        let byTitle = MeetingDayGroups.groups(meetings, sort: .title, now: now, calendar: calendar)
        #expect(byTitle.count == 1 && byTitle[0].title == nil && byTitle[0].meetings.count == 5)
        #expect(MeetingDayGroups.groups([], sort: .title).isEmpty)
    }
}
