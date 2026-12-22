import Foundation
import MindoraCore

/// Mindora's one status (B2, BShell): what the sidebar's status well, the menu bar menu's status
/// block and Today's Now all say, worked out in one place so they never disagree. The mark carries
/// the state; the word and line say it; the tone colours the word.
public struct MindoraStatus: Equatable, Sendable {
    public enum Tone: Equatable, Sendable {
        /// Ready, dictating, thinking: plain text.
        case calm
        /// A meeting records: the time counts up.
        case recording
        /// Something waits on you or went wrong: amber, and an amber ring around the still mark.
        case attention
    }

    /// The one action that matters, by the shell activity's action id (Stop, Resume, Record).
    public struct Action: Equatable, Sendable {
        public var activityID: String
        public var actionID: String
        public var title: String
    }

    public var mark: MindoraMarkState
    /// "Recording", "Ready", "Dictating", "Waiting for you".
    public var word: String
    /// "Launch review", "Local only · listening for calls".
    public var line: String
    /// A running time, shown after the line ("Launch review · 12:04").
    public var since: Date?
    public var tone: Tone
    public var action: Action?

    /// The line with its running time at `now`: "Launch review · 12:04".
    public func line(at now: Date) -> String {
        guard let since else { return line }
        let time = RecordingBadge.elapsed(from: since, to: now)
        return line.isEmpty ? time : "\(line) · \(time)"
    }

    /// What's going on, most important first: a recording, dictation or a spoken answer, something
    /// waiting for you, a call asking to be recorded, a summary being written, the Assistant at
    /// work, a problem, then Ready.
    public static func derive(
        activities: [Activity], dictation: DictationPhase = .idle, voice: VoiceAssistantState = .idle, assistantRunning: Bool = false,
        routing: RoutingMode, listeningForCalls: Bool, problem: String? = nil
    ) -> MindoraStatus {
        func primary(_ activity: Activity) -> Action? {
            activity.actions.first(where: \.isPrimary).map { Action(activityID: activity.id, actionID: $0.id, title: $0.title) }
        }
        if let meeting = activities.first(where: { $0.id == "meeting" && $0.kind == .recording }) {
            let title = meeting.title == "Paused" ? (meeting.badge ?? "Recording") : meeting.title
            if meeting.started == nil {
                return MindoraStatus(mark: .muted, word: "Paused", line: title, tone: .calm, action: primary(meeting))
            }
            if let warning = meeting.warning {
                return MindoraStatus(mark: .recording, word: "Recording", line: warning, since: meeting.started, tone: .attention, action: primary(meeting))
            }
            return MindoraStatus(mark: .recording, word: "Recording", line: title, since: meeting.started, tone: .recording, action: primary(meeting))
        }
        switch dictation {
        case .listening(let live):
            return MindoraStatus(mark: .listening, word: "Dictating", line: live.language.isEmpty ? "Listening…" : "Listening · \(live.language)", tone: .calm)
        case .finishing:
            return MindoraStatus(mark: .thinking, word: "Dictating", line: "Tidying…", tone: .calm)
        default: break
        }
        switch voice {
        case .thinking: return MindoraStatus(mark: .thinking, word: "Thinking…", line: "Ask Mindora", tone: .calm)
        case .speaking: return MindoraStatus(mark: .speaking, word: "Speaking", line: "Ask Mindora", tone: .calm)
        default: break
        }
        let approvals = activities.filter { $0.kind == .approval && !$0.id.hasPrefix("call.") }
        if let first = approvals.first {
            let more = approvals.count > 1 ? " and \(approvals.count - 1) more" : ""
            return MindoraStatus(mark: .idle, word: "Waiting for you", line: first.title + more, tone: .attention)
        }
        if let call = activities.first(where: { $0.kind == .approval && $0.id.hasPrefix("call.") }) {
            let app = call.detail?.components(separatedBy: " · ").first ?? "A call"
            return MindoraStatus(mark: .idle, word: "\(app) call", line: "Record it?", tone: .calm, action: primary(call))
        }
        if let summary = activities.first(where: { $0.id == "meeting" && $0.kind == .summarizing }) {
            return MindoraStatus(mark: .thinking, word: summary.title, line: "Your last meeting", tone: .calm)
        }
        if assistantRunning {
            return MindoraStatus(mark: .thinking, word: "Thinking…", line: "Assistant", tone: .calm)
        }
        if let problem {
            return MindoraStatus(mark: .idle, word: "Needs a look", line: problem, tone: .attention)
        }
        let line = listeningForCalls ? "\(routing.displayName) · listening for calls" : routing.displayName
        return MindoraStatus(mark: .idle, word: "Ready", line: line, tone: .calm)
    }

    /// For VoiceOver: "Mindora, recording. Launch review, 12:04."
    public func accessibilityLabel(at now: Date) -> String {
        "\(mark.accessibilityDescription). \(word). \(line(at: now))."
    }
}
