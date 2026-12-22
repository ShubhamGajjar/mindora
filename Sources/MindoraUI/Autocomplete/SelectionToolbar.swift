import MindoraCore
import SwiftUI

/// The toolbar under selected text (M3.12), from the user's design: the Mindora mark, then chips
/// (a word's synonyms; for longer text Rewrite, Casual, Formal, Shorter, Fix), and
/// once a rewrite is back, its text above them with Accept (Tab) and Esc. In light and dark.
public struct SelectionToolbar: View {
    let display: SelectionToolbarDisplay
    let send: (PresenterEvent) -> Void
    @State private var offChoices = false
    @Environment(\.colorScheme) private var scheme

    /// `showsOffChoices` starts with the mark's choices open (the gallery's pictures).
    public init(display: SelectionToolbarDisplay, showsOffChoices: Bool = false, send: @escaping (PresenterEvent) -> Void) {
        self.display = display
        self.send = send
        _offChoices = State(initialValue: showsOffChoices)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if case .result(_, let answer) = display.state {
                // The answer, in the text colour, readable over any app.
                ScrollView(.vertical, showsIndicators: false) {
                    Text(answer)
                        .font(.system(size: 13))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(width: Self.answerWidth)
                .frame(maxHeight: 120)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(MindoraGlass(shape: RoundedRectangle(cornerRadius: 12, style: .continuous), scheme: scheme))
            }
            bar
        }
        // No margin and no drawn shadow: the window casts it, so the gaps around the toolbar let
        // clicks through to the app (review fix).
        .fixedSize()
        // The panel is never key: drawn as active, so nothing dims (as the suggestion card).
        .environment(\.controlActiveState, .key)
        .motionTier()
    }

    static let answerWidth = 400.0

    private var bar: some View {
        HStack(spacing: 6) {
            // The mark opens "Turn off for 5 min" and "Turn off in <app>" in place of the chips.
            OverlayMark(open: $offChoices, state: isWorking ? .thinking : .idle, scheme: scheme)
            if offChoices {
                OverlayOffChoices(bundleID: display.bundleID, appName: display.appName, scheme: scheme, send: send)
                    .transition(.opacity.combined(with: .move(edge: .leading)))
            } else {
                chips
            }
        }
        .padding(5)
        .background(MindoraGlass(shape: Capsule(), scheme: scheme))
    }

    @ViewBuilder private var chips: some View {
        ForEach(Array(display.synonyms.enumerated()), id: \.offset) { index, word in
            ToolbarChip(title: word, scheme: scheme) { send(.selectionPick(word)) }
                .help("⌥\(index + 1) replaces “\(display.selected)”")
        }
        ForEach(display.actions, id: \.self) { action in
            ToolbarChip(title: action.title, working: working(action), scheme: scheme) { send(.selectionAction(action)) }
                .disabled(isWorking)
        }
        if case .failed(let reason) = display.state {
            Text(reason).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).padding(.horizontal, 4)
        }
        if case .result = display.state {
            Divider().frame(height: 18).padding(.horizontal, 2)
            ToolbarChip(title: "Accept", key: display.acceptKey, scheme: scheme) { send(.selectionAccept) }
        }
        ToolbarChip(title: nil, key: "Esc", scheme: scheme) { send(.selectionDismiss) }
            .help("Close")
    }

    private var isWorking: Bool { if case .working = display.state { true } else { false } }
    private func working(_ action: SelectionAction) -> Bool { display.state == .working(action) }

}

/// One of the overlays' chips: a label, a keycap, or both ("Accept Tab"), with an optional symbol.
struct ToolbarChip: View {
    let title: String?
    var key: String?
    var systemImage: String?
    var working = false
    let scheme: ColorScheme
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    init(
        title: String?, key: String? = nil, systemImage: String? = nil, working: Bool = false, scheme: ColorScheme,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.key = key
        self.systemImage = systemImage
        self.working = working
        self.scheme = scheme
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if working {
                    ProgressView().controlSize(.mini)
                }
                if let systemImage { Image(systemName: systemImage).font(.system(size: 11, weight: .semibold)).accessibilityHidden(true) }
                if let title { Text(title).font(.system(size: 12, weight: .semibold)) }
                if let key {
                    Text(key)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 4).fill(scheme == .dark ? Color.white.opacity(0.1) : .white))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.primary.opacity(0.35)))
                }
            }
            .foregroundStyle(.primary.opacity(isEnabled || working ? 0.9 : 0.45))
            .padding(.horizontal, title == nil ? 6 : 10)
            .frame(height: 26)
            .background(Capsule().fill(scheme == .dark ? Color.white.opacity(0.09) : Color(red: 0.94, green: 0.95, blue: 0.97)))
            .overlay(Capsule().strokeBorder(scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.08)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel([title, key.map { "\($0) key" }].compactMap { $0 }.joined(separator: ", "))
    }
}
