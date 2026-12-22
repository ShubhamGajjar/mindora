import Foundation

/// What the selection toolbar can do with selected text (M3.12).
public enum SelectionAction: String, Sendable, CaseIterable, Hashable {
    case rewrite, casual, formal, shorter, fix
    /// Synonyms for a short phrase (a single word gets them without asking).
    case synonyms

    /// The chip's label.
    public var title: String {
        switch self {
        case .rewrite: "Rewrite"
        case .casual: "Casual"
        case .formal: "Formal"
        case .shorter: "Shorter"
        case .fix: "Fix"
        case .synonyms: "Synonyms"
        }
    }

    /// What the rewrite model is told; nil for the actions that aren't rewrites.
    public var instruction: String? {
        switch self {
        case .rewrite: "Rewrite it so it reads better. Keep the meaning, the tone and about the same length."
        case .casual: "Make it casual and friendly. Keep the meaning."
        case .formal: "Make it formal and professional. Keep the meaning."
        case .shorter: "Make it shorter and more concise. Keep the meaning."
        case .fix: "Fix spelling, grammar and punctuation only. Change nothing else."
        case .synonyms: nil
        }
    }

    public var isRewrite: Bool { instruction != nil }
}

/// How much is selected: one word, a short phrase, or longer text.
public enum SelectionKind: Sendable, Equatable {
    case word
    /// Up to `Synonyms.maxWords` words and `Synonyms.maxCharacters` characters.
    case phrase
    case text
}

/// A selection worth the toolbar.
public struct SelectionTarget: Sendable, Equatable {
    /// Trimmed of whitespace: what a rewrite is asked to change.
    public var text: String
    /// Also without punctuation at its ends ("world." → "world"): what synonyms are found for.
    public var bare: String
    public var kind: SelectionKind
}

/// The selection toolbar's rules (M3.12), pure so they're tested.
public enum SelectionActions {
    /// The longest selection the toolbar offers to change, in characters.
    public static let maxCharacters = 2_000
    /// How long a selection holds still before the toolbar shows: not while dragging.
    public static let pause = 0.35
    /// How long a rewrite may take.
    public static let rewriteTimeout: Duration = .seconds(20)

    /// The selection, trimmed, and how much it is (judged without its end punctuation, so a
    /// dragged "world." is a word); nil when there's nothing worth offering (no letters, or too long).
    public static func target(_ selected: String?) -> SelectionTarget? {
        guard let text = selected?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.count <= maxCharacters,
            text.contains(where: \.isLetter)
        else { return nil }
        let bare = text.trimmingCharacters(in: endPunctuation)
        let kind: SelectionKind =
            Synonyms.target(bare) == nil ? .text : bare.split(whereSeparator: \.isWhitespace).count == 1 ? .word : .phrase
        return SelectionTarget(text: text, bare: kind == .text ? text : bare, kind: kind)
    }

    /// What's trimmed from a word's ends for its synonyms: punctuation and symbols, and whitespace.
    static let endPunctuation = CharacterSet.punctuationCharacters.union(.symbols).union(.whitespacesAndNewlines)

    /// The chips for a selection: a word's synonyms come on their own, so it gets none (Thesaurus,
    /// which opened the Dictionary app, was taken out at the user's ask, 2026-12-20); longer text gets
    /// the rewrites, and a short phrase Synonyms as well. No rewrite model, no rewrites.
    public static func actions(for kind: SelectionKind, canRewrite: Bool) -> [SelectionAction] {
        let rewrites: [SelectionAction] = canRewrite ? [.rewrite, .casual, .formal, .shorter, .fix] : []
        switch kind {
        case .word: return []
        case .phrase: return rewrites + [.synonyms]
        case .text: return rewrites
        }
    }

    /// What goes in place of `selected`: `replacement` with the selection's own leading and trailing
    /// whitespace (a double-click often takes the space after a word), and its line breaks as spaces
    /// unless the selection had one (a chat app's Return would send the message). `keepPunctuation`:
    /// the selection's end punctuation too (a synonym for "world." is "earth.").
    public static func fitted(_ replacement: String, replacing selected: String, keepPunctuation: Bool = false) -> String {
        if keepPunctuation {
            let leading = String(selected.prefix { $0.unicodeScalars.allSatisfy(endPunctuation.contains) })
            let trailing = String(selected.reversed().prefix { $0.unicodeScalars.allSatisfy(endPunctuation.contains) }.reversed())
            return leading + replacement.trimmingCharacters(in: endPunctuation) + trailing
        }
        var core = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        if !selected.trimmingCharacters(in: .whitespacesAndNewlines).contains(where: \.isNewline) {
            core = core.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                .joined(separator: " ")
        }
        let leading = String(selected.prefix { $0.isWhitespace })
        let trailing = String(selected.reversed().prefix { $0.isWhitespace }.reversed())
        return leading + core + trailing
    }
}
