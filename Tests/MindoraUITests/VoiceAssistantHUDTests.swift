import Foundation
import MindoraCore
import Testing

@testable import MindoraUI

// M5.1: the voice assistant's answer in the notch's dictation strip.

@MainActor
@Suite struct VoiceAssistantHUDTests {
    @Test func theAnswerShowsOnceDictationIsDone() {
        let hud = DictationHUDModel()
        var changes = 0
        hud.onVisibilityChange = { changes += 1 }
        #expect(!hud.isVisible)
        hud.show(assistant: .thinking(heard: "what's on today"))
        #expect(hud.isVisible && changes == 1)
        #expect(hud.markState == .thinking && hud.text == "what's on today" && hud.hint == "Thinking…" && hud.pill == "Mindora")
        hud.show(assistant: .speaking(heard: "what's on today", answer: "Three meetings."))
        #expect(hud.markState == .speaking && hud.text == "Three meetings." && hud.hint.contains("press the hotkey to stop"))
        hud.show(assistant: .failed(heard: "x", reason: "The model isn't running."))
        #expect(hud.markState == .muted && !hud.textIsWords && hud.hint == "Didn't finish")
        hud.show(assistant: .idle)
        #expect(!hud.isVisible && changes == 2)
    }

    @Test func dictationComesFirst() {
        let hud = DictationHUDModel()
        hud.show(assistant: .answered(heard: "a", answer: "b"))
        hud.show(.listening(DictationLive(kind: .assistant, text: "", level: 0.2, since: .now, language: "EN", hint: "")))
        #expect(hud.text == "Ask Mindora…" && hud.markState == .listening)
    }
}
