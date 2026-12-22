import Foundation

/// How autocomplete reads one app (M3.2): which caret method it answers, whether it needs
/// `AXManualAccessibility`, where its recipient or thread hints are, and whether it's on by default.
public struct AppAdapter: Sendable, Equatable {
    /// Where an app keeps hints about who you're writing to.
    public enum HintSource: String, Codable, Sendable, CaseIterable {
        /// Mail-style To, Cc and Subject fields in the window.
        case mailHeaders
        /// The window title names the chat or channel (`titleStyle` says how).
        case windowTitle
        /// The first heading in the window: a chat's header in web and Electron apps.
        case heading
    }

    /// How a window title names its conversation.
    public enum TitleStyle: String, Codable, Sendable {
        /// "general (Channel) - Acme - Slack"
        case slack
        /// "Chat | Priya Sharma | Microsoft Teams"
        case teams
        /// "#general | Acme - Discord"
        case discord
    }

    public var id: String
    public var name: String
    /// Exact bundle IDs, compared without case. An entry ending in "." is a prefix ("com.jetbrains.").
    public var bundleIDs: [String]
    /// Web hosts, for adapters of a site inside any browser ("mail.google.com").
    public var hosts: [String]
    /// The caret methods to try, best first.
    public var caret: [CaretSource]
    /// Chromium inside the app (Electron, WebView2): its tree appears only once
    /// `AXManualAccessibility` is set on the app. (`AXEnhancedUserInterface` is never used: it
    /// breaks window managers.)
    public var manualAccessibility: Bool
    public var hints: [HintSource]
    public var titleStyle: TitleStyle?
    /// Denied by default (terminals, editors, password managers, banking, remote desktops), unless
    /// you turn it on in `autocomplete.apps`.
    public var denyCategory: DenyReason?
    /// How far its caret rectangles can be trusted, 0…1.
    public var caretReliability: Double
    /// Inline ghost text is fine here; false means a mirror card always.
    public var inline: Bool

    public init(
        id: String, name: String, bundleIDs: [String] = [], hosts: [String] = [], caret: [CaretSource] = [.native, .textMarker],
        manualAccessibility: Bool = false, hints: [HintSource] = [], titleStyle: TitleStyle? = nil, denyCategory: DenyReason? = nil,
        caretReliability: Double = 1, inline: Bool = true
    ) {
        self.id = id
        self.name = name
        self.bundleIDs = bundleIDs
        self.hosts = hosts
        self.caret = caret
        self.manualAccessibility = manualAccessibility
        self.hints = hints
        self.titleStyle = titleStyle
        self.denyCategory = denyCategory
        self.caretReliability = caretReliability
        self.inline = inline
    }

    /// Any app without an adapter of its own: native caret first, then text markers.
    public static let generic = AppAdapter(id: "generic", name: "Other apps")

    /// Any other app built on Chromium (Electron, or the Chromium Embedded Framework): text markers
    /// first, as in the browsers, and its tree asked for when nothing has focus yet.
    public static let chromiumApp = AppAdapter(
        id: "chromium-app", name: "Other Chromium apps", caret: [.textMarker, .native], manualAccessibility: true)

    func matches(bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return bundleIDs.contains { entry in
            let entry = entry.lowercased()
            return entry.hasSuffix(".") ? id.hasPrefix(entry) : id == entry
        }
    }

    func matches(host: String) -> Bool {
        let host = host.lowercased()
        return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

extension AppAdapter {
    private static let chromium: [CaretSource] = [.textMarker, .native]

    /// The built-in table: S2's target apps, the browsers, and the categories denied by default.
    public static let builtIn: [AppAdapter] = [
        // Native apps.
        AppAdapter(id: "notes", name: "Notes", bundleIDs: ["com.apple.Notes"]),
        AppAdapter(id: "mail", name: "Mail", bundleIDs: ["com.apple.mail"], hints: [.mailHeaders]),
        AppAdapter(id: "messages", name: "Messages", bundleIDs: ["com.apple.MobileSMS"], hints: [.heading]),
        AppAdapter(id: "pages", name: "Pages", bundleIDs: ["com.apple.iWork.Pages"]),
        AppAdapter(id: "textedit", name: "TextEdit", bundleIDs: ["com.apple.TextEdit"]),
        AppAdapter(id: "word", name: "Word", bundleIDs: ["com.microsoft.Word"]),
        AppAdapter(id: "outlook", name: "Outlook", bundleIDs: ["com.microsoft.Outlook"], hints: [.mailHeaders]),
        AppAdapter(id: "whatsapp", name: "WhatsApp", bundleIDs: ["net.whatsapp.WhatsApp", "desktop.WhatsApp"], hints: [.heading]),
        AppAdapter(id: "telegram", name: "Telegram", bundleIDs: ["ru.keepcoder.Telegram", "org.telegram.desktop"], hints: [.heading]),
        // Chromium inside (Electron, WebView2).
        AppAdapter(
            id: "teams", name: "Microsoft Teams", bundleIDs: ["com.microsoft.teams2", "com.microsoft.teams"], caret: chromium,
            manualAccessibility: true, hints: [.windowTitle, .heading], titleStyle: .teams),
        AppAdapter(
            id: "slack", name: "Slack", bundleIDs: ["com.tinyspeck.slackmacgap"], caret: chromium, manualAccessibility: true,
            hints: [.windowTitle], titleStyle: .slack),
        AppAdapter(
            id: "discord", name: "Discord", bundleIDs: ["com.hnc.Discord"], caret: chromium, manualAccessibility: true,
            hints: [.windowTitle], titleStyle: .discord),
        // The card, not inline text: in its editor the ghost drawn at the caret Chrome reports
        // vanished at the end of a line (R5a live test). Other Chromium apps (Dia's chat) are fine inline.
        AppAdapter(id: "obsidian", name: "Obsidian", bundleIDs: ["md.obsidian"], caret: chromium, manualAccessibility: true, inline: false),
        AppAdapter(id: "notion", name: "Notion", bundleIDs: ["notion.id", "notion.mail.id"], caret: chromium, manualAccessibility: true),
        AppAdapter(
            id: "signal", name: "Signal", bundleIDs: ["org.whispersystems.signal-desktop"], caret: chromium, manualAccessibility: true,
            hints: [.heading]),
        AppAdapter(id: "linear", name: "Linear", bundleIDs: ["com.linear"], caret: chromium, manualAccessibility: true),
        // Browsers: WebKit and Chromium answer text markers best.
        AppAdapter(id: "safari", name: "Safari", bundleIDs: ["com.apple.Safari", "com.apple.SafariTechnologyPreview"], caret: chromium),
        AppAdapter(
            id: "chromium-browser", name: "Chromium browsers",
            bundleIDs: [
                "com.google.Chrome", "com.google.Chrome.", "com.brave.Browser", "com.microsoft.edgemac", "com.vivaldi.Vivaldi",
                "com.operasoftware.Opera", "company.thebrowser.", "org.chromium.Chromium", "ai.perplexity.comet",
            ],
            caret: chromium, manualAccessibility: true),
        AppAdapter(id: "firefox", name: "Firefox", bundleIDs: ["org.mozilla.firefox", "app.zen-browser.zen"], caret: chromium),
        // Sites, in any browser.
        AppAdapter(id: "gmail", name: "Gmail", hosts: ["mail.google.com"], caret: chromium, hints: [.mailHeaders]),
        // Docs draws text on a canvas; with its screen-reader support on, carets are near, not exact.
        AppAdapter(id: "google-docs", name: "Google Docs", hosts: ["docs.google.com"], caret: chromium, caretReliability: 0.6, inline: false),
        AppAdapter(id: "outlook-web", name: "Outlook on the web", hosts: ["outlook.office.com", "outlook.live.com"], caret: chromium, hints: [.mailHeaders]),
        // Off by default.
        AppAdapter(
            id: "terminals", name: "Terminals",
            bundleIDs: [
                "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.", "net.kovidgoyal.kitty",
                "org.alacritty", "io.alacritty", "com.github.wez.wezterm", "co.zeit.hyper", "com.raphaelamorim.rio", "org.tabby",
                "com.termius-dmg.mac",
            ],
            denyCategory: .terminal),
        AppAdapter(
            id: "code-editors", name: "Code editors",
            bundleIDs: [
                "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.visualstudio.code.oss", "com.vscodium", "dev.zed.",
                "com.apple.dt.Xcode", "com.jetbrains.", "com.google.android.studio", "com.sublimetext.", "com.panic.Nova",
                "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf", "com.barebones.bbedit", "com.coteditor.CotEditor",
                "org.vim.MacVim", "org.gnu.Emacs", "com.qvacua.VimR",
            ],
            denyCategory: .codeEditor),
        AppAdapter(
            id: "password-managers", name: "Password managers",
            bundleIDs: [
                "com.1password.", "com.agilebits.", "com.bitwarden.desktop", "com.apple.Passwords", "com.apple.keychainaccess",
                "org.keepassxc.keepassxc", "com.lastpass.LastPass", "com.dashlane.", "in.sinew.Enpass-Desktop", "me.proton.pass.",
                "com.nordpass.", "com.keepersecurity.",
            ],
            denyCategory: .passwordManager),
        // iPhone and iPad banking apps run on Apple silicon Macs; any bundle ID with "bank" in it is caught too.
        AppAdapter(
            id: "banking", name: "Banking and payments",
            bundleIDs: ["com.sbi.", "com.axis.mobile", "net.one97.paytm", "com.phonepe.", "com.paypal.", "com.google.paisa"],
            denyCategory: .banking),
        // The same in a browser (Q5): password managers' web vaults and banks' sites, matched by the
        // page's host.
        AppAdapter(
            id: "password-manager-sites", name: "Password manager sites",
            hosts: [
                "1password.com", "1password.eu", "1password.ca", "bitwarden.com", "bitwarden.eu", "lastpass.com", "dashlane.com",
                "keepersecurity.com", "keepersecurity.eu", "nordpass.com", "pass.proton.me", "enpass.io", "passwords.google.com",
            ],
            denyCategory: .passwordManager),
        AppAdapter(
            id: "banking-sites", name: "Banking and payment sites",
            hosts: [
                "paypal.com", "chase.com", "wellsfargo.com", "citi.com", "capitalone.com", "americanexpress.com", "discover.com",
                "schwab.com", "fidelity.com", "vanguard.com", "robinhood.com", "venmo.com", "wise.com", "revolut.com",
                "hsbc.com", "hsbc.co.in", "barclays.co.uk", "santander.co.uk", "lloydsbank.com", "natwest.com",
                "onlinesbi.sbi", "sbi.co.in", "hdfcbank.com", "icicibank.com", "axisbank.com", "kotak.com", "paytm.com",
                "phonepe.com", "razorpay.com", "stripe.com",
            ],
            denyCategory: .banking),
        AppAdapter(
            id: "remote-desktops", name: "Remote desktops",
            bundleIDs: [
                "com.microsoft.rdc.", "com.teamviewer.", "com.realvnc.", "tv.parsec.", "com.philandro.anydesk", "com.apple.ScreenSharing",
                "com.jumpdesktop.", "com.citrix.", "com.vmware.horizon", "com.parallels.",
            ],
            denyCategory: .remoteDesktop),
        AppAdapter(id: "mindora", name: "Mindora", bundleIDs: ["dev.shubhamgajjar.Mindora", "dev.mindora."], denyCategory: .mindora),
    ]
}

/// Which apps autocomplete reads and how (M3.2): the adapter table plus your per-app rules.
/// Secure fields are never read, whatever the rules say.
public struct AutocompletePolicy: Sendable, Equatable {
    public var adapters: [AppAdapter]
    /// Your rules by bundle ID (`autocomplete.apps`), keys lowercased.
    public var rules: [String: MindoraConfig.Autocomplete.AppRule]
    /// Only apps your rules turn on are allowed (M3.3: completions turned off, except the apps you
    /// listed); every other app is `.userDisabled`, and no text is read there.
    public var onlyListed: Bool
    /// Private browsing windows may be read (`autocomplete.privateWindows`; off by default).
    public var readsPrivateWindows: Bool
    /// Your website rules (M3.9), by domain.
    public var sites: [String: MindoraConfig.Autocomplete.SiteRule]
    /// Apps paused or turned on for a few minutes (the toggle shortcut, the accessory menu), by
    /// bundle ID: a short-lived choice made in that app, so it beats every rule but a password
    /// field (review fix: a website rule used to override a pause).
    public var overrides: [String: Bool]

    public init(
        adapters: [AppAdapter] = AppAdapter.builtIn, rules: [String: MindoraConfig.Autocomplete.AppRule] = [:], onlyListed: Bool = false,
        readsPrivateWindows: Bool = false, sites: [String: MindoraConfig.Autocomplete.SiteRule] = [:], overrides: [String: Bool] = [:]
    ) {
        self.adapters = adapters
        self.rules = Dictionary(rules.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, last in last })
        self.onlyListed = onlyListed
        self.readsPrivateWindows = readsPrivateWindows
        self.sites = sites
        self.overrides = Dictionary(overrides.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, last in last })
    }

    /// Everything the `autocomplete` settings decide (review fix: the scripting probes used to build
    /// a policy from the app rules alone, ignoring website rules and "completions off").
    public init(settings: MindoraConfig.Autocomplete, overrides: [String: Bool] = [:]) {
        self.init(
            rules: settings.apps, onlyListed: !settings.enabled, readsPrivateWindows: settings.privateWindows, sites: settings.sites,
            overrides: overrides)
    }

    /// Whether any rule turns completions on somewhere (an app, a website or a temporary override),
    /// so the field is watched even while completions are off everywhere else.
    public var turnsSomethingOn: Bool {
        rules.values.contains { $0.enabled == true } || sites.values.contains { $0.enabled == true } || overrides.values.contains(true)
    }

    /// Your rule for a page's host: the most specific domain that covers it.
    public func siteRule(for host: String?) -> MindoraConfig.Autocomplete.SiteRule? {
        guard let host = host.flatMap(MindoraConfig.Autocomplete.SiteRule.domain) else { return nil }
        return sites.filter { host == $0.key || host.hasSuffix("." + $0.key) }.max { $0.key.count < $1.key.count }?.value
    }

    /// The adapter for an app, or for the site it shows (a browser's page host wins over the
    /// browser's own adapter); `.generic` when none matches, or `.chromiumApp` for an app found to
    /// embed Chromium. Your rule's caret and inline choices are applied on top.
    public func adapter(for bundleID: String?, host: String? = nil, chromiumInside: Bool = false) -> AppAdapter {
        var adapter: AppAdapter
        if let host, !host.isEmpty, let site = adapters.first(where: { !$0.hosts.isEmpty && $0.matches(host: host) }) {
            adapter = site
        } else if let bundleID, let app = adapters.first(where: { $0.matches(bundleID: bundleID) }) {
            adapter = app
        } else {
            adapter = chromiumInside ? .chromiumApp : .generic
        }
        if let bundleID, let rule = rules[bundleID.lowercased()] {
            if let caret = rule.caret { adapter.caret = [caret] + adapter.caret.filter { $0 != caret } }
            if let inline = rule.inline { adapter.inline = inline }
            if let manual = rule.manualAccessibility { adapter.manualAccessibility = manual }
        }
        return adapter
    }

    /// Why an app or field is off limits, or nil when autocomplete may read it. In order: a secure
    /// field (always), no app, your website rule (M3.9), the built-in site list, your app rule,
    /// `onlyListed`, the built-in deny categories (with "bank" anywhere in a bundle ID counting as banking).
    public func denial(bundleID: String?, host: String? = nil, secure: Bool) -> DenyReason? {
        if secure { return .secureField }
        guard let bundleID, !bundleID.isEmpty else { return .noApp }
        if let override = overrides[bundleID.lowercased()] { return override ? nil : .userDisabled }
        // Turned off from the overlay ("Turn off in <app>", M3.13): off everywhere in the app, its
        // websites too, until it's turned back on in Context → Apps.
        if let rule = rules[bundleID.lowercased()], rule.enabled == false, rule.overSites == true { return .userDisabled }
        // Your website rule is the most specific choice: it beats the browser's rule both ways.
        if let enabled = siteRule(for: host)?.enabled { return enabled ? nil : .userDisabled }
        // The page's site first (Q5: the host was passed in and never looked at), so a browser you
        // turned on still never reads a bank or password vault.
        if let host = host?.lowercased(), !host.isEmpty {
            if let site = adapters.first(where: { !$0.hosts.isEmpty && $0.matches(host: host) }), let category = site.denyCategory {
                return category
            }
        }
        if let enabled = rules[bundleID.lowercased()]?.enabled { return enabled ? nil : .userDisabled }
        if onlyListed { return .userDisabled }
        if let category = adapter(for: bundleID, host: nil).denyCategory { return category }
        if bundleID.lowercased().contains("bank") { return .banking }
        return nil
    }
}

// MARK: - Window-title hints

/// Reads the conversation out of a chat app's window title.
public enum ThreadTitle {
    /// Hints from `title` in an app whose titles follow `style`. Unread markers and the app's own
    /// name are dropped; values are cut to `ContextHint.valueLimit`.
    public static func hints(from title: String, style: AppAdapter.TitleStyle) -> [ContextHint] {
        var title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // Unread markers: "* general", "! general", "(3) general".
        while let first = title.first, first == "*" || first == "!" {
            title = String(title.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        if title.hasPrefix("("), let close = title.firstIndex(of: ")"), title[title.index(after: title.startIndex)..<close].allSatisfy(\.isNumber) {
            title = String(title[title.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        }
        let hints: [ContextHint]
        switch style {
        case .slack:
            var parts = split(title, by: [" - ", " | "])
            parts.removeAll { $0.caseInsensitiveCompare("Slack") == .orderedSame }
            guard let first = parts.first else { return [] }
            let thread = strip(first, suffixes: ["(Channel)", "(DM)", "(Private)", "(Group)"])
            let isDM = first.hasSuffix("(DM)")
            hints = [ContextHint(isDM ? .thread : .channel, thread)] + (parts.count > 1 ? [ContextHint(.workspace, parts[1])] : [])
        case .teams:
            var parts = split(title, by: [" | "])
            let sections: Set<String> = ["microsoft teams", "chat", "activity", "calendar", "teams", "calls", "files", "meet"]
            parts.removeAll { sections.contains($0.lowercased()) }
            hints = parts.first.map { [ContextHint(.thread, $0)] } ?? []
        case .discord:
            var parts = split(title, by: [" | ", " - "])
            parts.removeAll { $0.caseInsensitiveCompare("Discord") == .orderedSame }
            guard let first = parts.first else { return [] }
            let isChannel = first.hasPrefix("#")
            hints = [ContextHint(isChannel ? .channel : .thread, isChannel ? String(first.dropFirst()) : first)]
                + (parts.count > 1 ? [ContextHint(.workspace, parts[1])] : [])
        }
        return hints.compactMap { hint in
            let value = hint.value.trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { return nil }
            return ContextHint(hint.kind, String(value.prefix(ContextHint.valueLimit)))
        }
    }

    private static func split(_ text: String, by separators: [String]) -> [String] {
        var parts = [text]
        for separator in separators {
            parts = parts.flatMap { $0.components(separatedBy: separator) }
        }
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func strip(_ text: String, suffixes: [String]) -> String {
        for suffix in suffixes where text.hasSuffix(suffix) {
            return String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
        }
        return text
    }
}
