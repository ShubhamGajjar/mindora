import AppKit
import Foundation
import MindoraCore
import Observation
import SwiftUI

/// What the notch shows for dictation (M2.1): it follows the controller's phases.
@Observable
public final class DictationHUDModel {
    public private(set) var phase = DictationPhase.idle
    /// The voice assistant's answer (M5.1): shown once dictation's own strip is gone.
    public private(set) var assistant = VoiceAssistantState.idle
    /// Called when the HUD appears or goes, so the notch can resize its panel.
    var onVisibilityChange: (() -> Void)?
    private var following: Task<Void, Never>?
    private var followingAssistant: Task<Void, Never>?

    public init() {}

    public var isVisible: Bool { phase.isVisible || assistant != .idle }

    /// The assistant is what's shown: dictation is idle (or only finishing the question).
    var showsAssistant: Bool {
        guard assistant != .idle else { return false }
        switch phase {
        case .idle, .finishing: return true
        default: return false
        }
    }

    public func follow(_ controller: DictationController) {
        following?.cancel()
        following = Task { [weak self] in
            for await phase in await controller.phases() {
                guard let self else { return }
                let wasVisible = self.isVisible
                self.phase = phase
                if wasVisible != self.isVisible { self.onVisibilityChange?() }
            }
        }
    }

    /// Follows the voice assistant's states (M5.1).
    public func follow(assistant voice: VoiceAssistant) {
        followingAssistant?.cancel()
        followingAssistant = Task { [weak self] in
            for await state in await voice.states() {
                guard let self else { return }
                self.show(assistant: state)
            }
        }
    }

    /// For previews and tests.
    public func show(assistant state: VoiceAssistantState) {
        let wasVisible = isVisible
        assistant = state
        if wasVisible != isVisible { onVisibilityChange?() }
    }

    /// For previews and tests.
    public func show(_ phase: DictationPhase) {
        let wasVisible = isVisible
        self.phase = phase
        if wasVisible != isVisible { onVisibilityChange?() }
    }

    // MARK: What to draw

    var markState: MindoraMarkState {
        if showsAssistant {
            switch assistant {
            case .thinking: return .thinking
            case .speaking: return .speaking
            case .answered: return .success
            case .failed: return .muted
            case .idle: return .idle
            }
        }
        return switch phase {
        case .idle: .idle
        case .listening: .listening
        case .finishing: .thinking
        case .typed, .saved: .success
        case .copied: .idle
        case .cancelled: .muted
        }
    }

    var level: Double {
        if showsAssistant { return 0 }
        if case .listening(let live) = phase { return live.level }
        return 0
    }

    /// The pill in the right ear: the language, "Command" or "Voice note".
    var pill: String? {
        if showsAssistant { return "Mindora" }
        return switch phase {
        case .listening(let live), .finishing(let live): live.language
        default: nil
        }
    }

    /// The big line: the words so far, or the result.
    var text: String {
        if showsAssistant {
            switch assistant {
            case .thinking(let heard): return Self.tail(heard)
            case .speaking(_, let answer), .answered(_, let answer): return Self.tail(answer, limit: 140)
            case .failed(_, let reason): return Self.tail(reason, limit: 140)
            case .idle: return ""
            }
        }
        return switch phase {
        case .idle: ""
        case .listening(let live), .finishing(let live):
            live.text.isEmpty ? (live.kind == .command ? "Say what to do…" : live.kind == .assistant ? "Ask Mindora…" : "Listening…") : Self.tail(live.text)
        case .typed(let text, _), .saved(let text, _), .copied(let text, _): Self.tail(text)
        case .cancelled(let reason): reason
        }
    }

    /// Whether `text` is the speaker's words (bright) or a placeholder or message (dim).
    var textIsWords: Bool {
        if showsAssistant {
            if case .failed = assistant { return false }
            return true
        }
        return switch phase {
        case .listening(let live), .finishing(let live): !live.text.isEmpty
        case .typed, .saved, .copied: true
        default: false
        }
    }

    /// The small line under it.
    var hint: String {
        if showsAssistant {
            switch assistant {
            case .thinking: return "Thinking…"
            case .speaking: return "Speaking · press the hotkey to stop"
            case .answered(let heard, _): return "You asked: " + Self.tail(heard, limit: 60)
            case .failed: return "Didn't finish"
            case .idle: return ""
            }
        }
        return switch phase {
        case .idle: ""
        case .listening(let live), .finishing(let live): live.hint
        case .typed(_, let app): app.map { "Typed in \($0)" } ?? "Typed"
        case .saved(_, let place): "Saved to \(place)"
        case .copied(_, let reason): reason
        case .cancelled: "Nothing was typed"
        }
    }

    var hintColor: Color {
        if showsAssistant, case .failed = assistant { return Brand.needsApproval }
        if showsAssistant { return .white.opacity(0.55) }
        return switch phase {
        case .typed, .saved: Brand.success
        case .copied: Brand.needsApproval
        default: .white.opacity(0.55)
        }
    }

    /// The end of a long dictation, which is what you're saying now.
    static func tail(_ text: String, limit: Int = 90) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        guard flat.count > limit else { return flat }
        let end = String(flat.suffix(limit - 1))
        // From a word start when there's a space in it; a long URL or text without spaces (CJK)
        // keeps its last characters instead of showing only "…" (Q2).
        let words = end.contains(" ") ? String(end.drop { $0 != " " }) : end
        return "…" + words.trimmingCharacters(in: .whitespaces)
    }
}

/// The dictation strip under the notch (the design's state 3): the mark in the left ear, the
/// language pill in the right, the words in the middle and a hint below. Click-through.
struct DictationNotchView: View {
    let hud: DictationHUDModel
    let notchWidth: Double
    let notchHeight: Double
    /// Off inside `NotchView`, which draws one black shape for every scene so they morph.
    var drawsBackground = true

    static let size = (width: 400.0, height: 98.0)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The ears: either side of the camera, at menu-bar height.
            HStack(spacing: 0) {
                MindoraMark(state: hud.markState, level: .constant(hud.level))
                    .frame(width: 20, height: 20)
                    .padding(.leading, 22)
                Spacer(minLength: notchWidth)
                if let pill = hud.pill {
                    Text(pill)
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .overlay(Capsule().strokeBorder(.white.opacity(0.35)))
                        .padding(.trailing, 16)
                        .accessibilityLabel("Language: \(pill)")
                }
            }
            .frame(height: notchHeight)
            VStack(alignment: .leading, spacing: 3) {
                Text(hud.text)
                    .font(.system(size: 15, weight: hud.textIsWords ? .semibold : .regular))
                    .foregroundStyle(hud.textIsWords ? Color.white : .white.opacity(0.6))
                    .lineLimit(2)
                    .truncationMode(.head)
                    .contentTransition(.opacity)
                Text(hud.hint)
                    .font(.system(size: 11))
                    .foregroundStyle(hud.hintColor)
                    .lineLimit(1)
            }
            .padding(.horizontal, 22)
            .padding(.top, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 0)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(UnevenRoundedRectangle(bottomLeadingRadius: 22, bottomTrailingRadius: 22).fill(drawsBackground ? .black : .clear))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Dictation: \(hud.text). \(hud.hint)")
    }
}

/// The same in the pill, for screens without a notch or while another notch app runs.
struct DictationPillView: View {
    let hud: DictationHUDModel

    static let size = (width: 420.0, height: 30.0)

    var body: some View {
        HStack(spacing: 8) {
            MindoraMark(state: hud.markState, level: .constant(hud.level)).frame(width: 16, height: 16)
            Text(hud.text)
                .fontWeight(hud.textIsWords ? .semibold : .regular)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer(minLength: 4)
            if let pill = hud.pill {
                Text(pill).font(.system(size: 10, weight: .semibold)).padding(.horizontal, 6).padding(.vertical, 1)
                    .overlay(Capsule().strokeBorder(.white.opacity(0.35)))
            } else {
                Text(hud.hint).foregroundStyle(hud.hintColor).lineLimit(1)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Capsule().fill(.black.opacity(0.88)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.15)))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }
}

extension DictationHUDModel {
    /// A model showing `phase`, for previews.
    static func preview(_ phase: DictationPhase) -> DictationHUDModel {
        let hud = DictationHUDModel()
        hud.show(phase)
        return hud
    }
}

#Preview("Dictation notch, listening") {
    DictationNotchView(
        hud: .preview(.listening(DictationLive(
            kind: .dictate, text: "Review ko Thursday pe shift karte hain", level: 0.6, since: .now, language: "Hinglish",
            hint: "Right ⌥ to stop · Esc to cancel"))),
        notchWidth: 185, notchHeight: 32
    )
    .padding().background(.gray)
}

#Preview("Dictation notch, typed") {
    DictationNotchView(hud: .preview(.typed(text: "Review ko Thursday pe shift karte hain.", app: "Slack")), notchWidth: 185, notchHeight: 32)
        .padding().background(.gray)
}

#Preview("Dictation pill") {
    DictationPillView(hud: .preview(.listening(DictationLive(
        kind: .dictate, text: "Let's lock the Q1 roadmap", level: 0.4, since: .now, language: "English", hint: ""))))
        .padding().background(.gray)
}
