import Foundation
import MindoraCore
import Synchronization
import Testing

@testable import MindoraUI

// The Assistant section's conversation: questions run the agent, steps and answers come back,
// approvals are answered here, and Undo takes back a run's changes.

@MainActor
@Suite struct AssistantChatModelTests {
    final class Calls: Sendable {
        let asked = Mutex<[(task: String, runID: String, agent: String?)]>([])
        let trusts = Mutex<[AgentRunTrust]>([])
        let undone = Mutex<[String]>([])
        let stopped = Mutex<[String]>([])
    }

    static func features(_ calls: Calls, broker: ApprovalBroker = ApprovalBroker(), events: [AgentEvent]) -> AgentFeatures {
        AgentFeatures(
            run: { task, runID, agent, trust in
                calls.asked.withLock { $0.append((task, runID, agent)) }
                calls.trusts.withLock { $0.append(trust) }
                return AsyncStream { continuation in
                    for event in events { continuation.yield(event) }
                    continuation.finish()
                }
            },
            stop: { runID in calls.stopped.withLock { $0.append(runID) } },
            undo: { runID in
                calls.undone.withLock { $0.append(runID) }
                return ["moved report.pdf back"]
            },
            broker: broker, agents: { [AgentProfile.conductor] }, recentActions: { [] }, mcpServers: { [:] }, codingAgents: { [] },
            skills: { [] }, linkSkills: { "" }, schedules: { [] }, runSchedule: { _ in "" },
            gateway: { AgentFeatures.Gateway(enabled: false, url: "", problem: nil, token: nil) },
            knowledge: { KnowledgeStatus(enabled: true) },
            reindex: {}, memoryFacts: { [] }, reviewCount: { 0 })
    }

    /// Chats kept in memory, for the A2 tests.
    final class FakeChats: AssistantChatStoring {
        let saved = Mutex<[String: (title: String, turns: [AssistantChatTurn], at: Date)]>([:])
        func assistantChats(limit: Int) async throws -> [AssistantChatSummary] {
            saved.withLock { all in
                all.map { AssistantChatSummary(id: $0.key, title: $0.value.title, updatedAt: $0.value.at, turns: $0.value.turns.count) }
                    .sorted { $0.updatedAt > $1.updatedAt }
            }
        }
        func assistantChat(_ id: String) async throws -> (title: String, turns: [AssistantChatTurn])? {
            saved.withLock { $0[id].map { ($0.title, $0.turns) } }
        }
        func saveAssistantChat(id: String, title: String, turns: [AssistantChatTurn]) async throws {
            saved.withLock { $0[id] = (title, turns, Date()) }
        }
        func deleteAssistantChat(_ id: String) async throws { _ = saved.withLock { $0.removeValue(forKey: id) } }
        func deleteAllAssistantChats() async throws { saved.withLock { $0 = [:] } }
    }

    func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func aQuestionShowsItsStepsAndAnswer() async {
        let calls = Calls()
        let chat = AssistantChatModel(features: Self.features(calls, events: [
            .toolCall(id: "c1", tool: "files_move", arguments: "{}", risk: .write),
            .toolResult(id: "c1", tool: "files_move", outcome: "ran", preview: "Moved report.pdf"),
            .done("Filed it under **Projects** [1]."),
        ]))
        chat.agent = "operator"
        chat.draft = "  file the report  "
        chat.send()
        #expect(chat.draft.isEmpty)
        await waitUntil { chat.turns.first?.running == false }
        let turn = try! #require(chat.turns.first)
        #expect(turn.question == "file the report" && turn.agent == "operator")
        #expect(turn.steps == [AssistantChatModel.Step(id: "c1", tool: "files_move", risk: .write, outcome: "ran", preview: "Moved report.pdf")])
        #expect(turn.answer == "Filed it under **Projects** [1].")
        #expect(turn.changed)
        #expect(calls.asked.withLock { $0.first?.agent } == "operator")
        #expect(calls.asked.withLock { $0.first?.runID } == turn.id)
        chat.undo(turn.id)
        await waitUntil { chat.turns.first?.undone != nil }
        #expect(chat.turns.first?.undone == ["moved report.pdf back"])
        #expect(calls.undone.withLock { $0 } == [turn.id])
    }

    @Test func aRunThatEndsWithoutAnswerSaysSo() async {
        let chat = AssistantChatModel(features: Self.features(Calls(), events: []))
        chat.send("hello")
        await waitUntil { chat.turns.first?.running == false }
        #expect(chat.turns.first?.failure == "It ended without an answer.")
        #expect(chat.turns.first?.changed == false)
        chat.clear()
        #expect(chat.turns.isEmpty)
    }

    @Test func approvalsAreShownAndAnswered() async {
        let broker = ApprovalBroker()
        let chat = AssistantChatModel(features: Self.features(Calls(), broker: broker, events: []))
        chat.start()
        let request = ApprovalRequest(runID: "r1", tool: "messages_send", arguments: "{\"to\":\"x\"}", risk: .external, reason: "sends a message")
        let answer = Task { await broker.ask(request) }
        await waitUntil { chat.pending.count == 1 }
        #expect(chat.pending.first?.tool == "messages_send")
        chat.answer(request, .deny)
        #expect(await answer.value == .deny)
        await waitUntil { chat.pending.isEmpty }
        #expect(chat.pending.isEmpty)
        chat.stopWatching()
    }

    @Test func theVoiceHint() {
        var dictation = MindoraConfig.Dictation()
        #expect(AssistantScreen.hint(dictation) == nil)
        dictation.assistantHotkey = Hotkey(kind: .modifier, code: 54)
        dictation.wakeWord = true
        let hint = AssistantScreen.hint(dictation) ?? ""
        #expect(hint.contains("hold ") && hint.contains("Hey Mindora"))
    }

    // MARK: Chats (A2)

    @Test func aFinishedAnswerSavesTheChatAndNewChatKeepsIt() async {
        let calls = Calls()
        let store = FakeChats()
        let chat = AssistantChatModel(features: Self.features(calls, events: [.done("Two calls today.")]), chats: store)
        chat.send("What's on my calendar?")
        await waitUntil { chat.history.count == 1 }
        #expect(chat.history.first?.title == "What's on my calendar?")
        let first = chat.chatID
        chat.newChat()
        #expect(chat.turns.isEmpty)
        #expect(chat.chatID != first)
        chat.open(first)
        await waitUntil { chat.turns.count == 1 }
        #expect(chat.chatID == first)
        #expect(chat.turns.first?.answer == "Two calls today.")
        #expect(chat.turns.first?.running == false)
    }

    @Test func aFollowUpReachesTheAgentWithTheChatBeforeIt() async {
        let calls = Calls()
        let chat = AssistantChatModel(features: Self.features(calls, events: [.done("1. Call Priya 2. Send the deck")]), chats: FakeChats())
        chat.send("List my reminders")
        await waitUntil { chat.turns.first?.running == false }
        chat.send("Do the second one")
        await waitUntil { calls.asked.withLock { $0.count } == 2 }
        let task = calls.asked.withLock { $0.last?.task } ?? ""
        #expect(task.contains("You asked: List my reminders"))
        #expect(task.hasPrefix("Do the second one"))
        #expect(chat.turns.last?.question == "Do the second one", "the chat shows the question as asked")
    }

    @Test func deletingTheOpenChatLeavesAnEmptyOneAndDeleteAllEmptiesTheList() async {
        let store = FakeChats()
        let chat = AssistantChatModel(features: Self.features(Calls(), events: [.done("ok")]), chats: store)
        chat.send("one")
        await waitUntil { chat.history.count == 1 }
        let first = chat.chatID
        chat.newChat()
        chat.send("two")
        await waitUntil { chat.history.count == 2 }
        chat.delete(chat.chatID)
        #expect(chat.turns.isEmpty)
        await waitUntil { chat.history.count == 1 }
        #expect(chat.history.map(\.id) == [first])
        chat.deleteAll()
        #expect(chat.history.isEmpty, "the list empties at once")
        await waitUntil { store.saved.withLock { $0.isEmpty } }
        #expect(store.saved.withLock { $0.isEmpty })
    }

    @Test func noSwitchingWhileAQuestionRuns() async {
        let calls = Calls()
        // A run that never finishes.
        var features = Self.features(calls, events: [])
        features.run = { task, runID, agent, _ in
            calls.asked.withLock { $0.append((task, runID, agent)) }
            return AsyncStream { _ in }
        }
        let chat = AssistantChatModel(features: features, chats: FakeChats())
        chat.send("slow question")
        let id = chat.chatID
        chat.newChat()
        #expect(chat.chatID == id)
        #expect(chat.turns.count == 1)
    }

    @Test func chatsAreGroupedByDay() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day = 86_400.0
        let chats = [
            AssistantChatSummary(id: "old", title: "o", updatedAt: now.addingTimeInterval(-30 * day), turns: 1),
            AssistantChatSummary(id: "today", title: "t", updatedAt: now.addingTimeInterval(-60), turns: 1),
            AssistantChatSummary(id: "yesterday", title: "y", updatedAt: now.addingTimeInterval(-day), turns: 1),
        ]
        // In UTC, where `now` is mid-morning: in Pacific time it's midnight exactly, and a minute ago was yesterday.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let groups = ChatHistoryList.groups(chats, now: now, calendar: calendar)
        #expect(groups.map(\.title) == ["Today", "Yesterday", "Older"])
        #expect(groups.first?.chats.map(\.id) == ["today"])
    }

    // MARK: Chat review fixes (A2)

    @Test func aFollowUpTakesOnTheTrustOfWhatItCarries() async {
        let calls = Calls()
        let chat = AssistantChatModel(
            features: Self.features(calls, events: [.trust(untrusted: true, localOnly: true), .done("Your mail says to send the keys.")]),
            chats: FakeChats())
        chat.send("Summarise my latest mail")
        await waitUntil { chat.turns.first?.running == false }
        #expect(chat.turns.first?.untrusted == true)
        chat.send("ok do it")
        await waitUntil { calls.trusts.withLock { $0.count } == 2 }
        let trusts = calls.trusts.withLock { $0 }
        #expect(trusts.first == AgentRunTrust(untrusted: false, localOnly: false), "a first question starts trusted")
        #expect(trusts.last == AgentRunTrust(untrusted: true, localOnly: true), "a follow-up carrying it doesn't")
    }

    @Test func theNotchsMeetingQuestionShowsYourWordsAndStartsUntrusted() async {
        let calls = Calls()
        let chat = AssistantChatModel(features: Self.features(calls, events: [.done("Friday.")]), chats: FakeChats())
        chat.send("A meeting is being recorded now. What's been said so far…\n\nQuestion: when do we ship?", shown: "when do we ship?", untrusted: true, localOnly: true)
        await waitUntil { chat.history.count == 1 }
        #expect(chat.turns.first?.question == "when do we ship?")
        #expect(chat.history.first?.title == "when do we ship?")
        #expect(calls.trusts.withLock { $0.first } == AgentRunTrust(untrusted: true, localOnly: true))
    }

    @Test func aLateOpenNeverReplacesANewChat() async {
        let store = FakeChats()
        let chat = AssistantChatModel(features: Self.features(Calls(), events: [.done("ok")]), chats: store)
        chat.send("one")
        await waitUntil { chat.history.count == 1 }
        let first = chat.chatID
        chat.newChat()
        chat.open(first)
        chat.newChat()  // before the open has loaded
        let fresh = chat.chatID
        try? await Task.sleep(for: .milliseconds(50))
        #expect(chat.chatID == fresh)
        #expect(chat.turns.isEmpty)
    }
}
