import MindoraCore
import SwiftUI

/// Where autocomplete's suggestions show (M3.14): At Cursor, or Always at Notch or Pill, with the
/// order they fall back in. On the Notch page and the Pill page, each with its own choice.
struct SuggestionPlaceRow: View {
    let config: ConfigStore
    let pill: Bool
    @State private var autocomplete = MindoraConfig.Autocomplete()

    private var place: MindoraConfig.Autocomplete.Place { pill ? autocomplete.pillPlace : autocomplete.place }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledContent("Show suggestions") {
                GlassSegmented(
                    selection: autocompleteBinding($autocomplete, pill ? \.pillPlace : \.place, config: config),
                    options: [.cursor, .notch], accessibilityTitle: "Show suggestions"
                ) { $0 == .cursor ? "At Cursor" : pill ? "Always at Pill" : "Always at Notch" }
                .fixedSize()
            }
            SuggestionPath(steps: Self.steps(place, pill: pill))
            Text(Self.note(place, pill: pill))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .task {
            autocomplete = await config.config.autocomplete
            for await config in await config.changes() { autocomplete = config.autocomplete }
        }
    }

    enum Step: Hashable {
        case inline, notch, pill, card

        var title: String {
            switch self {
            case .inline: "Inline"
            case .notch: "Notch"
            case .pill: "Pill"
            case .card: "Card by the text"
            }
        }

        var symbol: String {
            switch self {
            case .inline: "character.cursor.ibeam"
            case .notch: "rectangle.topthird.inset.filled"
            case .pill: "capsule.fill"
            case .card: "text.bubble"
            }
        }
    }

    /// Tried in this order: the next only where the one before can't show.
    static func steps(_ place: MindoraConfig.Autocomplete.Place, pill: Bool) -> [Step] {
        let top = pill ? Step.pill : .notch
        return switch place {
        case .cursor: [.inline, top, .card]
        case .notch: [top, .inline, .card]
        }
    }

    static func note(_ place: MindoraConfig.Autocomplete.Place, pill: Bool) -> String {
        let top = pill ? "pill" : "notch"
        return switch place {
        case .cursor:
            "Inline is grey text right after your cursor. Some apps don't support it: they don't say where the cursor is. There, and in the middle of a line, suggestions show in the \(top) instead, or in a small card by the text when the \(top) isn't available."
        case .notch:
            (pill
                ? "The pill grows around the camera for each suggestion, with the text on the line below it, so nothing covers your apps."
                : "Every suggestion shows in the notch, so nothing covers your apps.")
                + (pill ? " On a screen you left out below, or while" : " On a screen without it, or while")
                + " it's busy with dictation or a call, they show inline, or in a small card where an app doesn't support inline."
        }
    }
}

/// The order suggestions fall back in: the first place filled, the others quieter.
private struct SuggestionPath: View {
    let steps: [SuggestionPlaceRow.Step]

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(steps.enumerated()), id: \.element) { index, step in
                if index > 0 {
                    Image(systemName: "arrow.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                }
                Label(step.title, systemImage: step.symbol)
                    .font(.system(size: 12, weight: index == 0 ? .semibold : .regular))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .foregroundStyle(index == 0 ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                    .background(Capsule().fill(index == 0 ? AnyShapeStyle(Color.accentColor.opacity(0.14)) : AnyShapeStyle(.quaternary.opacity(0.5))))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Order: " + steps.map(\.title).joined(separator: ", then "))
    }
}
