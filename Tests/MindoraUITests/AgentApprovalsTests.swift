import Foundation
import MindoraCore
import Testing
@testable import MindoraUI

// M4.1: the agent's approvals in the notch.
@MainActor
@Suite struct AgentApprovalsTests {
    func shell() throws -> ShellModel {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-approvals-\(UUID().uuidString)")
        return ShellModel(config: ConfigStore.memoryOnly(url: folder.appending(path: "config.json")))
    }

    @Test func aWaitingCallIsAPromptAndAllowAnswersIt() async throws {
        let shell = try shell()
        let broker = ApprovalBroker()
        let approvals = AgentApprovalsModel(broker: broker, shell: shell)
        approvals.start()
        defer { approvals.stop() }
        var request = ApprovalRequest(id: "a1", runID: "r", tool: "daily_note_append", arguments: #"{"text":"hi"}"#, risk: .write, reason: "first time")
        request.remembers = true
        // Without the flag (a coding agent's write), there's no Always (A1 review).
        #expect(AgentApprovalsModel.activity(for: ApprovalRequest(runID: "r", tool: "claude: write", arguments: "{}", risk: .write, reason: ""), id: "x").actions.map(\.id) == ["deny", "once"])
        let answer = Task { await broker.ask(request) }
        while shell.stack.activities.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let prompt = try #require(shell.stack.activities.first)
        // The prompt's id isn't the request's, which is what answers it.
        #expect(prompt.id.hasPrefix("agent.") && !prompt.id.contains("a1") && prompt.kind == .approval)
        #expect(prompt.title == "Allow daily_note_append?")
        #expect(prompt.detail == #"{"text":"hi"}"#)
        #expect(prompt.actions.map(\.id) == ["deny", "once"], "Always is only in the Assistant's card")
        #expect(approvals.handle("agent.a1", "once"))  // not a prompt's id: nothing answered
        #expect(await broker.pending().count == 1)
        #expect(approvals.handle(prompt.id, "once"))
        #expect(await answer.value == .once)
        while !shell.stack.activities.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!approvals.handle("call.1", "record"))
    }

    @Test func aQuestionPointsToTheTerminal() {
        let request = ApprovalRequest(id: "q", kind: .question, runID: "r", tool: "ask_user", arguments: "{}", risk: .read, reason: "", question: "Which one?")
        let prompt = AgentApprovalsModel.activity(for: request, id: "agent.x")
        #expect(prompt.title == "Which one?")
        #expect(prompt.actions.map(\.id) == ["deny"])
    }

    @Test func longArgumentsCanOnlyBeDeniedHere() {
        let long = ApprovalRequest(runID: "r", tool: "send", arguments: String(repeating: "a", count: 400), risk: .external, reason: "")
        let prompt = AgentApprovalsModel.activity(for: long, id: "agent.y")
        #expect(prompt.actions.map(\.id) == ["deny"])
        #expect(prompt.detail?.contains("terminal") == true)
    }
}
