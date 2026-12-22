import Foundation
import GRDB
import Testing

@testable import MindoraCore

/// A2: the Assistant's chats in the store, and what a follow-up carries.
@Suite struct AssistantChatStoreTests {
    @Test func chatsAreSavedListedNewestFirstAndDeleted() async throws {
        let store = try Store.inMemory()
        let first = [AssistantChatTurn(id: "t1", question: "What's on my calendar?", answer: "Two calls.",
                                       steps: [AssistantChatStep(id: "c1", tool: "calendar_events", risk: "read", outcome: "ran", preview: "2 events")])]
        try await store.saveAssistantChat(id: "a", title: "What's on my calendar?", turns: first)
        try await Task.sleep(for: .milliseconds(5))
        try await store.saveAssistantChat(id: "b", title: "Move the report", turns: [AssistantChatTurn(id: "t2", question: "Move the report")])
        var list = try await store.assistantChats(limit: 10)
        #expect(list.map(\.id) == ["b", "a"])
        #expect(list.last?.turns == 1)
        let loaded = try #require(try await store.assistantChat("a"))
        #expect(loaded.title == "What's on my calendar?")
        #expect(loaded.turns == first)
        // Saved again: replaced, and first in the list.
        try await Task.sleep(for: .milliseconds(5))
        try await store.saveAssistantChat(id: "a", title: "What's on my calendar?", turns: first + first.map { var t = $0; t.id = "t3"; return t })
        list = try await store.assistantChats(limit: 10)
        #expect(list.map(\.id) == ["a", "b"])
        #expect(list.first?.turns == 2)
        try await store.deleteAssistantChat("a")
        #expect(try await store.assistantChats(limit: 10).map(\.id) == ["b"])
        #expect(try await store.assistantChat("a") == nil)
        try await store.deleteAllAssistantChats()
        #expect(try await store.assistantChats(limit: 10).isEmpty)
    }

    @Test func aTitleIsTheFirstQuestionOnOneShortLine() {
        #expect(AssistantChats.title("  Summarise my notes  ") == "Summarise my notes")
        #expect(AssistantChats.title("First line\nsecond line") == "First line")
        let long = AssistantChats.title(String(repeating: "word ", count: 30))
        #expect(long.count <= 60)
        #expect(long.hasSuffix("…"))
    }

    @Test func aFollowUpCarriesTheChatsLastAnswers() {
        #expect(AssistantChats.task("Hello", earlier: []).text == "Hello")
        let earlier = [
            AssistantChatTurn(id: "1", question: "List my open reminders", answer: "1. Call Priya 2. Send the deck"),
            AssistantChatTurn(id: "2", question: "Still running", answer: nil),
        ]
        let task = AssistantChats.task("Do the second one", earlier: earlier)
        #expect(task.text.hasPrefix("Do the second one\n\nFor context, earlier in this chat:"))
        #expect(task.text.contains("You asked: List my open reminders\nMindora answered: 1. Call Priya 2. Send the deck"))
        #expect(!task.text.contains("Still running"), "unfinished turns aren't carried")
        #expect(task.carried.map(\.id) == ["1"])
        // The question stays first, so "@agent" still names an agent and "@Priya said…" stays a
        // sentence: the service decides (review fix).
        #expect(AssistantChats.task("@researcher and the second?", earlier: earlier).text.hasPrefix("@researcher and the second?\n\n"))
        #expect(AssistantChats.task("@Priya said Friday, is that on my calendar?", earlier: earlier).text.hasPrefix("@Priya said Friday"))
        // Long chats keep only the newest turns, within the limit.
        let many = (0..<20).map { AssistantChatTurn(id: "\($0)", question: "q\($0)", answer: String(repeating: "a", count: 900)) }
        let capped = AssistantChats.task("next", earlier: many).text
        #expect(capped.count < AssistantChats.contextLimit + 200)
        #expect(capped.contains("q19"))
        #expect(!capped.contains("You asked: q0\n"))
    }

    @Test func oneLongTurnDoesntDropTheRest() {
        // A huge question (a meeting's transcript) is cut, and the turns around it still go (review fix).
        let earlier = [
            AssistantChatTurn(id: "1", question: "What did Raj promise?", answer: "The deck by Friday."),
            AssistantChatTurn(id: "2", question: String(repeating: "transcript ", count: 2_000), answer: String(repeating: "b", count: 5_000)),
        ]
        let task = AssistantChats.task("and when?", earlier: earlier)
        #expect(task.text.contains("What did Raj promise?"))
        #expect(task.text.count < AssistantChats.contextLimit + 200)
    }

    @Test func carriedTurnsDecideTheRunsTrust() {
        let safe = AssistantChatTurn(id: "1", question: "q", answer: "a", untrusted: false, localOnly: false)
        let read = AssistantChatTurn(id: "2", question: "q", answer: "a", untrusted: true, localOnly: false)
        let local = AssistantChatTurn(id: "3", question: "q", answer: "a", untrusted: false, localOnly: true)
        let old = AssistantChatTurn(id: "4", question: "q", answer: "a", untrusted: nil, localOnly: nil)
        #expect(AssistantChats.trust(carrying: []) == AgentRunTrust())
        #expect(AssistantChats.trust(carrying: [safe]) == AgentRunTrust())
        #expect(AssistantChats.trust(carrying: [safe, read]) == AgentRunTrust(untrusted: true, localOnly: false))
        #expect(AssistantChats.trust(carrying: [local]) == AgentRunTrust(untrusted: false, localOnly: true))
        #expect(AssistantChats.trust(carrying: [old]) == AgentRunTrust(untrusted: true, localOnly: true), "unknown counts as both")
        #expect(AssistantChats.trust(carrying: [], untrusted: true).untrusted)
        #expect(AssistantChats.trust(carrying: [], localOnly: true).localOnly, "a meeting's transcript stays local")
    }

    @Test func aChatThatCantBeReadDoesntOpenEmpty() async throws {
        let store = try Store.inMemory()
        try await store.saveAssistantChat(id: "a", title: "t", turns: [AssistantChatTurn(id: "1", question: "q", answer: "a")])
        try await store.writer.write { db in try db.execute(sql: "UPDATE assistant_chat SET turns = '{not json' WHERE id = 'a'") }
        #expect(try await store.assistantChat("a") == nil)
    }
}
