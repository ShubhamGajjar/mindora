import Foundation
import MindoraCore
import SwiftUI
import Testing
@testable import MindoraUI

/// B1: the mark's eight states, B's rhythm, haptics and earcons.
@MainActor
struct DesignBSystemTests {
    private func look(_ state: MindoraMarkState, _ time: Double, level: Double = 0, still: Bool = false, previous: MindoraMarkState? = nil, runs: Int = 3)
        -> MarkLook
    {
        MarkLook(state: state, time: time, level: level, reduceMotion: still, previous: previous, runs: runs)
    }

    @Test func idleNeverBreathes() {
        let rest = look(.idle, 0)
        for time in [0.7, 2.3, 4.5, 9.0, .infinity] {
            #expect(look(.idle, time) == rest, "idle moved at \(time) s")
        }
        #expect(rest.echoColor == .brand && rest.outer == .init() && rest.inner == .init())
    }

    @Test func thinkingRestsAfterThreeRuns() {
        #expect(look(.thinking, 0.5).highlight != MarkLook.lightRest)
        #expect(look(.thinking, 0.5).echoColor == .gray)
        #expect(look(.thinking, 4.1).highlight != MarkLook.lightRest, "still on its third run")
        #expect(look(.thinking, 4.3).highlight == MarkLook.lightRest, "rests after 3 × 1.4 s")
        #expect(look(.thinking, 1.5, runs: 1).highlight == MarkLook.lightRest, "a new step runs it once")
        #expect(look(.thinking, 0.5, still: true).highlight == MarkLook.lightRest)
        #expect(MarkLook.settlesAfter(.thinking, previous: nil, runs: 3) == 3 * 1.4)
    }

    @Test func recordingKeepsTheMarkStillWithAPulsingDot() {
        let start = look(.recording, 0)
        #expect(start.echoColor == .brand && start.outer == .init() && start.inner == .init())
        #expect(start.dot?.scale == 0, "the dot buds from nothing")
        #expect(look(.recording, 0.24).dot?.scale == 1, "settled after 240 ms")
        #expect(abs((look(.recording, 1).dot?.opacity ?? 0) - 0.4) < 0.001, "dimmest halfway through its 2 s pulse")
        #expect(abs((look(.recording, 2).dot?.opacity ?? 0) - 1) < 0.001)
        #expect(look(.recording, 1, still: true).dot == MarkLook.Dot(), "steady when saving power")
        #expect(MarkLook.settlesAfter(.recording, previous: nil, runs: 3) == nil)
    }

    @Test func theDotShrinksBackWhenRecordingStops() {
        let shrinking = look(.thinking, 0.1, previous: .recording).dot?.scale ?? 0
        #expect(shrinking > 0 && shrinking < 1)
        #expect(look(.idle, 0.3, previous: .recording).dot == nil)
        #expect(look(.idle, 0.1, still: true, previous: .recording).dot == nil, "no shrink without motion")
        #expect(MarkLook.settlesAfter(.idle, previous: .recording, runs: 3) == Beat.panel)
    }

    @Test func doneDrawsOnOnceThenIsIdle() {
        let drawing = look(.success, 0.2)
        #expect(drawing.echoColor == .success)
        #expect((drawing.drawn ?? 0) > 0 && (drawing.drawn ?? 1) < 1)
        #expect(look(.success, 0.3).inner.opacity == 0, "the echoes fill in at the end")
        #expect(look(.success, 0.6) == look(.idle, 0), "then idle")
        #expect(MarkLook.settlesAfter(.success, previous: nil, runs: 3) == 0.55)
    }

    @Test func aProblemShakesTwiceThenTheAmberFades() {
        let shaking = look(.error, 0.05)
        #expect(shaking.shake != 0 && shaking.amber == 1 && shaking.echoColor == .attention)
        let fading = look(.error, 0.28 + 0.6)
        #expect(fading.shake == 0 && fading.amber > 0 && fading.amber < 1)
        #expect(look(.error, 1.5) == look(.idle, 0), "back to idle by 1.48 s")
        let still = look(.error, 0.05, still: true)
        #expect(still.shake == 0 && still.amber == 1, "amber without the shake")
        #expect(MarkLook.settlesAfter(.error, previous: nil, runs: 3) == 1.48)
    }

    @Test func speakingFollowsTheVoice() {
        let soft = look(.speaking, 0.5, level: 0.2)
        let loud = look(.speaking, 0.5, level: 0.9)
        #expect((loud.ripple?.scale ?? 0) > (soft.ripple?.scale ?? 0))
        #expect(look(.speaking, 0.5, still: true).ripple == nil)
    }

    @Test func theRhythmIsThreeDurationsAndThreeSprings() {
        #expect(Beat.micro == 0.12 && Beat.panel == 0.24 && Beat.spatial == 0.4)
        #expect(MotionTier.full.snap == Springs.snap)
        #expect(MotionTier.full.glide == Springs.glide)
        #expect(MotionTier.full.jello == Springs.jello)
        #expect(MotionTier.full.morph == Springs.glide, "the notch opens on the glide spring")
        #expect(MotionTier.balanced.morph == .easeOut(duration: 0.24))
        #expect(MotionTier.efficient.morph == .easeOut(duration: 0.12))
        #expect(MotionTier.reduced.morph == nil)
    }

    @Test func earconsAreQuietAndShort() {
        for sound in Earcons.Sound.allCases {
            let samples = Earcons.samples(sound)
            let peak = samples.map { abs($0) }.max() ?? 0
            #expect(abs(peak - 0.125) < 0.001, "\(sound) peaks at -18 dBFS")
            #expect(Double(samples.count) / Earcons.sampleRate < 0.5, "\(sound) is short")
            let wav = Earcons.wav(samples)
            #expect(wav.prefix(4) == Data("RIFF".utf8))
            #expect(wav.count == 44 + samples.count * 2)
        }
        let start = Earcons.notes(.recordStart), stop = Earcons.notes(.recordStop)
        #expect(start.last!.frequency > start.first!.frequency, "start rises")
        #expect(stop.last!.frequency < stop.first!.frequency, "stop falls")
    }

    @Test func soundsAreOffByDefault() throws {
        #expect(MindoraConfig().shell.sounds == false)
        let decoded = try JSONDecoder().decode(MindoraConfig.Shell.self, from: Data(#"{"sounds": "loud"}"#.utf8))
        #expect(decoded.sounds == false, "a bad value is the default")
        let on = try JSONDecoder().decode(MindoraConfig.Shell.self, from: Data(#"{"sounds": true}"#.utf8))
        #expect(on.sounds)
        #expect(Earcons.shared.enabled == false || MindoraConfig().shell.sounds == false)
    }

    @Test func hapticsAreForDecisionsAndCrossings() {
        #expect(Feedback.pattern(for: .tabCrossed) == .alignment)
        #expect(Feedback.pattern(for: .tick) == .alignment)
        #expect(Feedback.pattern(for: .decided) == .generic)
        #expect(Feedback.pattern(for: .recording) == .generic)
    }

    @Test func markSizesFollowThePlacementBoard() {
        #expect(MarkSize.menuBar == 16 && MarkSize.notchEar == 18 && MarkSize.answer == 20)
        #expect(MarkSize.statusWell == 24 && MarkSize.hubHeader == 24 && MarkSize.emptyState == 48 && MarkSize.welcome == 64)
        #expect(MarkSize.pill == 18 && MarkSize.pillChip == 28)
    }
}

/// B2: Mindora's one status and the page's banner slot.
@MainActor
struct DesignBShellTests {
    private let since = Date(timeIntervalSince1970: 1_000_000)

    private func recording(paused: Bool = false, warning: String? = nil) -> Activity {
        Activity(
            id: "meeting", kind: .recording, title: paused ? "Paused" : "Launch review", started: paused ? nil : since,
            symbol: "record.circle.fill",
            actions: paused
                ? [ActivityAction(id: "resume", title: "Resume", isPrimary: true), ActivityAction(id: "stop", title: "Stop")]
                : [ActivityAction(id: "pause", title: "Pause"), ActivityAction(id: "stop", title: "Stop", isPrimary: true)],
            badge: "Teams", warning: warning)
    }

    @Test func atRestItSaysReady() {
        let status = MindoraStatus.derive(activities: [], routing: .localOnly, listeningForCalls: true)
        #expect(status.mark == .idle && status.word == "Ready" && status.line == "Local only · listening for calls")
        #expect(status.since == nil && status.tone == .calm && status.action == nil)
        #expect(MindoraStatus.derive(activities: [], routing: .localOnly, listeningForCalls: false).line == "Local only")
    }

    @Test func aRecordingLeadsWithItsTimeAndStop() {
        let status = MindoraStatus.derive(activities: [recording()], routing: .localOnly, listeningForCalls: true)
        #expect(status.mark == .recording && status.word == "Recording" && status.tone == .recording)
        #expect(status.line(at: since.addingTimeInterval(724)) == "Launch review · 12:04")
        #expect(status.action == MindoraStatus.Action(activityID: "meeting", actionID: "stop", title: "Stop"))
        let paused = MindoraStatus.derive(activities: [recording(paused: true)], routing: .localOnly, listeningForCalls: true)
        #expect(paused.mark == .muted && paused.word == "Paused" && paused.action?.actionID == "resume")
        let silent = MindoraStatus.derive(activities: [recording(warning: "Call is silent")], routing: .localOnly, listeningForCalls: true)
        #expect(silent.tone == .attention && silent.line == "Call is silent")
    }

    @Test func dictationAndAnswersShowTheirMark() {
        let live = DictationLive(kind: .dictate, text: "kal", level: 0.4, since: since, language: "Hinglish", hint: "")
        let dictating = MindoraStatus.derive(activities: [], dictation: .listening(live), routing: .localOnly, listeningForCalls: true)
        #expect(dictating.mark == .listening && dictating.word == "Dictating" && dictating.line == "Listening · Hinglish")
        let tidying = MindoraStatus.derive(activities: [], dictation: .finishing(live), routing: .localOnly, listeningForCalls: true)
        #expect(tidying.mark == .thinking && tidying.line == "Tidying…")
        let speaking = MindoraStatus.derive(activities: [], voice: .speaking(heard: "q", answer: "a"), routing: .localOnly, listeningForCalls: true)
        #expect(speaking.mark == .speaking)
    }

    @Test func approvalsWaitInAmberAndOutrankACallPrompt() {
        let approval = Activity(id: "agent.1", kind: .approval, title: "Allow send_message?", symbol: "hand.raised.fill")
        let call = Activity(
            id: "call.7", kind: .approval, title: "Record this call?", detail: "Teams · Sam", symbol: "phone",
            actions: [ActivityAction(id: "record", title: "Record", isPrimary: true)])
        let waiting = MindoraStatus.derive(activities: [call, approval], routing: .localOnly, listeningForCalls: true)
        #expect(waiting.word == "Waiting for you" && waiting.tone == .attention && waiting.mark == .idle, "still, with an amber ring")
        let prompt = MindoraStatus.derive(activities: [call], routing: .localOnly, listeningForCalls: true)
        #expect(prompt.word == "Teams call" && prompt.line == "Record it?" && prompt.action?.actionID == "record")
    }

    @Test func aRecordingOutranksEverythingElse() {
        let approval = Activity(id: "agent.1", kind: .approval, title: "Allow?", symbol: "hand.raised.fill")
        let status = MindoraStatus.derive(
            activities: [approval, recording()], voice: .thinking(heard: "q"), assistantRunning: true, routing: .localOnly, listeningForCalls: true,
            problem: "The engine isn't answering")
        #expect(status.word == "Recording")
    }

    @Test func summariesThinkingAndProblems() {
        let summary = Activity(id: "meeting", kind: .summarizing, title: "Summarizing", symbol: "sparkles")
        #expect(MindoraStatus.derive(activities: [summary], routing: .localOnly, listeningForCalls: true).mark == .thinking)
        #expect(MindoraStatus.derive(activities: [], assistantRunning: true, routing: .localOnly, listeningForCalls: true).word == "Thinking…")
        let problem = MindoraStatus.derive(activities: [], routing: .localOnly, listeningForCalls: true, problem: "The engine isn't answering")
        #expect(problem.tone == .attention && problem.line == "The engine isn't answering")
    }
}

/// B3: Today's attention list, the week and the next events.
@MainActor
struct DesignBTodayTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func attentionGathersApprovalsPermissionsAndDownloads() {
        let approval = Activity(id: "agent.1", kind: .approval, title: "Send summary to Sam?", symbol: "hand.raised.fill")
        let call = Activity(id: "call.9", kind: .approval, title: "Record this call?", symbol: "phone")
        var permissions: [PermissionKind: PermissionState] = [:]
        for kind in PermissionKind.allCases { permissions[kind] = .granted }
        permissions[.calendar] = .notDetermined
        permissions[.systemAudio] = .unknown  // never asked: not nagged about
        let items = TodayModel.attention(
            activities: [call, approval], permissions: permissions,
            downloads: ["speech/nemotron": ModelDownloadProgress(status: "downloading", fraction: 0.62)])
        #expect(items.map(\.title) == ["Send summary to Sam?", "Calendar permission missing", "nemotron downloading"])
        #expect(items[0].section == .assistant && items[1].section == .settings && items[1].tab == "permissions")
        #expect(items[2].source == "Models · 62%")
    }

    @Test func nothingNeedsYouWhenAllIsWell() {
        var permissions: [PermissionKind: PermissionState] = [:]
        for kind in PermissionKind.allCases { permissions[kind] = .granted }
        permissions[.systemAudio] = .unknown
        #expect(TodayModel.attention(activities: [], permissions: permissions, downloads: [:]).isEmpty)
        permissions[.screenRecording] = .denied
        #expect(TodayModel.attention(activities: [], permissions: permissions, downloads: [:]).count == 1, "a no from macOS shows")
    }

    @Test func theWeekCountsMeetingsAndWordsPerDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let today = calendar.startOfDay(for: now)
        let yesterday = today.addingTimeInterval(-86_400 + 3_600)
        let starts = [today.addingTimeInterval(3_600), yesterday, today.addingTimeInterval(-10 * 86_400)]
        let words = [
            AutocompleteStatsDelta.day(of: today, calendar: calendar): 7,
            AutocompleteStatsDelta.day(of: yesterday, calendar: calendar): 4,
            AutocompleteStatsDelta.day(of: today.addingTimeInterval(-10 * 86_400), calendar: calendar): 99,
        ]
        let week = TodayModel.week(meetingStarts: starts, wordsByDay: words, now: now, calendar: calendar)
        #expect(week.count == 7 && week.last?.date == today)
        #expect(week.last?.meetings == 1 && week.last?.words == 7)
        #expect(week[5].meetings == 1 && week[5].words == 4)
        #expect(week.dropLast(2).allSatisfy { $0.meetings == 0 && $0.words == 0 }, "ten days ago is outside the week")
    }

    @Test func earconsNeverPlayIntoACaptureThroughSpeakers() {
        #expect(Earcons.shouldPlay(enabled: true, capturing: false, privateOutput: false))
        #expect(!Earcons.shouldPlay(enabled: true, capturing: true, privateOutput: false), "speakers would put it in the recording")
        #expect(Earcons.shouldPlay(enabled: true, capturing: true, privateOutput: true), "headphones: only you hear it")
        #expect(!Earcons.shouldPlay(enabled: false, capturing: false, privateOutput: true), "off is off")
    }

    @Test func theEngineCheckFollowsPowerNotReduceMotion() {
        #expect(EngineStatusModel.interval(for: MotionTier.choose(.init(reduceMotion: false, lowPowerMode: true))) == .seconds(900))
        #expect(MotionTier.choose(.init(reduceMotion: true, lowPowerMode: true)) == .reduced, "the motion tier hides power")
    }

    @Test func nextUpKeepsWhatsStillAhead() {
        let done = CalendarEvent(id: "1", title: "Earlier", start: now.addingTimeInterval(-7_200), end: now.addingTimeInterval(-3_600))
        let now1 = CalendarEvent(id: "2", title: "Under way", start: now.addingTimeInterval(-600), end: now.addingTimeInterval(1_200))
        let later = CalendarEvent(id: "3", title: "Design crit", start: now.addingTimeInterval(3_600), end: now.addingTimeInterval(7_200))
        #expect(TodayModel.upcoming([later, done, now1], now: now).map(\.title) == ["Under way", "Design crit"])
    }

    @Test func wordsReadShort() {
        #expect(TodayModel.words(640) == "640 words")
        #expect(TodayModel.words(1_200) == "1.2k words")
        #expect(TodayModel.wordCount("  two  words\nthree ") == 3)
    }
}

/// B5: Meetings opens on the latest outcome; Trash; speaker lanes; captions export.
@MainActor
struct DesignBMeetingsTests {
    private func library() async -> MeetingLibraryModel {
        let model = MeetingLibraryModel(store: SampleMeetingStore(clock: { Date(timeIntervalSince1970: 1_800_000_000) }))
        await model.reload()
        return model
    }

    @Test func theLibraryOpensOnTheNewestMeetingAndAllMeetings() async throws {
        let model = await library()
        #expect(model.scope == .all, "All meetings by default")
        #expect(model.view == .meetings)
        let newest = try #require(model.meetings.first)
        #expect(model.shownID == newest.id, "nothing picked: the newest")
        let other = try #require(model.meetings.dropFirst().first)
        model.selectedID = other.id
        #expect(model.shownID == other.id)
        model.selectedID = "gone"
        #expect(model.shownID == newest.id, "a pick that left the list falls back to the newest")
    }

    @Test func trashKeepsThirtyDaysAndRestores() async throws {
        let model = await library()
        let id = try #require(model.meetings.first?.id)
        let before = model.meetings.count
        await model.moveToTrash(id)
        await model.reload()
        await model.loadTrash()
        #expect(model.meetings.count == before - 1 && model.trashed.map(\.id) == [id])
        await model.restore(id)
        await model.reload()
        #expect(model.meetings.count == before && model.trashed.isEmpty)
        await model.moveToTrash(id)
        await model.emptyTrash()
        #expect(model.trashed.isEmpty)
        let trashed = TrashedMeeting(id: "x", title: "Old", start: .now, duration: 60, trashedAt: Date().addingTimeInterval(-2.5 * 86_400), keepsRecording: false)
        #expect(trashed.daysLeft() == 28)
        #expect(TrashedMeeting(id: "y", title: "", start: .now, duration: 0, trashedAt: Date().addingTimeInterval(-40 * 86_400), keepsRecording: false).daysLeft() == 0)
    }

    private func detail(speakers: Int, decisions: [String] = []) -> MeetingDetail {
        let people = (0..<speakers).map { Participant(id: "p\($0)", name: "Person \($0)") }
        var lines: [TranscriptLine] = []
        var time: TimeInterval = 0
        for (index, person) in people.enumerated() {
            // Person 0 talks most, person 1 next, and so on.
            for _ in 0..<(speakers - index) {
                lines.append(TranscriptLine(id: "l\(lines.count)", speakerID: person.id, start: time, text: "line \(lines.count)"))
                time += 10
            }
        }
        lines.append(TranscriptLine(id: "d", speakerID: "p0", start: time, text: "So we agreed the launch moves to the fourteenth of January"))
        let overview = MeetingOverview(id: "m", title: "Launch review", start: .now, app: .teams, duration: time + 20, participants: people, slideCount: 0)
        return MeetingDetail(overview: overview, summary: "", decisions: decisions, transcript: lines)
    }

    @Test func lanesAreTheBusiestSpeakersFirstThenOthers() {
        let lanes = SpeakerLaneLayout.lanes(detail(speakers: 7))
        #expect(lanes.count == SpeakerLaneLayout.maxLanes)
        #expect(lanes.first?.name == "Person 0")
        #expect(lanes.last?.name == "Others")
        #expect(SpeakerLaneLayout.lanes(detail(speakers: 3)).map(\.name) == ["Person 0", "Person 1", "Person 2"])
    }

    @Test func decisionsAreFoundWhereTheyWereSaid() {
        let found = SpeakerLaneLayout.decisionTimes(detail(speakers: 2, decisions: ["Launch moves to the fourteenth of January", "Nothing matches this"]))
        #expect(found.count == 1)
        #expect(found.first == 30)
    }

    @Test func captionsExportAsVTTAndSRT() {
        let meeting = detail(speakers: 1)
        let vtt = MeetingExport.vtt(meeting)
        #expect(vtt.hasPrefix("WEBVTT\n\n00:00:00.000 --> 00:00:10.000\n<v Person 0>line 0\n"))
        let srt = MeetingExport.srt(meeting)
        #expect(srt.hasPrefix("1\n00:00:00,000 --> 00:00:10,000\nPerson 0: line 0\n"))
        #expect(MeetingExport.stamp(3_723.5, separator: ".") == "01:02:03.500")
    }
}

/// B9 review: websites in the one table.
@MainActor
struct DesignBReviewTests {
    typealias Pane = SettingsSectionView.Pane

    /// The index follows the heading nearest above the top (B10–B12 review).
    @Test func theIndexFollowsTheHeadingNearestAboveTheTop() {
        let order = Pane.allCases
        // Reading inside General: Meetings' heading is still below the top.
        #expect(HeadingTracker.current(order: order, headings: [.general: -400, .meetings: 300], top: 0) == .general)
        // Meetings' heading has reached the top.
        #expect(HeadingTracker.current(order: order, headings: [.general: -900, .meetings: 20, .transcription: 600], top: 0) == .meetings)
        // General's heading scrolled out of the drawn rows: the group before the first drawn heading.
        #expect(HeadingTracker.current(order: order, headings: [.summaries: 250, .permissions: 700], top: 0) == .transcription)
        // At the very top, the first group.
        #expect(HeadingTracker.current(order: order, headings: [.general: 10, .meetings: 400], top: 0) == .general)
        #expect(HeadingTracker.current(order: order, headings: [:], top: 0) == nil)
    }

    /// Search finds settings that moved onto the one page (B10–B12 review).
    @Test func searchFindsMovedSettings() {
        #expect(Pane.general.matches("sounds"))
        #expect(Pane.general.matches("menu bar"))
        #expect(Pane.permissions.matches("mcp"))
        #expect(Pane.permissions.matches("scripts"))
    }
}


/// The pill shows the whole word being finished (2026-12-21): what's typed, then the rest.
struct SuggestionWordTests {
    @Test func midWordShowsTheTypedPart() {
        #expect(SuggestionCard.wordInProgress(lead: "Thanks for the Compu", text: "ter") == "Compu")
        #expect(SuggestionCard.wordInProgress(lead: "I can't", text: "") == nil)
        #expect(SuggestionCard.wordInProgress(lead: "Thanks for the", text: " notes") == nil, "a new word")
        #expect(SuggestionCard.wordInProgress(lead: "Thanks for the ", text: "notes") == nil, "nothing typed of it yet")
        #expect(SuggestionCard.wordInProgress(lead: "(re", text: "view") == "re")
    }
}
