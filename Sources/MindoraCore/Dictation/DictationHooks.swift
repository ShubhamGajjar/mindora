import Foundation

/// What a dictation is for (M2.1–M2.3).
public enum DictationKind: String, Codable, Sendable {
    /// Type what you say.
    case dictate
    /// What you say is an instruction: rewrite the selection, or draft at the caret (M2.2).
    case command
    /// Save what you say as a note in the vault's Inbox (M2.3).
    case voiceNote
    /// Ask Mindora: the voice assistant answers aloud (M5.1).
    case assistant
}

/// How dictated text is written in an app (M2.2).
public enum DictationStyle: String, Codable, Sendable, CaseIterable {
    /// Chat: relaxed punctuation, no sign-offs (Slack, WhatsApp, Messages, Discord).
    case casual
    /// Clean sentences, nothing added (the default).
    case neutral
    /// Email and documents: full sentences, polite (Mail, Outlook, Gmail).
    case formal
    /// Exactly what was said, fillers removed only (terminals, code editors).
    case verbatim

    public var label: String {
        switch self {
        case .casual: "Casual"
        case .neutral: "Neutral"
        case .formal: "Formal"
        case .verbatim: "Verbatim"
        }
    }
}

/// A word you want written your way: "heard" as the recognizer writes it, "write" as you do (M2.3).
public struct DictionaryEntry: Codable, Sendable, Equatable, Hashable {
    public var heard: String
    public var write: String
    /// Learned from your corrections rather than added by you.
    public var learned: Bool

    public init(heard: String, write: String, learned: Bool = false) {
        self.heard = heard
        self.write = write
        self.learned = learned
    }
}

/// What a dictation's text is turned with: where it goes and what's around it.
public struct DictationContext: Sendable, Equatable {
    public var kind: DictationKind
    public var target: InsertionTarget
    /// The dictation language setting ("en", "hi", "gu", "auto") and script.
    public var language: String
    public var script: MindoraConfig.TranscriptScript
    /// Text copied in the last 3 seconds, which often holds names to spell.
    public var clipboard: String?

    public init(
        kind: DictationKind, target: InsertionTarget, language: String = "en", script: MindoraConfig.TranscriptScript = .roman,
        clipboard: String? = nil
    ) {
        self.kind = kind
        self.target = target
        self.language = language
        self.script = script
        self.clipboard = clipboard
    }
}

/// Turns recognized words into the text to type (M2.2–M2.3): your dictionary, filler removal,
/// cleanup in the app's style, Hinglish in Roman script, and command mode.
public protocol DictationProcessing: Sendable {
    /// The recognized words → the text to type. Must not throw; on any trouble it returns `raw`
    /// with only the cheap fixes applied.
    func process(_ raw: String, context: DictationContext) async -> String
    /// Command mode: `instruction` is what you said. With `selection`, the rewritten selection;
    /// without, text drafted for the caret.
    func command(_ instruction: String, selection: String?, context: DictationContext) async throws -> String
    /// Called when a dictation starts: load the model now, while you speak, so tidying the first
    /// dictation after the model was unloaded doesn't time out.
    func warmUp() async
}

extension DictationProcessing {
    public func warmUp() async {}
}

/// Learns from what you change right after a dictation (M2.3).
public protocol DictationLearning: Sendable {
    /// `inserted` went into a field whose text can be read with `fieldText`; `raw` is what the
    /// recognizer heard. Watching happens in the background; this returns at once.
    func observe(inserted: String, raw: String, target: InsertionTarget, fieldText: @escaping @Sendable () async -> String?) async
}

/// Saves voice notes into the vault (M2.3).
public protocol VoiceNoteSaving: Sendable {
    /// Saves `text` (and the recording, when there is one) as a note in the vault's Inbox; returns
    /// the note's file, and a short place name for the HUD ("Inbox").
    func save(text: String, recording: URL?, at date: Date) async throws -> (note: URL, place: String)
}
