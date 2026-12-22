import CoreGraphics
import Foundation
import MindoraCore
import SwiftUI
import Testing
@testable import MindoraUI

@MainActor
@Suite("Main window models")
struct MainWindowModelTests {
    static func store(records: [MeetingDetail]? = nil) -> SampleMeetingStore {
        SampleMeetingStore(records: records, lineInterval: .seconds(3_600))
    }

    /// Waits for the model to catch up with the store's events.
    static func eventually(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func libraryLoadsSearchesAndFilters() async {
        let model = MeetingLibraryModel(store: Self.store())
        #expect(model.isLoading)
        await model.reload()
        #expect(!model.isLoading)
        #expect(model.meetings.first?.title == "Weekly sync")
        #expect(!model.isLibraryEmpty)

        model.query.text = "shift karte"
        await Self.eventually { model.meetings.count == 1 }
        #expect(model.meetings.map(\.title) == ["Weekly sync"])

        model.query.text = ""
        model.query.app = .zoom
        await Self.eventually { model.meetings.allSatisfy { $0.app == .zoom } && !model.meetings.isEmpty }
        #expect(model.meetings.allSatisfy { $0.app == .zoom })
        #expect(!model.isLibraryEmpty)  // Filtered, not empty.
    }

    @Test func emptyLibraryIsTellingTheTruth() async {
        let model = MeetingLibraryModel(store: Self.store(records: []))
        await model.reload()
        #expect(model.isLibraryEmpty)
        model.query.text = "anything"
        #expect(!model.isLibraryEmpty)  // A search with no results is a different empty state.
    }

    @Test func recordingStartsShowsLiveAndStopsIntoAMeeting() async throws {
        let store = Self.store()
        let model = MeetingLibraryModel(store: store)
        let running = Task { await model.run() }
        defer { running.cancel() }
        await Self.eventually { !model.isLoading }

        await model.toggleRecording()
        #expect(model.path == [.live])
        await Self.eventually { model.live != nil }
        store.advanceLiveScript()
        await Self.eventually { model.live?.transcript.count == 1 }
        #expect(model.live?.transcript.first?.text.isEmpty == false)

        await model.toggleRecording()
        #expect(model.live == nil)
        guard case .meeting(let id) = model.path.last else { Issue.record("didn't open the new meeting"); return }
        await Self.eventually { model.meetings.first?.id == id }
        #expect(model.meetings.first?.id == id)
    }

    @Test func detailTogglesJumpsAndAsks() async throws {
        let store = Self.store()
        let library = MeetingLibraryModel(store: store)
        let detail = library.detail(for: SampleMeetings.weeklySyncID)
        #expect(library.detail(for: SampleMeetings.weeklySyncID) === detail)  // Kept while the window is open.
        await detail.load()
        let record = try #require(detail.detail)

        // Slides sit inline in the transcript.
        #expect(detail.entries.count == record.transcript.count + record.slides.count)

        // Action items: the model and the store agree.
        await detail.toggle("ws-a1")
        #expect(detail.detail?.actionItems.first { $0.id == "ws-a1" }?.isDone == true)
        #expect(try await store.meeting(id: SampleMeetings.weeklySyncID)?.actionItems.first { $0.id == "ws-a1" }?.isDone == true)

        // Clicking a slide scrolls to it and highlights what was being said.
        let slide = record.slides[1]
        detail.jump(to: slide)
        #expect(detail.scrollTarget == "slide-\(slide.id)")
        #expect(detail.highlightedLineID == TranscriptTimeline.line(for: slide, in: record.transcript)?.id)

        // Ask only logs for now; blank questions are ignored.
        detail.question = "   "
        detail.ask()
        #expect(detail.askedQuestions.isEmpty)
        detail.question = "Who owns the release notes?"
        detail.ask()
        #expect(detail.askedQuestions == ["Who owns the release notes?"])
        #expect(detail.question.isEmpty)
    }

    @Test func missingMeetingExplainsItself() async {
        let detail = MeetingDetailModel(id: "gone", store: Self.store())
        await detail.load()
        #expect(detail.detail == nil)
        #expect(detail.errorMessage != nil)
    }

    @Test func windowShortcutsRouteToMeetings() {
        let window = MainWindowModel(store: Self.store())
        window.section = .context
        window.meetings.path = [.live]
        window.focusSearch()
        #expect(window.section == .meetings)
        #expect(window.meetings.path.isEmpty)
        #expect(window.meetings.searchFocusRequest == 1)
    }

    @Test func sidebarSectionsNumberZeroToNine() {
        // Home is ⌘0 (2026-12-21); ⌘1–⌘9 kept their places; Statistics has no number.
        #expect(SidebarSection.allCases.compactMap(\.number).sorted() == Array(0...9))
        #expect(SidebarSection.home.number == 0 && SidebarSection.meetings.number == 1 && SidebarSection.settings.number == 9)
        #expect(SidebarSection.statistics.number == nil)
        #expect(SidebarSection.primary + SidebarSection.secondary == SidebarSection.allCases)
        #expect(SidebarSection.allCases.filter { ![.meetings, .statistics, .home].contains($0) }.allSatisfy { !$0.upcoming.isEmpty })
        #expect(MainWindowModel(store: Self.store()).section == .home, "Home is the front door")
    }

    @Test func statusCardReadsLikeTheBrief() {
        #expect(AssistantStatus.sample.memoryText == "21 of 48 GB for models")
        #expect(abs(AssistantStatus.sample.memoryFraction - 21.0 / 48) < 0.0001)
    }

    @Test func exportIncludesEverything() {
        let markdown = SampleMeetings.weeklySync().markdown
        #expect(markdown.hasPrefix("# Weekly sync"))
        #expect(markdown.contains("- [x] You: Move the release review to Thursday"))
        #expect(markdown.contains("Slide 2: Export usage"))
        #expect(markdown.contains("] Priya Sharma: Review ko Thursday pe shift karte hain."))
    }
}

@MainActor
@Suite("The mark")
struct MindoraMarkTests {
    @Test func layersParseToTheirSVGBounds() throws {
        func bounds(_ data: String) throws -> CGRect { try SVGPath.parse(data).boundingRect }
        let m = try bounds(MarkGeometry.mData)
        #expect(abs(m.minX - 237.2) < 0.5 && abs(m.maxX - 786.8) < 0.5)
        #expect(abs(m.minY - 315.6) < 0.5 && abs(m.maxY - 740) < 0.5)  // 468 - 152.4
        let outer = try bounds(MarkGeometry.echoOuterData)
        #expect(abs(outer.minX - 189.6) < 0.5 && abs(outer.maxX - 834.4) < 0.5 && abs(outer.minY - 268) < 0.5)
        let inner = try bounds(MarkGeometry.echoInnerData)
        #expect(abs(inner.minX - 318.8) < 0.5 && abs(inner.maxX - 705.2) < 0.5 && abs(inner.minY - 397.2) < 0.5)
    }

    @Test func centrelinesRunThroughTheMiddleOfTheEchoes() {
        let outer = MarkGeometry.echoOuterCentreline.boundingRect
        #expect(abs(outer.minX - 202.6) < 0.5 && abs(outer.maxX - 821.4) < 0.5 && abs(outer.minY - 281) < 0.5)
        let inner = MarkGeometry.echoInnerCentreline.boundingRect
        #expect(abs(inner.minX - 331.8) < 0.5 && abs(inner.maxX - 692.2) < 0.5)
    }

    @Test func parserHandlesRelativeAndImplicitCommands() throws {
        let path = try SVGPath.parse("m10,10 20,0 v20 h-20z")
        let box = path.boundingRect
        #expect(box == CGRect(x: 10, y: 10, width: 20, height: 20))
        #expect(throws: SVGPath.ParseError.self) { try SVGPath.parse("M0 0 C 1 1 2 2 3 3") }
        #expect(throws: SVGPath.ParseError.ellipticalArc) { try SVGPath.parse("M0 0 A 10 20 0 0 1 5 5") }
        #expect(throws: SVGPath.ParseError.self) { try SVGPath.parse("12 4") }
    }

    @Test func layersFitTheirRect() {
        let rect = CGRect(x: 0, y: 0, width: 96, height: 96)
        for layer in [MindoraMarkLayer.Layer.m, .echoOuter, .echoInner] {
            let box = MindoraMarkLayer(layer).path(in: rect).boundingRect
            #expect(rect.insetBy(dx: -0.01, dy: -0.01).contains(box))
        }
    }

    @Test func everyStateHasAStillLookWithReduceMotion() {
        for state in MindoraMarkState.allCases {
            // Still frames: nothing changes within a state's first moments, nothing shakes or ripples.
            let early = MarkLook(state: state, time: 0.1, level: 0.5, reduceMotion: true)
            let later = MarkLook(state: state, time: 0.2, level: 0.5, reduceMotion: true)
            #expect(early == later, "\(state) moves with Reduce Motion")
            #expect(early.ripple == nil && early.shake == 0 && early.drawn == nil)
            if let dot = early.dot { #expect(dot == MarkLook.Dot()) }
        }
    }

    @Test func statesLookLikeTheirNames() {
        let muted = MarkLook(state: .muted, time: 0, level: 0, reduceMotion: false)
        #expect(muted.showsEchoes == false && muted.slash && muted.opacity == 0.4)
        let recording = MarkLook(state: .recording, time: 1, level: 0, reduceMotion: false)
        #expect(recording.echoColor == .brand && recording.dot != nil)
        #expect(MarkLook(state: .success, time: 0.3, level: 0, reduceMotion: false).drawn != nil)
        #expect(MarkLook(state: .success, time: 2, level: 0, reduceMotion: false).drawn == nil)  // Once.
        #expect(MarkLook(state: .error, time: 0.1, level: 0, reduceMotion: false).shake != 0)
        #expect(MarkLook(state: .error, time: 1, level: 0, reduceMotion: false).shake == 0)  // Once.
        #expect(MarkLook(state: .thinking, time: 0.5, level: 0, reduceMotion: false).highlight != nil)
        #expect(MarkLook(state: .speaking, time: 0.5, level: 0, reduceMotion: false).ripple != nil)
        let quiet = MarkLook(state: .listening, time: 0, level: 0, reduceMotion: false)
        let loud = MarkLook(state: .listening, time: 0, level: 1, reduceMotion: false)
        #expect(loud.inner.scale > quiet.inner.scale)
        #expect(MarkLook(state: .listening, time: 0, level: 7, reduceMotion: false) == loud)  // Clamped.
    }

    @Test func wordmarkFontIsBundledAndRegisters() {
        #expect(BrandFonts.isRegistered)
        #expect(BrandFonts.licence.contains("SIL Open Font License"))
    }
}

/// Wraps the sample store: searches for "bud" answer slowly, and recording can be made to fail.
final class SlowSearchStore: MeetingStore, @unchecked Sendable {
    let base = SampleMeetingStore(records: nil, lineInterval: .seconds(3_600))
    var startFails = false

    func meetings(matching query: MeetingQuery) async throws -> [MeetingOverview] {
        if query.text == "bud" { try? await Task.sleep(for: .milliseconds(400)) }
        return try await base.meetings(matching: query)
    }
    func meeting(id: MeetingOverview.ID) async throws -> MeetingDetail? { try await base.meeting(id: id) }
    func setActionItem(_ itemID: MeetingActionItem.ID, done: Bool, inMeeting meetingID: MeetingOverview.ID) async throws {
        try await base.setActionItem(itemID, done: done, inMeeting: meetingID)
    }
    func startRecording() async throws {
        if startFails { throw MeetingStoreError.unavailable("Mindora needs microphone access first.") }
        try await base.startRecording()
    }
    func stopRecording() async throws -> MeetingOverview? { try await base.stopRecording() }
    func events() -> AsyncStream<MeetingStoreEvent> { base.events() }
    func setRecordingPaused(_ paused: Bool) async throws { try await base.setRecordingPaused(paused) }
    func ask(_ question: String, aboutMeeting meetingID: MeetingOverview.ID) async throws -> MeetingAnswer {
        try await base.ask(question, aboutMeeting: meetingID)
    }
    func folders() async throws -> [MeetingFolder] { try await base.folders() }
    func createFolder(named name: String) async throws -> MeetingFolder { try await base.createFolder(named: name) }
    func renameFolder(_ folderID: MeetingFolder.ID, to name: String) async throws { try await base.renameFolder(folderID, to: name) }
    func deleteFolder(_ folderID: MeetingFolder.ID) async throws { try await base.deleteFolder(folderID) }
    func moveMeetings(_ meetingIDs: [MeetingOverview.ID], toFolder folderID: MeetingFolder.ID?) async throws {
        try await base.moveMeetings(meetingIDs, toFolder: folderID)
    }
}

@MainActor
@Suite("Main window review fixes")
struct MainWindowReviewTests {
    @Test func aSlowOldSearchNeverOverwritesANewerOne() async throws {
        let store = SlowSearchStore()
        let model = MeetingLibraryModel(store: store)
        await model.reload()
        let slow = Task { model.query.text = "bud"; await model.reload() }
        try await Task.sleep(for: .milliseconds(20))
        model.query.text = "zzz-nothing-matches"
        await model.reload()
        await slow.value
        #expect(model.meetings.isEmpty, "the slow \"bud\" answer arrived last but must not replace the newer one")
    }

    @Test func recordingErrorsStayApartFromLoadErrors() async {
        let store = SlowSearchStore()
        store.startFails = true
        let model = MeetingLibraryModel(store: store)
        await model.reload()
        await model.toggleRecording()
        #expect(model.recordingError?.contains("microphone") == true)
        #expect(model.errorMessage == nil)
        await model.reload()
        #expect(model.recordingError != nil, "a reload doesn't erase a recording error")
    }
}
