import Foundation
import MindoraCore
import Observation

/// The Assistant section's conversation: each question runs the agent, and the answer comes back
/// with the steps it took. Calls waiting for your OK show here as well as in the notch; whichever
/// answers first counts. Each conversation is a chat, saved on this Mac as answers finish (A2):
/// start a new one, open an earlier one, delete them.
@MainActor
@Observable
public final class AssistantChatModel {
    /// One tool call in a turn.
    public struct Step: Identifiable, Equatable, Sendable {
        public var id: String
        public var tool: String
        public var risk: RiskClass
        /// "ran", "denied", "failed"; nil while it runs or waits.
        public var outcome: String?
        public var preview: String
    }

    /// One question and its answer.
    public struct Turn: Identifiable, Equatable, Sendable {
        public var id: String
        public var question: String
        public var agent: String?
        public var steps: [Step] = []
        public var answer: String?
        public var failure: String?
        public var running = true
        /// What Undo took back.
        public var undone: [String]?
        /// Untrusted text reached its run; it had to stay on this Mac (A2 review: carried on).
        public var untrusted = false
        public var localOnly = false

        /// It changed something you can undo.
        public var changed: Bool { steps.contains { $0.outcome == "ran" && $0.risk != .read } }
    }

    public private(set) var turns: [Turn] = []
    /// Calls and questions waiting for your answer.
    public private(set) var pending: [ApprovalRequest] = []
    public private(set) var agents: [AgentProfile] = []
    /// The agent the next question goes to; nil: the conductor.
    public var agent: String?
    public var draft = ""

    /// The open chat (A2).
    public private(set) var chatID = UUID().uuidString
    /// Saved chats, newest first.
    public private(set) var history: [AssistantChatSummary] = []

    @ObservationIgnored private let features: AgentFeatures
    @ObservationIgnored private let chats: (any AssistantChatStoring)?
    @ObservationIgnored private var watching: Task<Void, Never>?
    @ObservationIgnored private var runs: [String: Task<Void, Never>] = [:]
    /// Turns of chats left this session, so the notch can still show an answer after you switch.
    @ObservationIgnored private var departed: [String: Turn] = [:]
    /// Their order, oldest first, so the oldest go when there are too many (review fix).
    @ObservationIgnored private var departedOrder: [String] = []
    /// The latest open, new chat or delete: a slower open that finishes after one of them is dropped.
    @ObservationIgnored private var openRequest = 0
    /// Chats deleted this session, and Delete All's count: a save already on its way for one of them
    /// mustn't bring it back.
    @ObservationIgnored private var deletedChats: Set<String> = []
    @ObservationIgnored private var deleteAllCount = 0

    public init(features: AgentFeatures, chats: (any AssistantChatStoring)? = nil) {
        self.features = features
        self.chats = chats
    }

    public var isRunning: Bool { turns.contains(where: \.running) }

    /// Follows the approvals and loads your agents.
    public func start() {
        guard watching == nil else { return }
        let features = features
        watching = Task { [weak self] in
            for await requests in await features.broker.changes() {
                self?.pending = requests
            }
        }
        Task { [weak self] in
            let agents = await features.agents()
            self?.agents = agents
        }
        Task { await refreshHistory() }
    }

    public func stopWatching() {
        watching?.cancel()
        watching = nil
    }

    /// Asks `text` (or the draft) and returns the new turn's ID; nil when there was nothing to ask.
    /// - Parameters:
    ///   - shown: what the chat shows and saves as the question, when `text` is a longer task (the
    ///     notch's question with its meeting or file around it).
    ///   - untrusted: the task carries text from outside (a meeting's transcript).
    ///   - localOnly: the task carries what must stay on this Mac (a meeting's transcript).
    @discardableResult
    public func send(_ text: String? = nil, shown: String? = nil, untrusted: Bool = false, localOnly: Bool = false) -> String? {
        let question = (text ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return nil }
        if text == nil { draft = "" }
        let id = UUID().uuidString
        // The chat's last few answers go with it, so a follow-up makes sense (A2), and their trust:
        // an answer that read untrusted text, or stayed local, makes this run do the same (review fix).
        let task = AssistantChats.task(question, earlier: turns.map(Self.saved))
        let trust = AssistantChats.trust(carrying: task.carried, untrusted: untrusted, localOnly: localOnly)
        var turn = Turn(id: id, question: shown ?? question, agent: agent)
        turn.untrusted = trust.untrusted
        turn.localOnly = trust.localOnly
        turns.append(turn)
        let (features, agent, text) = (features, agent, task.text)
        runs[id] = Task { [weak self] in
            for await event in await features.run(text, id, agent, trust) {
                self?.apply(event, to: id)
            }
            self?.finished(id)
        }
        return id
    }

    func apply(_ event: AgentEvent, to id: String) {
        guard let index = turns.firstIndex(where: { $0.id == id }) else { return }
        switch event {
        case .toolCall(let callID, let tool, _, let risk):
            turns[index].steps.append(Step(id: callID, tool: tool, risk: risk, outcome: nil, preview: ""))
        case .toolResult(let callID, _, let outcome, let preview):
            if let step = turns[index].steps.firstIndex(where: { $0.id == callID }) {
                turns[index].steps[step].outcome = outcome
                turns[index].steps[step].preview = preview
            }
        case .done(let text):
            turns[index].answer = text
            turns[index].running = false
            save()
        case .failed(let reason):
            turns[index].failure = reason
            turns[index].running = false
            save()
        case .trust(let untrusted, let localOnly):
            turns[index].untrusted = turns[index].untrusted || untrusted
            turns[index].localOnly = turns[index].localOnly || localOnly
        case .text, .approvalNeeded:
            break
        }
    }

    private func finished(_ id: String) {
        runs[id] = nil
        guard let index = turns.firstIndex(where: { $0.id == id }), turns[index].running else { return }
        turns[index].running = false
        if turns[index].answer == nil, turns[index].failure == nil { turns[index].failure = "It ended without an answer." }
        save()
    }

    /// Stops a running question.
    public func stop(_ id: String) {
        let features = features
        Task { await features.stop(id) }
    }

    /// Takes back what a finished question changed.
    public func undo(_ id: String) {
        Feedback.commit(.decided)
        let features = features
        Task { [weak self] in
            let undone = await features.undo(id)
            guard let self, let index = self.turns.firstIndex(where: { $0.id == id }) else { return }
            self.turns[index].undone = undone
            self.save()
        }
    }

    /// Answers a call or question waiting for you.
    public func answer(_ request: ApprovalRequest, _ answer: ApprovalAnswer) {
        // Allow and Always Allow are decisions; denying isn't celebrated (B1, rule 4).
        if answer != .deny { Feedback.commit(.decided) }
        let broker = features.broker
        Task { _ = await broker.answer(request.id, answer) }
    }

    public func clear() {
        turns.removeAll { !$0.running }
    }

    // MARK: Chats (A2)

    /// A turn by its ID: the open chat's, or one from a chat left this session (the notch's answer).
    public func turn(_ id: String) -> Turn? {
        turns.first { $0.id == id } ?? departed[id]
    }

    /// An empty chat; the one left stays in the list. Not while a question runs.
    public func newChat() {
        guard !isRunning else { return }
        openRequest += 1
        leave()
        chatID = UUID().uuidString
    }

    /// Opens a saved chat. Not while a question runs; dropped if you start a new chat, open another
    /// or delete it before it has loaded (review fix).
    public func open(_ id: String) {
        guard !isRunning, id != chatID, let chats else { return }
        openRequest += 1
        let request = openRequest
        Task { [weak self] in
            guard let saved = try? await chats.assistantChat(id), let self, !self.isRunning, self.openRequest == request,
                !self.deletedChats.contains(id)
            else { return }
            self.leave()
            self.chatID = id
            self.turns = saved.turns.map(Self.turn)
        }
    }

    /// Deletes a saved chat; the open one leaves an empty chat.
    public func delete(_ id: String) {
        openRequest += 1
        if id == chatID {
            guard !isRunning else { return }
            leave()
            chatID = UUID().uuidString
        }
        history.removeAll { $0.id == id }
        deletedChats.insert(id)
        guard let chats else { return }
        Task { [weak self] in
            try? await chats.deleteAssistantChat(id)
            await self?.refreshHistory()
        }
    }

    /// Deletes every saved chat and leaves an empty one.
    public func deleteAll() {
        guard !isRunning else { return }
        openRequest += 1
        leave()
        chatID = UUID().uuidString
        history = []
        deleteAllCount += 1
        guard let chats else { return }
        Task { [weak self] in
            try? await chats.deleteAllAssistantChats()
            await self?.refreshHistory()
        }
    }

    /// Keeps the open chat's turns for `turn(_:)`, then empties it.
    private func leave() {
        for turn in turns {
            if departed.updateValue(turn, forKey: turn.id) == nil { departedOrder.append(turn.id) }
        }
        // The oldest go first, so the turn the notch shows (just left) stays (review fix).
        while departedOrder.count > Self.departedLimit {
            departed[departedOrder.removeFirst()] = nil
        }
        turns = []
    }

    static let departedLimit = 40

    /// Saves the open chat (a finished answer, a failure, an Undo).
    private func save() {
        guard let chats, let first = turns.first else { return }
        let (id, title, saved) = (chatID, AssistantChats.title(first.question), turns.filter { !$0.running }.map(Self.saved))
        let generation = deleteAllCount
        Task { [weak self] in
            // Deleted meanwhile: not saved again (checked on this actor, before the write is queued).
            guard let self, !self.deletedChats.contains(id), self.deleteAllCount == generation else { return }
            try? await chats.saveAssistantChat(id: id, title: title, turns: saved)
            await self.refreshHistory()
        }
    }

    private func refreshHistory() async {
        guard let chats, let list = try? await chats.assistantChats(limit: 200) else { return }
        history = list
    }

    static func saved(_ turn: Turn) -> AssistantChatTurn {
        AssistantChatTurn(
            id: turn.id, question: turn.question, agent: turn.agent, answer: turn.answer, failure: turn.failure,
            steps: turn.steps.map { AssistantChatStep(id: $0.id, tool: $0.tool, risk: $0.risk.rawValue, outcome: $0.outcome, preview: $0.preview) },
            undone: turn.undone, untrusted: turn.untrusted, localOnly: turn.localOnly)
    }

    static func turn(_ saved: AssistantChatTurn) -> Turn {
        var turn = Turn(
            id: saved.id, question: saved.question, agent: saved.agent,
            steps: saved.steps.map { Step(id: $0.id, tool: $0.tool, risk: RiskClass(rawValue: $0.risk) ?? .read, outcome: $0.outcome, preview: $0.preview) },
            answer: saved.answer, failure: saved.failure ?? (saved.answer == nil ? "It ended without an answer." : nil), running: false,
            undone: saved.undone)
        // Unknown (a chat saved before these were kept) counts as both, to be safe.
        turn.untrusted = saved.untrusted ?? true
        turn.localOnly = saved.localOnly ?? true
        return turn
    }
}
