import Foundation

/// One app's rules across Mindora, as a row of Context › Apps (D4). Autocomplete's app rules, the
/// call rules and dictation's styles were three lists of the same apps; the table shows them as one
/// row per app and writes each change back where it has always been stored, so nothing in
/// `config.json` moves.
public struct AppRuleRow: Sendable, Equatable, Identifiable {
    /// Whether autocomplete runs here: Mindora's default for the app (by its category), or your
    /// choice.
    public enum Suggest: String, Sendable, CaseIterable {
        case `default`, on, off

        init(_ enabled: Bool?) { self = enabled.map { $0 ? .on : .off } ?? .default }
        var enabled: Bool? { self == .default ? nil : self == .on }
    }

    /// The app's bundle ID, or `call:<id>` for a call place with no app of its own (Meet, a
    /// browser call).
    public var id: String
    public var suggest: Suggest
    /// Keep this app's typing in your history; nil follows the history setting.
    public var remember: Bool?
    /// Always the suggestion card here, never inline grey text.
    public var card: Bool
    /// The call app this row is, if any, and its rule (missing in the settings means ask).
    public var callApp: String?
    public var call: CallRule?
    /// Your dictation style here; nil uses Mindora's built-in one for the app.
    public var style: DictationStyle?
    /// A password manager or a banking app: autocomplete stays off, whatever is chosen (D4).
    public var locked = false

    public var isCallOnly: Bool { id.hasPrefix("call:") }

    public init(
        id: String, suggest: Suggest, remember: Bool?, card: Bool, callApp: String?, call: CallRule?, style: DictationStyle?, locked: Bool = false
    ) {
        self.id = id
        self.suggest = suggest
        self.remember = remember
        self.card = card
        self.callApp = callApp
        self.call = call
        self.style = style
        self.locked = locked
    }
}

public enum AppRulesTable {
    /// The Mac apps of the call apps, so a call rule sits on its app's row.
    public static let callAppBundles: [String: String] = [
        "teams": "com.microsoft.teams2", "zoom": "us.zoom.xos", "webex": "com.cisco.webexmeetingsapp",
        "slack": "com.tinyspeck.slackmacgap", "facetime": "com.apple.FaceTime", "discord": "com.hnc.Discord",
        "whatsapp": "net.whatsapp.WhatsApp",
    ]
    /// Call places without an app of their own.
    public static let callOnly = ["meet", "browser"]

    /// Never turned on from the table: password managers and banking apps (review fix).
    public static func isLocked(_ bundleID: String) -> Bool {
        let category = AutocompletePolicy(settings: MindoraConfig.Autocomplete()).denial(bundleID: bundleID, secure: false)
        return category == .passwordManager || category == .banking
    }

    /// The call app a bundle ID belongs to, as call detection matches it (old Teams, WhatsApp's
    /// two apps…); browsers have their own row.
    static func callApp(for bundleID: String) -> String? {
        guard let app = CallApp.from(bundleID: bundleID), app != .browser else { return nil }
        return app.id
    }

    /// One row per app with a rule anywhere, plus the call apps that are installed (`isApp`) or
    /// have a rule, and the two call places without an app. `isApp` says whether a key names an
    /// installed app: a dictation style for a website isn't an app row (review fix).
    public static func rows(_ config: MindoraConfig, isApp: (String) -> Bool = { _ in false }) -> [AppRuleRow] {
        let rules = config.meetings.detection.rules
        var candidates = Array(config.autocomplete.apps.keys)
        candidates += config.dictation.styles.keys.filter { config.autocomplete.apps[$0] != nil || isApp($0) }
        candidates += callAppBundles.filter { rules[$0.key] != nil || isApp($0.value) }.map(\.value)
        // One row per app whatever the key's case: the first spelling wins.
        var seen = Set<String>()
        let ids = candidates.sorted().filter { seen.insert($0.lowercased()).inserted }
        // A call app's rule sits on one row only, the first of its bundles.
        var callRowTaken = Set<String>()
        var rows = ids.map { id -> AppRuleRow in
            let rule = config.autocomplete.apps[id]
            var callApp = callApp(for: id)
            if let app = callApp, !callRowTaken.insert(app).inserted { callApp = nil }
            return AppRuleRow(
                id: id, suggest: .init(rule?.enabled), remember: rule?.record, card: rule?.inline == false,
                callApp: callApp, call: callApp.map { rules[$0] ?? .ask },
                style: config.dictation.styles[id], locked: isLocked(id))
        }
        rows += callOnly.map { app in
            AppRuleRow(id: "call:\(app)", suggest: .default, remember: nil, card: false, callApp: app, call: rules[app] ?? .ask, style: nil)
        }
        return rows
    }

    /// Writes a row back where each of its parts is kept. Parts left at their default are removed,
    /// so an untouched app leaves no trace in `config.json`.
    public static func apply(_ row: AppRuleRow, to config: inout MindoraConfig) {
        if let callApp = row.callApp {
            let rule = row.call ?? .ask
            config.meetings.detection.rules[callApp] = rule == .ask ? nil : rule
        }
        guard !row.isCallOnly else { return }
        var rule = config.autocomplete.apps[row.id] ?? MindoraConfig.Autocomplete.AppRule()
        // A locked app keeps autocomplete off: only Default or Off are taken (review fix).
        if !(row.locked && row.suggest == .on) { rule.enabled = row.suggest.enabled }
        // Default or On turns an app back on fully: setting `enabled` ends an overlay's "Turn off in
        // <app>" hold over your website rules (M3.13).
        rule.record = row.remember
        // Card on writes inline off; card off clears only that, keeping an "inline: true" you set
        // for an app whose adapter defaults to the card (review fix).
        if row.card { rule.inline = false } else if rule.inline == false { rule.inline = nil }
        let empty = MindoraConfig.Autocomplete.AppRule()
        config.autocomplete.apps[row.id] = rule == empty ? nil : rule
        config.dictation.styles[row.id] = row.style
    }

    /// Back to Mindora's defaults for the app: its autocomplete rule (with any caret or
    /// accessibility tweaks), its dictation style and, for a call app, its call rule.
    public static func reset(_ id: String, in config: inout MindoraConfig) {
        config.autocomplete.apps[id] = nil
        config.dictation.styles[id] = nil
        let callApp = id.hasPrefix("call:") ? String(id.dropFirst(5)) : callApp(for: id)
        if let callApp { config.meetings.detection.rules[callApp] = nil }
    }
}
