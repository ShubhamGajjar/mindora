import Foundation
import MindoraCore
import Testing
@testable import MindoraUI

/// D3: the shared parts read the same wherever they appear.
@MainActor
struct SharedPartsTests {
    @Test func theModelLineNamesTheJobsModelAndWhereItRuns() {
        #expect(ModelLine.text(for: nil) == "Automatic: the best model on this Mac")
        #expect(ModelLine.text(for: ModelChoice(provider: .ollama, model: "qwen3.5:4b")) == "qwen3.5:4b on Ollama")
        #expect(ModelLine.text(for: ModelChoice(provider: .lmStudio, model: "gemma")) == "gemma on LM Studio")
    }

    @Test func aCaptureProblemReadsAsTheSharedBanner() {
        for problem in [CaptureProblem.callSilent, .microphoneLost(reason: "gone"), .notSaving(track: .me, reason: "disk full")] {
            let banner = Banner(title: problem.bannerTitle, detail: problem.stillWorks, actionTitle: problem.fix.title, action: {})
            #expect(!banner.title.isEmpty && banner.detail?.isEmpty == false && banner.actionTitle?.isEmpty == false)
        }
    }
}

/// D7: the hub's tabs follow the Notch section's switches.
@MainActor
struct HubTabsTests {
    @Test func meetingWhileRecordingThenHomeAndShelfWhereOn() {
        // Meeting is always there (N1): the recording, or Record and today's calls.
        #expect(HubTab.visible(home: true, shelf: true) == [.meeting, .home, .shelf])
        #expect(HubTab.visible(home: false, shelf: true) == [.meeting, .shelf])
        #expect(HubTab.visible(home: true, shelf: false) == [.meeting, .home])
        #expect(HubTab.visible(home: false, shelf: false) == [.meeting, .home], "Home stays when both are off")
    }

    @Test func bothOffInTheFileKeepsHome() throws {
        let shell = try JSONDecoder().decode(MindoraConfig.Shell.self, from: Data(#"{"hubHome": false, "hubShelf": false}"#.utf8))
        #expect(shell.hubHome && !shell.hubShelf)
    }
}

/// D8: the activity log's colours, and the menu's waiting list.
@MainActor
struct ActivityAndMenuTests {
    private func action(_ risk: RiskClass, _ outcome: String) -> StoredAgentAction {
        let json = #"{"id":1,"runID":"r","at":0,"tool":"note_write","risk":"\#(risk.rawValue)","arguments":"{}","outcome":"\#(outcome)","preview":""}"#
        return try! JSONDecoder().decode(StoredAgentAction.self, from: Data(json.utf8))
    }

    @Test func readsChangesAndDenialsReadDifferently() {
        #expect(ActivityRow.kind(of: action(.read, "ran")) == .read)
        #expect(ActivityRow.kind(of: action(.write, "ran")) == .change)
        #expect(ActivityRow.kind(of: action(.external, "denied")) == .denied)
        #expect(ActivityRow.kind(of: action(.write, "failed")) == .failed)
        #expect(ActivityRow.kind(of: action(.write, "undone")) == .read, "put back: nothing changed now")
    }

    @Test func theMenuFollowsTheBrokersWaitingCalls() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-menu-\(UUID().uuidString)")
        let menu = MenuBarModel(config: try ConfigStore(url: folder.appending(path: "config.json")), autocomplete: nil)
        let broker = ApprovalBroker()
        menu.follow(broker)
        let request = ApprovalRequest(runID: "r", tool: "reminders_add", arguments: "{}", risk: .write, reason: "")
        let answer = Task { await broker.ask(request) }
        for _ in 0..<200 where menu.waiting.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(menu.waiting.map(\.tool) == ["reminders_add"])
        await broker.answer(request.id, .deny)
        _ = await answer.value
        for _ in 0..<200 where !menu.waiting.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(menu.waiting.isEmpty)
    }
}

/// The sidebar's memory line measures models against the GPU's budget, not the whole memory.
@MainActor
struct ModelMemoryBudgetTests {
    @Test func theBudgetIsBelowTheMacsMemory() {
        let physical = Int64(ProcessInfo.processInfo.physicalMemory)
        #expect(AssistantStatus.modelMemoryBudget > 0)
        #expect(AssistantStatus.modelMemoryBudget < physical, "Apple silicon keeps some memory back from the GPU")
    }
}
