import Foundation

/// The languages you speak, and the ways Dictation can hear them (B6, BDictationLanguages). The
/// choices follow you: one per language, each one mixed with English, and Automatic across all
/// of them. One language means nothing to choose.
public enum DictationLanguages {
    /// A language the recognizers know, named in English and in its own script.
    public struct Language: Sendable, Hashable, Identifiable {
        /// The base code: "en", "hi", "gu", "es".
        public var code: String
        public var name: String
        public var native: String
        /// Written in a script of its own (Hindi, Gujarati), so it can be typed in Roman letters too.
        public var ownScript: Bool

        public var id: String { code }

        /// English runs on Parakeet; every other language on the multilingual model.
        public var needsMultilingual: Bool { code != "en" }

        /// Can be typed in Roman letters: the romanizer handles Devanagari and Gujarati (Hindi,
        /// Marathi, Gujarati); other scripts stay as they are (B6 review).
        public var romanizable: Bool { ["hi", "gu", "mr"].contains(code) }
    }

    /// One way to dictate: a language, a mix of one with English, or Automatic across all of yours.
    public struct Option: Sendable, Hashable, Identifiable {
        /// "auto", "en", "hi", "hi+en".
        public var id: String
        public var title: String
        public var detail: String
        /// What the recognizer is built for: "en", "hi", "gu" or "auto".
        public var recognizer: String
        /// The script a mix or a language with its own script starts in (nil: Latin letters, nothing to choose).
        public var script: MindoraConfig.TranscriptScript?
    }

    /// Every language Mindora offers to add, English first. The multilingual model hears many more;
    /// these are the ones it's been checked with, named the way their speakers write them.
    public static let catalog: [Language] = [
        Language(code: "en", name: "English", native: "English", ownScript: false),
        Language(code: "hi", name: "Hindi", native: "हिन्दी", ownScript: true),
        Language(code: "gu", name: "Gujarati", native: "ગુજરાતી", ownScript: true),
        Language(code: "mr", name: "Marathi", native: "मराठी", ownScript: true),
        Language(code: "bn", name: "Bengali", native: "বাংলা", ownScript: true),
        Language(code: "ta", name: "Tamil", native: "தமிழ்", ownScript: true),
        Language(code: "te", name: "Telugu", native: "తెలుగు", ownScript: true),
        Language(code: "pa", name: "Punjabi", native: "ਪੰਜਾਬੀ", ownScript: true),
        Language(code: "ur", name: "Urdu", native: "اردو", ownScript: true),
        Language(code: "es", name: "Spanish", native: "Español", ownScript: false),
        Language(code: "fr", name: "French", native: "Français", ownScript: false),
        Language(code: "de", name: "German", native: "Deutsch", ownScript: false),
        Language(code: "it", name: "Italian", native: "Italiano", ownScript: false),
        Language(code: "pt", name: "Portuguese", native: "Português", ownScript: false),
        Language(code: "nl", name: "Dutch", native: "Nederlands", ownScript: false),
        Language(code: "tl", name: "Tagalog", native: "Tagalog", ownScript: false),
        Language(code: "ru", name: "Russian", native: "Русский", ownScript: true),
        Language(code: "uk", name: "Ukrainian", native: "Українська", ownScript: true),
        Language(code: "ar", name: "Arabic", native: "العربية", ownScript: true),
        Language(code: "zh", name: "Chinese", native: "中文", ownScript: true),
        Language(code: "ja", name: "Japanese", native: "日本語", ownScript: true),
        Language(code: "ko", name: "Korean", native: "한국어", ownScript: true),
        Language(code: "tr", name: "Turkish", native: "Türkçe", ownScript: false),
        Language(code: "pl", name: "Polish", native: "Polski", ownScript: false),
        Language(code: "vi", name: "Vietnamese", native: "Tiếng Việt", ownScript: false),
        Language(code: "id", name: "Indonesian", native: "Bahasa Indonesia", ownScript: false),
    ]

    public static func language(_ code: String) -> Language? { catalog.first { $0.code == code } }

    /// Your languages at first: the Mac's own, those Mindora knows, English always first.
    public static func fromMac(_ preferred: [String] = Locale.preferredLanguages) -> [String] {
        var codes = ["en"]
        for identifier in preferred {
            let base = String(identifier.prefix { $0 != "-" && $0 != "_" }).lowercased()
            if language(base) != nil, !codes.contains(base) { codes.append(base) }
        }
        return codes
    }

    /// A new install's languages: the Mac's, plus Hindi and Gujarati, which Mixed (the default
    /// since M2.3) hears.
    public static func newInstall(_ preferred: [String] = Locale.preferredLanguages) -> [String] {
        var codes = fromMac(preferred)
        for code in ["hi", "gu"] where !codes.contains(code) { codes.append(code) }
        return codes
    }

    /// What a language mixed with English is called: Hinglish, Gujlish, Spanglish, Franglais,
    /// Taglish; else "Marathi + English".
    public static func mixName(_ code: String) -> String {
        switch code {
        case "hi": "Hinglish"
        case "gu": "Gujlish"
        case "es": "Spanglish"
        case "fr": "Franglais"
        case "tl": "Taglish"
        default: "\(language(code)?.name ?? code) + English"
        }
    }

    /// The choices for these languages: Automatic first (the default from two languages on), then
    /// English, each language, and each mixed with English. None for English alone.
    public static func options(for spoken: [String]) -> [Option] {
        let others = spoken.filter { $0 != "en" }.compactMap(language)
        guard !others.isEmpty else { return [] }
        let names = (["English"] + others.map(\.name)).joined(separator: ", ")
        let anyRomanizable = others.contains(where: \.romanizable)
        var options = [Option(id: "auto", title: "Automatic", detail: "Any of my languages, even mid-sentence: \(names)", recognizer: "auto", script: anyRomanizable ? .roman : nil)]
        options.append(Option(id: "en", title: "English", detail: "English only, fastest", recognizer: "en", script: nil))
        for other in others {
            options.append(Option(id: other.code, title: other.name, detail: other.native, recognizer: recognizer(other.code), script: other.romanizable ? .native : nil))
        }
        for other in others {
            options.append(Option(
                id: "\(other.code)+en", title: mixName(other.code), detail: "\(other.name) + English", recognizer: recognizer(other.code),
                script: other.romanizable ? .roman : nil))
        }
        return options
    }

    /// The recognizer for a language: Hindi and Gujarati have their own prompt; every other
    /// language is detected.
    static func recognizer(_ code: String) -> String {
        ["hi", "gu"].contains(code) ? code : "auto"
    }

    /// The option the settings now amount to, for showing the choice: the remembered one while it
    /// still matches the recognizer, else the closest.
    public static func current(spoken: [String], language: String, chosen: String?, script: MindoraConfig.TranscriptScript? = nil) -> Option? {
        let options = options(for: spoken)
        if let chosen, let option = options.first(where: { $0.id == chosen }), option.recognizer == language,
            option.id == "auto" || option.script == nil || script == nil || option.script == script
        {
            return option
        }
        if let script, ["hi", "gu"].contains(language) {
            return options.first { $0.id == (script == .roman ? "\(language)+en" : language) }
        }
        switch language {
        case "en": return options.first { $0.id == "en" }
        case "hi", "gu": return options.first { $0.id == "\(language)+en" } ?? options.first { $0.id == language }
        default: return options.first { $0.id == "auto" }
        }
    }

    /// Whether a script choice applies: one of your languages can be typed in Roman letters too.
    public static func offersScript(_ spoken: [String]) -> Bool {
        spoken.compactMap(language).contains(where: \.romanizable)
    }

    /// The languages besides English, Hindi and Gujarati that a guess can't tell apart from English.
    public static func hasOtherLanguages(_ spoken: [String]) -> Bool {
        spoken.contains { !["en", "hi", "gu", "mr"].contains($0) }
    }

    /// The speech models your languages need, for the model line: English on Parakeet, the rest on
    /// the multilingual model.
    public static func models(for spoken: [String]) -> (english: Bool, multilingual: [Language]) {
        (spoken.contains("en"), spoken.compactMap(language).filter(\.needsMultilingual))
    }
}
