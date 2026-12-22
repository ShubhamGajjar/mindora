import Foundation
import MindoraCore
import Testing

@testable import MindoraUI

// UI1: the status card's engine line, each loaded model's job, and the Meetings row's timer.

@MainActor
@Suite struct SidebarStatusTests {
    @Test func eachModelsJob() {
        var status = AssistantStatus.sample
        #expect(status.jobs(for: "gemma4:26b") == "chats, summaries and transcript clean-up")
        status.cleanupModel = "Ollama · qwen3.5:4b"
        #expect(status.jobs(for: "gemma4:26b") == "chats and summaries")
        #expect(status.jobs(for: "qwen3.5:4b") == "transcript clean-up")
        #expect(status.jobs(for: "llama3.2:3b") == nil)
        status.activeModel = "OpenAI · gpt-5 (cloud)"
        #expect(status.jobs(for: "gpt-5") == "chats")
    }

    @Test func theEngineLine() {
        var status = AssistantStatus.sample
        #expect(status.engineLine == "1 model in memory")
        status.engine = .ready(milliseconds: 4)
        #expect(status.engineLine == "Engine ready · 1 model in memory")
        #expect(status.engine.line == "Engine ready · 4 ms round trip")
        status.loaded = []
        status.engine = .failed("interrupted")
        #expect(status.engineLine == "Engine not answering · no model in memory")
        #expect(AssistantStatus.initial.engineLine == "Checking…")
    }

    @Test func recordingTime() {
        let start = Date(timeIntervalSince1970: 1_000)
        #expect(RecordingBadge.elapsed(from: start, to: start.addingTimeInterval(761)) == "12:41")
        #expect(RecordingBadge.elapsed(from: start, to: start.addingTimeInterval(3_725)) == "1:02:05")
        #expect(RecordingBadge.elapsed(from: start, to: start.addingTimeInterval(-5)) == "0:00")
    }
}
