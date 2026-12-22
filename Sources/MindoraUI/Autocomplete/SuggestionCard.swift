import MindoraCore
import SwiftUI

/// Accept all's moment (B14): the pill shrunk to its mark, which plays done (drawn on in 450 ms)
/// before the panel fades. Shown by the overlay where the suggestion's pill was.
public struct SuggestionDonePill: View {
    @Environment(\.colorScheme) private var scheme

    public init() {}

    public var body: some View {
        MindoraMark(state: .success)
            .frame(width: MarkSize.pill, height: MarkSize.pill)
            .frame(width: 28, height: 28)
            .padding(5)
            .background(MindoraGlass(shape: Capsule(), scheme: scheme))
            .fixedSize()
            .motionTier()
            .accessibilityLabel("Suggestion accepted")
    }
}

/// The suggestion when it can't be drawn inline at the caret, in the overlays' design (the user's,
/// 2026-12-20, the same as the selection toolbar): a pill with the Mindora mark at its left and
/// what's left of the suggestion in the text colour. No key hints: the user knows Tab, ` and Esc
/// (their ask, 2026-12-20). A spelling fix shows the typed word struck through, the fix, and
/// "Learn Spelling". The mark opens "Turn off for 5 min" and "Turn off in <app>".
public struct SuggestionCard: View {
    let display: SuggestionDisplay
    let send: (PresenterEvent) -> Void
    @State private var offChoices = false
    @State private var appeared = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.motionTier) private var motion

    /// `showsOffChoices` starts with the mark's choices open (the gallery's pictures).
    public init(display: SuggestionDisplay, showsOffChoices: Bool = false, send: @escaping (PresenterEvent) -> Void) {
        self.display = display
        self.send = send
        _offChoices = State(initialValue: showsOffChoices)
    }

    public var body: some View {
        HStack(spacing: 6) {
            OverlayMark(open: $offChoices, scheme: scheme)
            if offChoices {
                OverlayOffChoices(bundleID: display.bundleID, appName: display.appName, scheme: scheme, send: send)
                    .transition(.opacity.combined(with: .move(edge: .leading)))
            } else if hasContent {
                suggestion
                    .font(.system(size: 14))
                    .lineLimit(1)
                    .frame(maxWidth: 460, alignment: .leading)
                    .padding(.leading, 4)
                    .padding(.trailing, learnable ? 0 : 10)
                    .transition(.opacity)
                if let spelling = display.spelling, spelling.learnable {
                    ToolbarChip(title: "Learn Spelling", scheme: scheme) { send(.learnSpelling(spelling.word)) }
                        .help("Mark “\(spelling.word)” as spelled right, so it isn't flagged again")
                }
            }
        }
        .padding(5)
        .background(MindoraGlass(shape: Capsule(), scheme: scheme))
        // No margin and no drawn shadow: the panel is just the pill and its window casts the
        // shadow, so nothing invisible around it takes clicks meant for the app (review fix).
        .fixedSize()
        // The pill materializes: blur and scale together over 120 ms on power, a fade otherwise (B14).
        .modifier(Materialized(on: !appeared && motion == .full))
        .opacity(appeared || motion == .full ? 1 : 0)
        .onAppear {
            withAnimation(.easeOut(duration: Beat.micro)) { appeared = true }
        }
        // The panel is never key: drawn as active, so nothing dims (the user's report, 2026-12-20).
        .environment(\.controlActiveState, .key)
        .motionTier()
    }

    /// Something to show beside the mark: a held card with no suggestion yet keeps just the mark.
    private var hasContent: Bool {
        display.spelling != nil || !display.text.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var learnable: Bool { display.spelling?.learnable ?? false }

    /// Only what's left to type (R5a): not your line, which you can see in the field, so the card
    /// doesn't shift with every letter. A spelling fix still shows the word it replaces.
    @ViewBuilder private var suggestion: some View {
        if let spelling = display.spelling {
            HStack(spacing: 6) {
                Text(spelling.word).strikethrough().foregroundStyle(.secondary)
                Text(spelling.fix).fontWeight(.medium).foregroundStyle(.primary)
            }
        } else if let typed = Self.wordInProgress(lead: display.lead, text: display.text) {
            // Mid-word, the whole word shows: what you typed in grey, the rest in the text colour
            // ("Compu" + "ter"; the user's ask, 2026-12-21).
            Text("\(Text(typed).foregroundStyle(.secondary))\(Text(String(display.text.prefix(120))).foregroundStyle(.primary))")
        } else {
            // The suggestion is the card's content: the text colour, not a grey.
            Text(String(display.text.trimmingCharacters(in: .whitespaces).prefix(120))).foregroundStyle(.primary)
        }
    }

    /// The word being typed, when the suggestion finishes it: "Compu" for a lead ending "…the Compu"
    /// and the suggestion "ter". Nil when the suggestion starts a new word (it begins with a space)
    /// or nothing is typed of the word yet.
    static func wordInProgress(lead: String, text: String) -> String? {
        guard let first = text.first, !first.isWhitespace, !first.isNewline else { return nil }
        let isWordCharacter: (Character) -> Bool = { $0.isLetter || $0.isNumber || $0 == "'" || $0 == "’" || $0 == "-" }
        guard isWordCharacter(first) else { return nil }
        let typed = String(lead.reversed().prefix(while: isWordCharacter).reversed())
        return typed.isEmpty ? nil : typed
    }
}
