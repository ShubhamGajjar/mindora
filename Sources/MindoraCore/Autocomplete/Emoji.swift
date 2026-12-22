import Foundation

/// Emoji as you type (M3.7): `:` and a name offers the emoji in its place (`:sweat` → 😅), and an
/// emoticon offers its emoji (`:)` → 🙂). Both go through the spelling fix's replace-the-word path,
/// so Tab swaps it in and Escape says no. The names come from Unicode's own (every emoji the system
/// knows), plus the short names people use in Slack and GitHub.
public enum EmojiSuggestions {
    /// Letters after `:` before anything is offered ("10:30" and "http://" never are).
    public static let minimumQuery = 2

    /// The replacement for the text before the caret: a `:name` being typed, or an emoticon just
    /// typed (alone, or followed by one space). Nil when neither, or when they're turned off.
    public static func replacement(before: String, settings: MindoraConfig.Autocomplete.Emoji) -> SpellingReplacement? {
        if settings.shortcodes, let query = shortcodeQuery(before), let emoji = search(query, settings: settings).first {
            return SpellingReplacement(word: ":" + query, suffix: "", fix: emoji)
        }
        if settings.emoticons, let (emoticon, suffix) = trailingEmoticon(before), let emoji = emoticons[emoticon] {
            return SpellingReplacement(word: emoticon, suffix: suffix, fix: styled(emoji, settings: settings))
        }
        return nil
    }

    /// The name typed after a `:` that starts a word: letters first, then letters, digits, `_`, `+`
    /// or `-`, at least `minimumQuery` long.
    static func shortcodeQuery(_ before: String) -> String? {
        guard let colon = before.lastIndex(of: ":") else { return nil }
        let query = String(before[before.index(after: colon)...])
        guard query.count >= minimumQuery, query.count <= 40, let first = query.first, first.isLetter || first == "+",
            query.allSatisfy({ $0.isLetter || $0.isNumber || "_+-".contains($0) })
        else { return nil }
        if colon > before.startIndex {
            let previous = before[before.index(before: colon)]
            guard previous.isWhitespace || "([{\"'".contains(previous) else { return nil }
        }
        // As typed: the field still holds ":Tada" when Tab checks it (review fix); search lowercases.
        return query
    }

    /// Emoticons and their emoji.
    static let emoticons: [String: String] = [
        ":)": "🙂", ":-)": "🙂", ":D": "😄", ":-D": "😄", ";)": "😉", ";-)": "😉", ":(": "🙁", ":-(": "🙁",
        ":P": "😛", ":-P": "😛", ":p": "😛", ":O": "😮", ":o": "😮", ":'(": "😢", ":|": "😐", ":/": "😕",
        "<3": "❤️", "</3": "💔", "xD": "😆", "XD": "😆", "^_^": "😊", "-_-": "😑", "B)": "😎", ":*": "😘",
    ]

    /// An emoticon ending the text (as its own word), with the one space after it if there is one.
    static func trailingEmoticon(_ before: String) -> (String, String)? {
        let suffix = before.hasSuffix(" ") ? " " : ""
        let text = suffix.isEmpty ? before : String(before.dropLast())
        let word = text.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""
        guard emoticons[word] != nil, text.hasSuffix(word) else { return nil }
        let head = text.dropLast(word.count)
        guard head.isEmpty || head.last?.isWhitespace == true else { return nil }
        return (word, suffix)
    }

    /// Emoji whose names match `query`, best first, in your skin tone and gender: an exact name,
    /// then names that start with it, then names with a word that starts with it. Up to `limit`.
    public static func search(_ query: String, settings: MindoraConfig.Autocomplete.Emoji, limit: Int = 8) -> [String] {
        let query = query.lowercased()
        var exact: [String] = [], prefix: [String] = [], word: [String] = []
        for entry in EmojiCatalog.all {
            if entry.name == query {
                exact.append(entry.emoji)
            } else if entry.name.hasPrefix(query) {
                prefix.append(entry.emoji)
            } else if entry.name.contains("_" + query) {
                word.append(entry.emoji)
            }
        }
        var seen = Set<String>()
        return (exact + prefix + word).filter { seen.insert($0).inserted }.prefix(limit).map { styled($0, settings: settings) }
    }

    /// `emoji` in your skin tone (when it takes one) and gender (when it has a woman's and a man's form).
    static func styled(_ emoji: String, settings: MindoraConfig.Autocomplete.Emoji) -> String {
        guard emoji.unicodeScalars.count == 1 || emoji.unicodeScalars.dropFirst().allSatisfy({ $0.value == 0xFE0F }),
            let base = emoji.unicodeScalars.first
        else { return emoji }
        var scalars = String.UnicodeScalarView([base])
        let toned = settings.skinTone.modifier != nil && base.properties.isEmojiModifierBase
        if let tone = settings.skinTone.modifier, toned { scalars.append(tone) }
        if let gender = settings.gender.sign, EmojiCatalog.genderable.contains(base.value) {
            // A base shown as text by default takes FE0F before the joiner when it has no tone (🕵️‍♀️).
            if !toned, !base.properties.isEmojiPresentation { scalars.append("\u{FE0F}") }
            scalars.append("\u{200D}")
            scalars.append(gender)
            scalars.append("\u{FE0F}")
        } else if scalars.count == 1, !base.properties.isEmojiPresentation {
            scalars.append("\u{FE0F}")  // shown as emoji, not text
        }
        return String(scalars)
    }
}

/// Every emoji the system names, with its short names (built once, from Unicode's data).
enum EmojiCatalog {
    struct Entry: Sendable {
        var name: String
        var emoji: String
    }

    /// Common short names first, so they win ties ("joy" is 😂, not 🕹️ "joystick").
    static let all: [Entry] = aliases.map { Entry(name: $0.0, emoji: $0.1) } + unicodeNamed

    /// Single-scalar emoji, named from Unicode: "SMILING FACE WITH OPEN MOUTH" → `smiling_face_with_open_mouth`.
    static let unicodeNamed: [Entry] = {
        var entries: [Entry] = []
        let ranges: [ClosedRange<UInt32>] = [0x2190...0x21FF, 0x2300...0x23FF, 0x2600...0x27BF, 0x2B00...0x2BFF, 0x1F000...0x1FAFF]
        for range in ranges {
            for value in range {
                guard let scalar = Unicode.Scalar(value), scalar.properties.isEmoji, !scalar.properties.isEmojiModifier,
                    let name = scalar.properties.name
                else { continue }
                let emoji = scalar.properties.isEmojiPresentation ? String(scalar) : String(scalar) + "\u{FE0F}"
                entries.append(Entry(name: name.lowercased().replacingOccurrences(of: " ", with: "_"), emoji: emoji))
            }
        }
        return entries
    }()

    /// The short names people type in Slack, GitHub and Discord.
    static let aliases: [(String, String)] = [
        ("smile", "😄"), ("smiley", "😃"), ("grin", "😁"), ("joy", "😂"), ("rofl", "🤣"), ("sweat_smile", "😅"), ("laughing", "😆"),
        ("wink", "😉"), ("blush", "😊"), ("heart_eyes", "😍"), ("kissing_heart", "😘"), ("thinking", "🤔"), ("neutral_face", "😐"),
        ("expressionless", "😑"), ("unamused", "😒"), ("roll_eyes", "🙄"), ("grimacing", "😬"), ("relieved", "😌"), ("pensive", "😔"),
        ("sleeping", "😴"), ("cry", "😢"), ("sob", "😭"), ("scream", "😱"), ("angry", "😠"), ("rage", "😡"), ("sunglasses", "😎"),
        ("nerd", "🤓"), ("confused", "😕"), ("worried", "😟"), ("slightly_smiling_face", "🙂"), ("upside_down", "🙃"),
        ("hugs", "🤗"), ("shushing", "🤫"), ("partying", "🥳"), ("pleading", "🥺"), ("melting", "🫠"), ("salute", "🫡"),
        ("+1", "👍"), ("thumbsup", "👍"), ("-1", "👎"), ("thumbsdown", "👎"), ("ok_hand", "👌"), ("wave", "👋"), ("clap", "👏"),
        ("raised_hands", "🙌"), ("pray", "🙏"), ("muscle", "💪"), ("point_up", "☝️"), ("v", "✌️"), ("crossed_fingers", "🤞"),
        ("handshake", "🤝"), ("eyes", "👀"), ("brain", "🧠"), ("heart", "❤️"), ("broken_heart", "💔"), ("sparkling_heart", "💖"),
        ("fire", "🔥"), ("100", "💯"), ("tada", "🎉"), ("confetti", "🎊"), ("sparkles", "✨"), ("star", "⭐"), ("boom", "💥"),
        ("rocket", "🚀"), ("zap", "⚡"), ("bulb", "💡"), ("check", "✅"), ("white_check_mark", "✅"), ("x", "❌"), ("warning", "⚠️"),
        ("question", "❓"), ("exclamation", "❗"), ("hourglass", "⏳"), ("calendar", "📅"), ("memo", "📝"), ("pushpin", "📌"),
        ("link", "🔗"), ("lock", "🔒"), ("key", "🔑"), ("email", "📧"), ("phone", "📱"), ("computer", "💻"), ("coffee", "☕"),
        ("pizza", "🍕"), ("beer", "🍺"), ("cake", "🎂"), ("gift", "🎁"), ("sun", "☀️"), ("rainbow", "🌈"), ("moon", "🌙"),
        ("shrug", "🤷"), ("facepalm", "🤦"), ("bow", "🙇"), ("raising_hand", "🙋"), ("ok_woman", "🙆"), ("no_good", "🙅"),
        ("tipping_hand", "💁"), ("detective", "🕵️"), ("dog", "🐶"), ("cat", "🐱"), ("party", "🥳"), ("ship", "🚢"), ("money", "💰"), ("chart", "📈"),
    ]

    /// Gesture people with a woman's and a man's form (🤷, 🤷‍♀️, 🤷‍♂️).
    static let genderable: Set<UInt32> = [
        0x1F937, 0x1F926, 0x1F647, 0x1F64B, 0x1F646, 0x1F645, 0x1F481, 0x1F64D, 0x1F64E, 0x1F486, 0x1F487, 0x1F6B6, 0x1F3C3,
        0x1F9CD, 0x1F9CE, 0x1F575, 0x1F482, 0x1F477, 0x1F473, 0x1F3CB, 0x1F6B4, 0x1F3CA, 0x1F9D8,
    ]
}

extension MindoraConfig.Autocomplete {
    /// Emoji as you type (M3.7).
    public struct Emoji: Codable, Sendable, Equatable {
        /// `:name` offers the emoji.
        public var shortcodes = true
        /// `:)` and `<3` offer theirs.
        public var emoticons = true
        public var skinTone = SkinTone.none
        public var gender = Gender.neutral

        public init(shortcodes: Bool = true, emoticons: Bool = true, skinTone: SkinTone = .none, gender: Gender = .neutral) {
            self.shortcodes = shortcodes
            self.emoticons = emoticons
            self.skinTone = skinTone
            self.gender = gender
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = Emoji()
            shortcodes = (try? c.decodeIfPresent(Bool.self, forKey: .shortcodes)) ?? defaults.shortcodes
            emoticons = (try? c.decodeIfPresent(Bool.self, forKey: .emoticons)) ?? defaults.emoticons
            skinTone = (try? c.decodeIfPresent(SkinTone.self, forKey: .skinTone)) ?? defaults.skinTone
            gender = (try? c.decodeIfPresent(Gender.self, forKey: .gender)) ?? defaults.gender
        }

        enum CodingKeys: String, CodingKey { case shortcodes, emoticons, skinTone, gender }

        public enum SkinTone: String, Codable, Sendable, CaseIterable, Identifiable {
            /// The default yellow.
            case none, light, mediumLight, medium, mediumDark, dark
            public var id: Self { self }
            public var modifier: Unicode.Scalar? {
                switch self {
                case .none: nil
                case .light: "\u{1F3FB}"
                case .mediumLight: "\u{1F3FC}"
                case .medium: "\u{1F3FD}"
                case .mediumDark: "\u{1F3FE}"
                case .dark: "\u{1F3FF}"
                }
            }
        }

        public enum Gender: String, Codable, Sendable, CaseIterable, Identifiable {
            case neutral, woman, man
            public var id: Self { self }
            public var sign: Unicode.Scalar? {
                switch self {
                case .neutral: nil
                case .woman: "\u{2640}"
                case .man: "\u{2642}"
                }
            }
        }
    }
}
