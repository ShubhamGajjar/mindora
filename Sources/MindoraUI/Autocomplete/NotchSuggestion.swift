import AppKit
import Foundation
import MindoraCore
import Observation
import SwiftUI

/// Autocomplete's suggestion in the notch (M3.14): the end of your line in grey, then what Tab would
/// insert in white. The overlay offers suggestions here (all of them, or only those that can't go
/// inline: `always`) and draws in the app whatever isn't taken, so an armed Tab never inserts text that isn't on screen.
@Observable
public final class NotchSuggestionModel: NotchSuggesting {
    public private(set) var display: SuggestionDisplay?
    /// The strip is open: with a suggestion, or for a moment after one, so the notch doesn't open
    /// and close between words.
    public private(set) var isVisible = false
    /// Accept all just went in: the mark plays done while the strip lingers (B14).
    public private(set) var done = false

    /// The setting for the place in use, the notch's or the pill's, is Always; else it's only the
    /// fallback for inline.
    public var always: Bool { (isPill?() == true ? pillPlace : place) == .notch }
    @ObservationIgnored var place = MindoraConfig.Autocomplete.Place.cursor
    @ObservationIgnored var pillPlace = MindoraConfig.Autocomplete.Place.cursor
    @ObservationIgnored var isPill: (() -> Bool)?
    /// Whether the notch can show it now (`NotchController`): none here, or busy with something
    /// that comes first.
    @ObservationIgnored var canShow: (() -> Bool)?
    @ObservationIgnored var onVisibilityChange: (() -> Void)?
    @ObservationIgnored public var onLost: ((SuggestionDisplay) -> Void)?
    @ObservationIgnored private var closing: Task<Void, Never>?
    @ObservationIgnored private var following: Task<Void, Never>?

    /// How long the strip waits, empty, for the next suggestion.
    static let linger = Duration.milliseconds(500)

    public init() {}

    /// Follows the setting.
    public func follow(_ config: ConfigStore) {
        following?.cancel()
        following = Task { [weak self] in
            for await config in await config.changes() {
                self?.place = config.autocomplete.place
                self?.pillPlace = config.autocomplete.pillPlace
            }
        }
    }

    public func take(_ display: SuggestionDisplay) -> Bool {
        let hasText = !display.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || display.spelling != nil
        // Only a numbered list (synonyms): it stays by the text.
        guard hasText || display.choices.isEmpty, canShow?() == true else {
            clear(now: true)
            return false
        }
        // Held with no suggestion: keeps an open strip open, never opens one.
        guard hasText || isVisible else { return true }
        closing?.cancel()
        closing = nil
        done = false
        self.display = display
        setVisible(true)
        return true
    }

    public func clear(now: Bool) {
        display = nil
        guard isVisible else { return }
        guard !now else {
            closing?.cancel()
            closing = nil
            done = false
            setVisible(false)
            return
        }
        // Already closing: inline suggestions ask again on every key, and starting over each time
        // kept an empty strip open while you typed (review fix).
        guard closing == nil else { return }
        closing = Task { [weak self] in
            try? await Task.sleep(for: Self.linger)
            guard !Task.isCancelled else { return }
            self?.clear(now: true)
        }
    }

    public func accepted(all: Bool) {
        if all, isVisible { done = true }
    }

    /// The notch changed: a suggestion it can't show any more goes back to the app.
    func recheck() {
        guard isVisible, canShow?() != true else { return }
        let lost = display
        clear(now: true)
        if let lost { onLost?(lost) }
    }

    private func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        isVisible = visible
        onVisibilityChange?()
    }

    // MARK: What to draw

    /// Something to read, so an accept key may be armed for it; an empty strip is only waiting.
    var hasContent: Bool { display?.spelling != nil || !suggestion.trimmingCharacters(in: .whitespaces).isEmpty }

    /// What the all key would insert, whole, with line breaks as spaces.
    var suggestion: String { (display?.text ?? "").replacingOccurrences(of: "\n", with: " ") }

    /// As many lines as the suggestion needs: all of it shows, since the all key inserts it all.
    var lines: Int {
        guard display?.spelling == nil else { return 1 }
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15, weight: .semibold)]
        guard (suggestion as NSString).size(withAttributes: attributes).width > SuggestionNotchView.textWidth else { return 1 }
        let text = suggestion.trimmingCharacters(in: .whitespaces) as NSString
        // A little narrower than the strip, so rounding never costs the last word its line.
        let box = text.boundingRect(
            with: CGSize(width: SuggestionNotchView.textWidth - 6, height: .infinity), options: .usesLineFragmentOrigin, attributes: attributes)
        return max(2, Int((box.height / SuggestionNotchView.lineHeight).rounded()))
    }
}

struct SuggestionNotchView: View {
    let model: NotchSuggestionModel

    static let width = 440.0
    static let textWidth = width - 44
    /// A 15 pt line.
    static let lineHeight = 18.0

    var body: some View {
        content
            .font(.system(size: 15))
            .frame(width: Self.textWidth, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
    }

    @ViewBuilder private var content: some View {
        if let spelling = model.display?.spelling {
            HStack(spacing: 6) {
                if !(model.display?.lead ?? "").isEmpty { lead }
                Text(spelling.word).strikethrough().foregroundStyle(.white.opacity(0.6)).fixedSize()
                Text(spelling.fix).fontWeight(.semibold).lineLimit(1).layoutPriority(1)
            }
        } else if model.lines > 1 {
            // No room for your line: the suggestion alone.
            Text(model.suggestion.trimmingCharacters(in: .whitespaces)).fontWeight(.semibold)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(spacing: 0) {
                lead
                Text(model.suggestion).fontWeight(.semibold).lineLimit(1).layoutPriority(1)
            }
        }
    }

    /// Your line so far, cut at its start: the words next to the suggestion always show.
    private var lead: some View {
        Text(model.display?.lead ?? "").foregroundStyle(.white.opacity(0.55)).lineLimit(1).truncationMode(.head)
    }

    private var label: String {
        if let spelling = model.display?.spelling { return "Spelling: \(spelling.fix)" }
        return model.suggestion.isEmpty ? "" : "Suggestion: \(model.suggestion)"
    }
}
