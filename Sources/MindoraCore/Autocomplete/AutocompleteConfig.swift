import Foundation

extension MindoraConfig {
    /// Autocomplete (Phase 3): the `autocomplete` section of `config.json`. Read leniently: a bad
    /// hand edit costs only the value it broke.
    ///
    /// ```json
    /// "autocomplete": {
    ///   "enabled": true, "before": 1500, "after": 300,
    ///   "apps": { "com.mitchellh.ghostty": true, "com.apple.mail": { "enabled": false }, "com.tinyspeck.slackmacgap": { "caret": "native", "inline": false } },
    ///   "insideText": false, "length": "medium", "typoGuard": true, "fixSpelling": true, "model": null, "accessoryButton": false,
    ///   "shortcuts": { … }   // AutocompleteShortcuts (M3.3)
    /// }
    /// ```
    public struct Autocomplete: Codable, Sendable, Equatable {
        /// On by default since M3.3 draws suggestions (M3.2 kept it off). Off: only apps turned on
        /// in `apps` complete (`AutocompletePolicy.onlyListed`).
        public var enabled = true
        /// Characters of context before and after the caret.
        public var before = 1500
        public var after = 300
        /// Your rules by bundle ID, over the built-in adapters and deny categories.
        public var apps: [String: AppRule] = [:]
        /// Your rules by website (M3.9): a domain covers its subdomains ("google.com" covers
        /// "docs.google.com"), and the most specific one counts. Over the browser's own rule and the
        /// built-in site list.
        public var sites: [String: SiteRule] = [:]
        /// Suggest even when text follows the caret on the same line (M3.3).
        public var insideText = false
        /// How long suggestions run (M3.3).
        public var length = CompletionLength.medium
        /// No suggestion while the word at the caret looks misspelled (M3.3).
        public var typoGuard = true
        /// Show a likely fix for a misspelled word; Tab swaps it in (M3.3b). Over `typoGuard`'s
        /// wait when a fix exists.
        public var fixSpelling = true
        /// The GGUF file to complete with; nil picks one automatically (`AutocompleteModels.automatic`).
        public var model: String?
        /// A small button by the focused field with Mindora's autocomplete menu (M3.3; off by default).
        public var accessoryButton = false
        /// Accept keys, Escape and the global shortcuts (M3.3).
        public var shortcuts = AutocompleteShortcuts()
        /// Typing history, word choice, custom instructions and vault learning (M3.4).
        public var personalization = Personalization()
        /// Private browsing windows (Safari Private, Chrome or Dia Incognito, Edge InPrivate) are
        /// read like any other: off by default, so nothing in them is read, suggested or learned from.
        public var privateWindows = false
        /// Read the conversation above a short text box (chat apps, a web page's message box) as
        /// context for suggestions (R5b). Read on a pause, kept in memory only.
        public var conversationContext = true
        /// Emoji as you type (M3.7).
        public var emoji = Emoji()
        /// Lighter autocomplete on battery power (M3.8).
        public var battery = Battery()
        /// Experiments (M3.11), off by default.
        public var labs = Labs()
        /// The toolbar under selected text (M3.12): synonyms, Rewrite, Casual, Formal, Shorter, Fix.
        public var selectionActions = true
        /// Where suggestions show (M3.14): inline at the cursor with the notch as the fallback (the
        /// default, the user's choice, 2026-12-23), or always in the notch.
        public var place = Place.cursor
        /// The same for the pill, chosen on its own page: `notch` here means always in the pill.
        public var pillPlace = Place.cursor

        public enum Place: String, Codable, Sendable, CaseIterable {
            case notch, cursor
        }

        public static let beforeRange = 100...8_000
        public static let afterRange = 0...2_000

        public init(
            enabled: Bool = true, before: Int = 1500, after: Int = 300, apps: [String: AppRule] = [:], insideText: Bool = false,
            length: CompletionLength = .medium, typoGuard: Bool = true, fixSpelling: Bool = true, model: String? = nil, accessoryButton: Bool = false,
            shortcuts: AutocompleteShortcuts = AutocompleteShortcuts(), personalization: Personalization = Personalization()
        ) {
            self.enabled = enabled
            self.before = min(max(before, Self.beforeRange.lowerBound), Self.beforeRange.upperBound)
            self.after = min(max(after, Self.afterRange.lowerBound), Self.afterRange.upperBound)
            self.apps = apps
            self.insideText = insideText
            self.length = length
            self.typoGuard = typoGuard
            self.fixSpelling = fixSpelling
            self.model = model
            self.accessoryButton = accessoryButton
            self.shortcuts = shortcuts
            self.personalization = personalization
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = Autocomplete()
            enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? defaults.enabled
            let before = (try? c.decodeIfPresent(Int.self, forKey: .before)) ?? defaults.before
            let after = (try? c.decodeIfPresent(Int.self, forKey: .after)) ?? defaults.after
            self.before = min(max(before, Self.beforeRange.lowerBound), Self.beforeRange.upperBound)
            self.after = min(max(after, Self.afterRange.lowerBound), Self.afterRange.upperBound)
            // One rule that can't be read drops that rule, not the rest.
            let rules = (try? c.decodeIfPresent([String: Lenient<AppRule>].self, forKey: .apps)) ?? [:]
            apps = rules.compactMapValues(\.value)
            let siteRules = (try? c.decodeIfPresent([String: Lenient<SiteRule>].self, forKey: .sites)) ?? [:]
            sites = Dictionary(
                siteRules.compactMap { key, rule in rule.value.flatMap { value in SiteRule.domain(key).map { ($0, value) } } },
                uniquingKeysWith: { _, last in last })
            insideText = (try? c.decodeIfPresent(Bool.self, forKey: .insideText)) ?? defaults.insideText
            length = (try? c.decodeIfPresent(CompletionLength.self, forKey: .length)) ?? defaults.length
            typoGuard = (try? c.decodeIfPresent(Bool.self, forKey: .typoGuard)) ?? defaults.typoGuard
            fixSpelling = (try? c.decodeIfPresent(Bool.self, forKey: .fixSpelling)) ?? defaults.fixSpelling
            let model = (try? c.decodeIfPresent(String.self, forKey: .model))?.trimmingCharacters(in: .whitespaces)
            self.model = model?.isEmpty == false ? model : nil
            accessoryButton = (try? c.decodeIfPresent(Bool.self, forKey: .accessoryButton)) ?? defaults.accessoryButton
            privateWindows = (try? c.decodeIfPresent(Bool.self, forKey: .privateWindows)) ?? defaults.privateWindows
            conversationContext = (try? c.decodeIfPresent(Bool.self, forKey: .conversationContext)) ?? defaults.conversationContext
            emoji = (try? c.decodeIfPresent(Emoji.self, forKey: .emoji)) ?? defaults.emoji
            battery = (try? c.decodeIfPresent(Battery.self, forKey: .battery)) ?? defaults.battery
            labs = (try? c.decodeIfPresent(Labs.self, forKey: .labs)) ?? defaults.labs
            selectionActions = (try? c.decodeIfPresent(Bool.self, forKey: .selectionActions)) ?? defaults.selectionActions
            place = (try? c.decodeIfPresent(Place.self, forKey: .place)) ?? defaults.place
            pillPlace = (try? c.decodeIfPresent(Place.self, forKey: .pillPlace)) ?? defaults.pillPlace
            shortcuts = (try? c.decodeIfPresent(AutocompleteShortcuts.self, forKey: .shortcuts)) ?? defaults.shortcuts
            personalization = (try? c.decodeIfPresent(Personalization.self, forKey: .personalization)) ?? defaults.personalization
        }

        enum CodingKeys: String, CodingKey {
            case enabled, before, after, apps, insideText, length, typoGuard, fixSpelling, model, accessoryButton, shortcuts, personalization
            case privateWindows, conversationContext, sites, emoji, battery, labs, selectionActions, place, pillPlace
        }

        /// Experiments (M3.11): each off until turned on.
        public struct Labs: Codable, Sendable, Equatable {
            /// The model's other suggestions, listed under the one shown and picked with ⌥1, ⌥2, ⌥3.
            public var alternatives = false
            /// Synonyms for a selected word, picked with ⌥1… Replaced by the selection toolbar (M3.12):
            /// still read from old configs, but it does nothing.
            public var synonyms = false
            /// Reads on-screen text with OCR when a chat's messages can't be read otherwise (R5b; a Labs
            /// switch since B7). On by default, as it was.
            public var screenText = true

            public init(alternatives: Bool = false, synonyms: Bool = false) {
                self.alternatives = alternatives
                self.synonyms = synonyms
            }

            public init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                alternatives = (try? c.decodeIfPresent(Bool.self, forKey: .alternatives)) ?? false
                synonyms = (try? c.decodeIfPresent(Bool.self, forKey: .synonyms)) ?? false
                screenText = (try? c.decodeIfPresent(Bool.self, forKey: .screenText)) ?? true
            }

            enum CodingKeys: String, CodingKey { case alternatives, synonyms, screenText }
        }

        /// On battery power (M3.8), each of these when turned on; none by default.
        public struct Battery: Codable, Sendable, Equatable {
            /// Suggestions only when you ask (force-activate).
            public var onDemandOnly = false
            /// A smaller model: `model`, or the smallest suitable one installed.
            public var smallerModel = false
            /// The smaller model's file; nil picks the smallest plain transformer installed.
            public var model: String?
            /// Suggestions a length step shorter.
            public var shorter = false
            /// On battery, ask the model after a longer pause in your typing (B7): half as often.
            public var longerPause = false
            /// In Low Power Mode (or a hot Mac): pause suggestions, keep them on a smaller model (the
            /// default, B7), or carry on the same.
            public var lowPower = LowPowerChoice.smallerModel
            /// Under 20% battery counts as Low Power Mode (B7); on by default.
            public var lowBatteryCounts = true

            /// What autocomplete does while power is short (B7).
            public enum LowPowerChoice: String, Codable, Sendable, CaseIterable {
                case pause, smallerModel, same
            }

            public init(onDemandOnly: Bool = false, smallerModel: Bool = false, model: String? = nil, shorter: Bool = false) {
                self.onDemandOnly = onDemandOnly
                self.smallerModel = smallerModel
                self.model = model
                self.shorter = shorter
            }

            public init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                onDemandOnly = (try? c.decodeIfPresent(Bool.self, forKey: .onDemandOnly)) ?? false
                smallerModel = (try? c.decodeIfPresent(Bool.self, forKey: .smallerModel)) ?? false
                model = (try? c.decodeIfPresent(String.self, forKey: .model)).flatMap { $0?.isEmpty == false ? $0 : nil }
                shorter = (try? c.decodeIfPresent(Bool.self, forKey: .shorter)) ?? false
                longerPause = (try? c.decodeIfPresent(Bool.self, forKey: .longerPause)) ?? false
                lowPower = (try? c.decodeIfPresent(LowPowerChoice.self, forKey: .lowPower)) ?? .smallerModel
                lowBatteryCounts = (try? c.decodeIfPresent(Bool.self, forKey: .lowBatteryCounts)) ?? true
            }

            enum CodingKeys: String, CodingKey { case onDemandOnly, smallerModel, model, shorter, longerPause, lowPower, lowBatteryCounts }
        }

        /// Your choice for one website (M3.9): written as `true`/`false`, or with `record`.
        public struct SiteRule: Codable, Sendable, Equatable {
            /// On or off on this site, whatever the browser's rule.
            public var enabled: Bool?
            /// False: the typing history never records this site.
            public var record: Bool?

            public init(enabled: Bool? = nil, record: Bool? = nil) {
                self.enabled = enabled
                self.record = record
            }

            public init(from decoder: any Decoder) throws {
                if let single = try? decoder.singleValueContainer(), let enabled = try? single.decode(Bool.self) {
                    self.init(enabled: enabled)
                    return
                }
                let c = try decoder.container(keyedBy: CodingKeys.self)
                self.init(enabled: try? c.decodeIfPresent(Bool.self, forKey: .enabled), record: try? c.decodeIfPresent(Bool.self, forKey: .record))
            }

            public func encode(to encoder: any Encoder) throws {
                if let enabled, record == nil {
                    var single = encoder.singleValueContainer()
                    try single.encode(enabled)
                    return
                }
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encodeIfPresent(enabled, forKey: .enabled)
                try c.encodeIfPresent(record, forKey: .record)
            }

            enum CodingKeys: String, CodingKey { case enabled, record }

            /// A domain as rules keep it: lowercased, without a scheme, path, port or leading
            /// "www."; nil for something that isn't a domain ("https://www.Docs.google.com/x" →
            /// "docs.google.com").
            public static func domain(_ text: String) -> String? {
                var value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if let scheme = value.range(of: "://") { value = String(value[scheme.upperBound...]) }
                if let slash = value.firstIndex(where: { "/?#".contains($0) }) { value = String(value[..<slash]) }
                if let colon = value.lastIndex(of: ":") { value = String(value[..<colon]) }
                while value.hasPrefix("www.") { value.removeFirst(4) }
                while value.hasPrefix(".") { value.removeFirst() }
                let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
                guard value.contains("."), !value.hasSuffix("."), value.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
                return value
            }
        }

        /// Your choice for one app. Written as `true`/`false` (on or off), or an object with any of
        /// the fields; a field left out keeps the adapter's default.
        public struct AppRule: Codable, Sendable, Equatable {
            /// On or off here, over the built-in deny categories (a terminal can be turned on).
            /// Secure fields stay off regardless. Set to on or default from anywhere (the table,
            /// the menu bar, the app's pane), it also ends `overSites` (M3.13 review fix).
            public var enabled: Bool? {
                didSet { if enabled != false { overSites = nil } }
            }
            /// Which caret method to try first.
            public var caret: CaretSource?
            /// False: always a mirror card, never inline ghost text.
            public var inline: Bool?
            /// Set `AXManualAccessibility` on the app (Electron and other Chromium-based apps).
            public var manualAccessibility: Bool?
            /// False: the typing history never records this app (M3.4). nil records it when recording is on.
            public var record: Bool?
            /// With `enabled: false`, off on every website too, over your website rules: the
            /// overlay's "Turn off in <app>" (M3.13), the user's "won't ever suggest again". Cleared
            /// when the app is set to Default or On in Context → Apps.
            public var overSites: Bool?

            public init(
                enabled: Bool? = nil, caret: CaretSource? = nil, inline: Bool? = nil, manualAccessibility: Bool? = nil, record: Bool? = nil,
                overSites: Bool? = nil
            ) {
                self.overSites = overSites
                self.enabled = enabled
                self.caret = caret
                self.inline = inline
                self.manualAccessibility = manualAccessibility
                self.record = record
            }

            public init(from decoder: any Decoder) throws {
                if let single = try? decoder.singleValueContainer(), let enabled = try? single.decode(Bool.self) {
                    self.init(enabled: enabled)
                    return
                }
                let c = try decoder.container(keyedBy: CodingKeys.self)
                self.init(
                    enabled: try? c.decodeIfPresent(Bool.self, forKey: .enabled),
                    caret: try? c.decodeIfPresent(CaretSource.self, forKey: .caret),
                    inline: try? c.decodeIfPresent(Bool.self, forKey: .inline),
                    manualAccessibility: try? c.decodeIfPresent(Bool.self, forKey: .manualAccessibility),
                    record: try? c.decodeIfPresent(Bool.self, forKey: .record),
                    overSites: try? c.decodeIfPresent(Bool.self, forKey: .overSites))
            }

            /// Just `true` or `false` when that's all there is, as you'd write it by hand.
            public func encode(to encoder: any Encoder) throws {
                if let enabled, caret == nil, inline == nil, manualAccessibility == nil, record == nil, overSites == nil {
                    var single = encoder.singleValueContainer()
                    try single.encode(enabled)
                    return
                }
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encodeIfPresent(enabled, forKey: .enabled)
                try c.encodeIfPresent(caret, forKey: .caret)
                try c.encodeIfPresent(inline, forKey: .inline)
                try c.encodeIfPresent(manualAccessibility, forKey: .manualAccessibility)
                try c.encodeIfPresent(record, forKey: .record)
                try c.encodeIfPresent(overSites, forKey: .overSites)
            }

            enum CodingKeys: String, CodingKey {
                case enabled, caret, inline, manualAccessibility, record, overSites
            }
        }
    }
}

/// A value that decodes to nil instead of failing.
struct Lenient<Value: Decodable>: Decodable {
    var value: Value?

    init(from decoder: any Decoder) throws {
        value = try? Value(from: decoder)
    }
}
