import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// Trees shaped like the new Teams' on a Mac, as Yogurt's reporters recorded them.
enum TeamsFixture {
    static func tile(_ label: String, name: String, talking: Bool = false) -> CallTreeNode {
        CallTreeNode(r: "AXMenuItem", t: label, k: [
            CallTreeNode(r: "AXStaticText", v: name),
            CallTreeNode(r: "AXGroup", c: talking ? ["vdi-frame-occlusion"] : ["video-stream"]),
        ])
    }

    static func window(tiles: [CallTreeNode], roster: [CallTreeNode] = [], oneToOne: Bool = false, title: String = "Meeting | Microsoft Teams") -> CallWindowTree {
        var controls = [CallTreeNode(r: "AXButton", d: "Leave", i: "hangup-button")]
        if oneToOne { controls.append(CallTreeNode(r: "AXButton", d: "Hold", i: "hold-button")) }
        let page = CallTreeNode(r: "AXWebArea", k: [
            CallTreeNode(r: "AXToolbar", k: controls),
            CallTreeNode(r: "AXGroup", d: "Stage", k: tiles),
        ] + (roster.isEmpty ? [] : [CallTreeNode(r: "AXOutline", d: "Participants", k: roster)]))
        return CallWindowTree(title: title, tree: CallTreeNode(r: "AXWindow", t: title, k: [page]))
    }
}

@Suite struct TeamsReaderTests {
    @Test func readsTilesAndTheTalkingRing() {
        let window = TeamsFixture.window(tiles: [
            TeamsFixture.tile("Priya Sharma, Unmuted, Has context menu", name: "Priya Sharma", talking: true),
            TeamsFixture.tile("Rahul Mehta, Muted, Has context menu", name: "Rahul Mehta"),
            TeamsFixture.tile("Myself video, Alex Rivera, Unmuted, Has context menu", name: "Alex Rivera"),
        ])
        let reading = TeamsReader.read([window])
        #expect(reading.speaking == ["Priya Sharma"])
        #expect(reading.participants == ["Priya Sharma", "Rahul Mehta", "Alex Rivera"])
        #expect(reading.me == "Alex Rivera")
    }

    @Test func aWindowWithoutACallControlIsNoCall() {
        // A chat window: tiles-like menu items, but no Leave button, so nobody is "speaking" by mute.
        var window = TeamsFixture.window(tiles: [
            TeamsFixture.tile("Priya Sharma, Unmuted, Has context menu", name: "Priya Sharma"),
            TeamsFixture.tile("Rahul Mehta, Muted, Has context menu", name: "Rahul Mehta"),
            TeamsFixture.tile("Anil Kumar, Muted, Has context menu", name: "Anil Kumar"),
        ])
        window.tree.k?[0].k?[0].k = []
        #expect(TeamsReader.read([window]).speaking.isEmpty)
    }

    @Test func theOnlyOneUnmutedIsTalkingWhenNothingElseSays() {
        let window = TeamsFixture.window(tiles: [
            TeamsFixture.tile("Priya Sharma, Unmuted, Has context menu", name: "Priya Sharma"),
            TeamsFixture.tile("Rahul Mehta, Muted, Has context menu", name: "Rahul Mehta"),
            TeamsFixture.tile("Myself video, Alex Rivera, Muted, Has context menu", name: "Alex Rivera"),
        ])
        let reading = TeamsReader.read([window])
        #expect(reading.speaking == ["Priya Sharma"] && reading.byMute)
    }

    @Test func aOneToOneNamesTheOtherPersonFromTheTitle() {
        let window = TeamsFixture.window(
            tiles: [TeamsFixture.tile("Myself video, Alex Rivera, Unmuted, Has context menu", name: "Alex Rivera")],
            oneToOne: true, title: "Anna Becker | Microsoft Teams")
        #expect(TeamsReader.read([window]).speaking == ["Anna Becker"])
    }

    @Test func readsThePeoplePanel() {
        let roster = [
            CallTreeNode(r: "AXRow", t: "Priya Sharma, Organizer, Unmuted", i: "calling-roster-item-1", k: [
                CallTreeNode(r: "AXImage", d: "Priya Sharma", i: "roster-avatar-img-1"),
            ]),
            CallTreeNode(r: "AXRow", t: "Smith, Dana, Muted, Speaking", i: "calling-roster-item-2"),
        ]
        let reading = TeamsReader.read([TeamsFixture.window(tiles: [], roster: roster)])
        #expect(reading.participants.contains("Priya Sharma") && reading.participants.contains("Smith, Dana"))
        #expect(reading.speaking == ["Smith, Dana"])
    }

    @Test func readsSpokenLabelsOnTilesButNotInChat() {
        let tile = CallTreeNode(r: "AXMenuItem", t: "Rahul Mehta is speaking")
        #expect(TeamsReader.read([TeamsFixture.window(tiles: [tile])]).speaking == ["Rahul Mehta"])
        let chat = CallTreeNode(r: "AXStaticText", v: "I think Rahul is talking next")
        #expect(TeamsReader.read([TeamsFixture.window(tiles: [chat])]).speaking.isEmpty)
    }

    @Test func popupsAreIgnored() {
        var window = TeamsFixture.window(tiles: [])
        window.tree.k?[0].k?.append(CallTreeNode(r: "AXGroup", i: "fluent-default-layer-host", k: [
            TeamsFixture.tile("Ghost Person, Unmuted, Has context menu", name: "Ghost Person", talking: true),
        ]))
        #expect(TeamsReader.read([window]).participants.isEmpty)
    }
}

@Suite struct SpeakingTimelineTests {
    @Test func joinsReadingsIntoMarks() {
        var timeline = SpeakingTimeline(gap: 1.5)
        timeline.add(CallReading(speaking: ["Priya"], participants: ["Priya", "Rahul", "Me"], me: "Me"), at: 1)
        timeline.add(CallReading(speaking: ["Priya"], participants: ["Priya"]), at: 1.5)
        timeline.add(CallReading(speaking: ["Rahul", "Me"], participants: []), at: 2)
        timeline.add(CallReading(speaking: [], participants: []), at: 4)
        timeline.finish(at: 5)
        #expect(timeline.marks == [SpeakingMark(name: "Priya", start: 1, end: 2), SpeakingMark(name: "Rahul", start: 2, end: 2.75)])
        #expect(timeline.others == ["Priya", "Rahul"])  // You're never marked: the Me track says when you talk.
    }

    @Test func aLongPauseBetweenReadingsSplitsAMark() {
        var timeline = SpeakingTimeline(gap: 1.5)
        timeline.add(CallReading(speaking: ["Priya"]), at: 0)
        timeline.add(CallReading(speaking: ["Priya"]), at: 10)  // The app didn't answer in between.
        timeline.finish(at: 10.5)
        #expect(timeline.marks.count == 2)
    }
}

/// Replays readings, one per call.
final class ScriptedCallReader: CallAppReader, @unchecked Sendable {
    private let readings: Mutex<[CallReading?]>
    private let finished = Mutex(false)

    init(_ readings: [CallReading?]) {
        self.readings = Mutex(readings)
    }

    var didFinish: Bool { finished.withLock { $0 } }

    func read() async -> CallReading? {
        readings.withLock { $0.isEmpty ? nil : $0.removeFirst() }
    }

    func finish() async {
        finished.withLock { $0 = true }
    }
}

@Suite struct SpeakingWatcherTests {
    @Test func theRecorderSavesWhatTheCallAppShowed() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "mindora-speaking-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let reader = ScriptedCallReader([
            CallReading(speaking: ["Priya Sharma"], participants: ["Priya Sharma", "Rahul Mehta", "Me Myself"], me: "Me Myself"),
            CallReading(speaking: ["Priya Sharma"], participants: []),
        ])
        let time = Mutex(100.0)
        let clock: @Sendable () -> Double = { time.withLock { $0 } }
        let recorder = MeetingRecorder(
            app: "teams", meetingsFolder: base, me: ScriptedSource([]), them: ScriptedSource([]),
            transcriber: { ScriptedTranscriber(words: [:]) }, clock: clock,
            speaking: SpeakingWatcher(reader: reader, clock: clock, interval: 0.01))
        _ = try await recorder.start()
        try await Task.sleep(for: .milliseconds(100))
        time.withLock { $0 = 103 }
        let record = await recorder.stop()
        let saved = try #require(SpeakingRecord.load(from: record.folder))
        #expect(saved.me == "Me Myself" && saved.others == ["Priya Sharma", "Rahul Mehta"])
        #expect(saved.marks.first?.name == "Priya Sharma")
        // finish() runs in the background, so Stop can't hang on an app that stopped answering.
        for _ in 0..<50 where !reader.didFinish { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reader.didFinish)
    }
}

/// A call app that stops answering.
struct HangingCallReader: CallAppReader {
    func read() async -> CallReading? {
        try? await Task.sleep(for: .seconds(30))
        return nil
    }

    func finish() async {}
}

@Suite struct HangingCallAppTests {
    @Test func stopDoesntWaitForAnAppThatStoppedAnswering() async {
        let watcher = SpeakingWatcher(reader: HangingCallReader(), clock: { 0 }, interval: 0.01)
        await watcher.start(origin: 0, folder: FileManager.default.temporaryDirectory)
        try? await Task.sleep(for: .milliseconds(50))
        let started = ContinuousClock.now
        await watcher.stop()
        #expect(ContinuousClock.now - started < .seconds(3))
    }
}
