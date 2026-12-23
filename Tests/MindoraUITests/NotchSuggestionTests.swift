import Foundation
import MindoraCore
import Testing
@testable import MindoraUI

@MainActor
@Suite("Suggestions in the notch")
struct NotchSuggestionTests {
    static func display(_ text: String, choices: [String] = []) -> SuggestionDisplay {
        SuggestionDisplay(text: text, caret: nil, fieldFrame: nil, placement: .mirror, lead: "I'll send the", choices: choices)
    }

    static func model(canShow: Bool = true) -> NotchSuggestionModel {
        let model = NotchSuggestionModel()
        model.canShow = { canShow }
        return model
    }

    /// Waits for the strip to close, long enough for a busy full run (its main actor is shared).
    static func closed(_ model: NotchSuggestionModel, meanwhile: () -> Void = {}) async {
        let end = ContinuousClock.now + .seconds(20)
        while model.isVisible, ContinuousClock.now < end {
            meanwhile()
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    @Test func takesOneOnlyWhenTheNotchIsFree() {
        let model = Self.model()
        #expect(model.take(Self.display(" deck")) && model.isVisible)
        #expect(!Self.model(canShow: false).take(Self.display(" deck")))
        #expect(!NotchSuggestionModel().take(Self.display(" deck")), "no notch controller yet")
        #expect(!Self.model().take(Self.display("", choices: ["push"])), "a list alone stays by the text")
    }

    @Test func aBusyNotchHandsTheSuggestionBack() {
        let model = NotchSuggestionModel()
        var free = true
        model.canShow = { free }
        var lost: [String] = []
        model.onLost = { lost.append($0.text) }
        #expect(model.take(Self.display(" deck")))
        model.recheck()
        #expect(lost.isEmpty && model.isVisible)
        free = false
        model.recheck()
        #expect(lost == [" deck"] && !model.isVisible)
        model.recheck()
        #expect(lost.count == 1)
    }

    @Test func anEmptyHoldNeverOpensTheStrip() async {
        let model = Self.model()
        #expect(model.take(Self.display("")) && !model.isVisible)
        #expect(model.take(Self.display(" deck")))
        #expect(model.take(Self.display("")) && model.isVisible)
        model.accepted(all: true)
        model.clear(now: false)
        #expect(model.display == nil && model.isVisible && model.done, "the text goes at once, the strip lingers")
        await Self.closed(model)
        #expect(!model.isVisible && !model.done)
    }

    @Test func comesAfterDictationPromptsAndTheHub() {
        let state = NotchState()
        let model = Self.model()
        _ = model.take(Self.display(" deck"))
        state.suggestion = model
        state.notice = ShellNotice(title: "Volume", detail: "")
        #expect(state.scene == .suggestion(lines: 1) && state.takesSuggestion)
        #expect(!state.scene.isInteractive)
        state.stack.set(NotchSceneTests.prompt("call.a"))
        #expect(state.scene.kind == 3 && !state.takesSuggestion)
        state.stack = ActivityStack()
        state.dictation = DictationHUDModel.preview(.finishing(DictationLive(kind: .dictate, text: "hi", level: 0, since: .now, language: "English", hint: "")))
        #expect(state.scene == .dictation && !state.takesSuggestion)
    }

    @Test func theStripClosesEvenWhileInlineSuggestionsKeepClearingIt() async {
        let model = Self.model()
        _ = model.take(Self.display(" deck"))
        await Self.closed(model) { model.clear(now: false) }
        #expect(!model.isVisible)
    }

    @Test func warningsAreSeenAndAnEmptyStripGivesWay() {
        let state = NotchState()
        let model = Self.model()
        _ = model.take(Self.display(" deck"))
        state.suggestion = model
        state.notice = ShellNotice(title: "Couldn't stop", detail: "Still recording", isWarning: true)
        #expect(state.scene.kind == 2 && !state.takesSuggestion)
        state.notice = ShellNotice(title: "Volume", detail: "")
        #expect(state.scene.kind == 7)
        _ = model.take(Self.display(""))
        #expect(state.scene.kind == 2)
        state.notice = nil
        #expect(state.scene.kind == 7)
    }

    @Test func theLongestSuggestionShowsWhole() {
        let model = Self.model()
        let text = " " + String(repeating: "Wednesday meeting ", count: 8).prefix(139)
        _ = model.take(Self.display(text))
        #expect(model.suggestion == text && model.lines >= 3)
        let height = NotchScene.suggestion(lines: model.lines).size(notchWidth: 185, notchHeight: 32).height
        #expect(height <= NotchController.panelSize.height)
    }

    @Test func aLongSuggestionTakesTwoLines() {
        let model = Self.model()
        _ = model.take(Self.display(" revised deck by Friday, along with the numbers from last week's review"))
        #expect(model.lines == 2)
        _ = model.take(Self.display(" deck"))
        #expect(model.lines == 1)
    }

    @Test func theOrderStartsWithTheChoiceAndEndsWithTheCard() {
        #expect(SuggestionPlaceRow.steps(.cursor, pill: false) == [.inline, .notch, .card])
        #expect(SuggestionPlaceRow.steps(.notch, pill: false) == [.notch, .inline, .card])
        #expect(SuggestionPlaceRow.steps(.cursor, pill: true) == [.inline, .pill, .card])
        #expect(SuggestionPlaceRow.steps(.notch, pill: true) == [.pill, .inline, .card])
    }

    @Test func theNotchAndThePillEachFollowTheirOwnChoice() {
        let model = Self.model()
        var pill = false
        model.isPill = { pill }
        #expect(!model.always)
        model.place = .notch
        #expect(model.always)
        pill = true
        #expect(!model.always)
    }

    @Test func theIslandNeverCoversWhatThePillMustShow() {
        let state = NotchState()
        state.pill = true
        let since = Date()
        // As a real recording is, with its buttons.
        state.stack.set(Activity(
            id: "meeting", kind: .recording, title: "Recording", started: since, symbol: "record.circle.fill",
            actions: [ActivityAction(id: "pause", title: "Pause"), ActivityAction(id: "stop", title: "Stop", isPrimary: true)]))
        #expect(state.takesSuggestion)
        state.stack.set(NotchSceneTests.prompt("call.second"))
        #expect(!state.takesSuggestion, "a second call's buttons, while recording")
        state.stack.remove("call.second")
        state.pillHubOpen = true
        #expect(!state.takesSuggestion)
        state.pillHubOpen = false
        var failing = Activity(id: "meeting", kind: .recording, title: "Recording", started: since, symbol: "record.circle.fill")
        failing.warning = "No microphone"
        state.stack.set(failing)
        #expect(!state.takesSuggestion)
    }

    @Test func theIslandFitsItsPanelBelowTheCamera() {
        // A notch, a punch hole, and no camera.
        for camera in [CGSize(width: 185, height: 32), CGSize(width: 40, height: 30), nil] {
            for recording in [false, true] {
                let size = SuggestionIslandView.size(lines: 4, recording: recording, camera: camera)
                let top = SuggestionIslandView.top(camera: camera, menuBarHeight: 38)
                #expect(size.width <= SuggestionIslandView.panelSize.width)
                #expect(top + size.height <= SuggestionIslandView.panelSize.height)
                if let camera {
                    let text = 4 * SuggestionNotchView.lineHeight + 14
                    #expect(top + size.height - text >= camera.height, "the text starts under the camera")
                }
            }
        }
    }

    @Test func theSettingDefaultsToTheCursorAndRoundTrips() throws {
        #expect(try JSONDecoder().decode(MindoraConfig.self, from: Data("{}".utf8)).autocomplete.place == .cursor)
        #expect(MindoraConfig().autocomplete.pillPlace == .cursor)
        #expect(try JSONDecoder().decode(MindoraConfig.self, from: Data(#"{"autocomplete":{"place":"moon"}}"#.utf8)).autocomplete.place == .cursor)
        var config = MindoraConfig()
        config.autocomplete.pillPlace = .notch
        let again = try JSONDecoder().decode(MindoraConfig.self, from: JSONEncoder().encode(config)).autocomplete
        #expect(again.place == .cursor && again.pillPlace == .notch)
    }
}
