import Foundation
import MindoraCore
import Observation

/// The agent's approvals in the notch (M4.1; the six-state design's approval state): each call
/// waiting for your OK is a prompt with Deny and Allow. The terminal can answer the same request;
/// whichever answers first counts, and the prompt goes.
@MainActor
@Observable
public final class AgentApprovalsModel {
    @ObservationIgnored private let broker: ApprovalBroker
    @ObservationIgnored private weak var shell: ShellModel?
    @ObservationIgnored private var watching: Task<Void, Never>?
    /// The requests waiting now, oldest first.
    public private(set) var pending: [ApprovalRequest] = []
    /// The prompts the notch shows: activity id → request id. The activity's id is a token of its
    /// own, never the request's id, which is what answers it (review fix: `shell.status` lists
    /// activities, so any process could read the id and approve).
    @ObservationIgnored private var shown: [String: String] = [:]

    public static let prefix = "agent."

    public init(broker: ApprovalBroker, shell: ShellModel?) {
        self.broker = broker
        self.shell = shell
    }

    public func start() {
        guard watching == nil else { return }
        let broker = broker
        watching = Task { [weak self] in
            for await requests in await broker.changes() {
                self?.show(requests)
            }
        }
    }

    public func stop() {
        watching?.cancel()
        watching = nil
    }

    private func show(_ requests: [ApprovalRequest]) {
        pending = requests
        let waiting = Set(requests.map(\.id))
        for (activity, request) in shown where !waiting.contains(request) {
            shell?.remove(activity)
            shown[activity] = nil
        }
        let showing = Set(shown.values)
        for request in requests where !showing.contains(request.id) {
            let activity = Self.prefix + UUID().uuidString
            shown[activity] = request.id
            shell?.set(Self.activity(for: request, id: activity))
        }
    }

    /// The most of a call's arguments the notch shows. Longer ones can only be denied here: Allow
    /// is for what you can read in full (review fix: the end of a long call was cut off).
    static let argumentLimit = 160

    /// The notch prompt for `request`.
    static func activity(for request: ApprovalRequest, id: String) -> Activity {
        switch request.kind {
        case .toolCall where request.arguments.count > argumentLimit:
            Activity(
                id: id, kind: .approval, title: "Allow \(request.tool)?", detail: "Too long to show here: see it in the terminal",
                symbol: "hand.raised.fill", actions: [ActivityAction(id: "deny", title: "Deny")], badge: "Needs your OK")
        case .toolCall:
            Activity(
                id: id, kind: .approval, title: "Allow \(request.tool)?", detail: request.arguments, symbol: "hand.raised.fill",
                // No "Always" here: the notch can't show the whole call, and a grant that outlasts a
                // restart is made in the Assistant's card, which does (A1 review).
                actions: [ActivityAction(id: "deny", title: "Deny"), ActivityAction(id: "once", title: "Allow", isPrimary: true)],
                badge: request.risk == .read ? "Agent" : "Needs your OK")
        case .question:
            // Typing an answer needs the terminal; here you can only let it go unanswered.
            Activity(
                id: id, kind: .approval, title: request.question ?? "Mindora asks", detail: "Answer in the terminal",
                symbol: "questionmark.bubble.fill", actions: [ActivityAction(id: "deny", title: "Skip")], badge: "Agent")
        }
    }

    /// Answers a notch button. False when `activityID` isn't one of the agent's prompts.
    @discardableResult
    public func handle(_ activityID: String, _ action: String) -> Bool {
        guard activityID.hasPrefix(Self.prefix) else { return false }
        guard let id = shown[activityID] else { return true }
        let answer: ApprovalAnswer = switch action {
        case "once": .once
        case "session": .session
        default: .deny
        }
        let broker = broker
        Task { await broker.answer(id, answer) }
        return true
    }
}
