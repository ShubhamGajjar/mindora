import Foundation

/// Which style dictated text is written in where it goes (M2.2): Casual in chat apps, Formal in
/// email, Verbatim in terminals and code editors, Neutral elsewhere; in a browser, by the page's
/// host. Your styles (`dictation.styles`, keyed by bundle ID or host) win over the built-in ones.
public enum DictationStyles {
    /// Built-in styles by bundle ID, lowercased; an entry also covers IDs it begins
    /// ("com.microsoft.teams" covers the new Teams, "com.jetbrains." every JetBrains IDE).
    static let apps: [(prefix: String, style: DictationStyle)] = [
        // Chat.
        ("com.tinyspeck.slackmacgap", .casual), ("net.whatsapp.whatsapp", .casual), ("desktop.whatsapp", .casual),
        ("com.apple.mobilesms", .casual), ("com.hnc.discord", .casual), ("ru.keepcoder.telegram", .casual),
        ("org.telegram.desktop", .casual), ("com.microsoft.teams", .casual), ("org.whispersystems.signal-desktop", .casual),
        // Email.
        ("com.apple.mail", .formal), ("com.microsoft.outlook", .formal), ("com.readdle.smartemail", .formal),
        ("com.readdle.sparkdesktop", .formal), ("com.superhuman.", .formal), ("com.mimestream.", .formal),
        ("it.bloop.airmail", .formal), ("org.mozilla.thunderbird", .formal),
        // Terminals.
        ("com.apple.terminal", .verbatim), ("com.googlecode.iterm2", .verbatim), ("com.mitchellh.ghostty", .verbatim),
        ("dev.warp.", .verbatim), ("net.kovidgoyal.kitty", .verbatim), ("com.github.wez.wezterm", .verbatim),
        ("org.alacritty", .verbatim), ("io.alacritty", .verbatim), ("co.zeit.hyper", .verbatim),
        // Code editors (Cursor's ID is ToDesktop's).
        ("com.apple.dt.xcode", .verbatim), ("com.microsoft.vscode", .verbatim), ("com.vscodium", .verbatim),
        ("com.todesktop.230313mzl4w4u92", .verbatim), ("dev.zed.", .verbatim), ("com.jetbrains.", .verbatim),
        ("com.google.android.studio", .verbatim), ("com.sublimetext.", .verbatim), ("com.exafunction.windsurf", .verbatim),
        ("com.panic.nova", .verbatim),
    ]

    /// Built-in styles by host; an entry also covers its subdomains.
    static let sites: [(host: String, style: DictationStyle)] = [
        ("mail.google.com", .formal), ("outlook.live.com", .formal), ("outlook.office.com", .formal),
        ("outlook.office365.com", .formal), ("outlook.cloud.microsoft", .formal), ("mail.yahoo.com", .formal),
        ("mail.proton.me", .formal), ("app.fastmail.com", .formal),
        ("web.whatsapp.com", .casual), ("app.slack.com", .casual), ("discord.com", .casual), ("web.telegram.org", .casual),
        ("messenger.com", .casual), ("teams.microsoft.com", .casual), ("teams.live.com", .casual), ("chat.google.com", .casual),
        ("github.com", .neutral), ("colab.research.google.com", .neutral), ("docs.google.com", .neutral),
    ]

    /// The style for `target`: your style for the page's host, then for the app, then the built-in
    /// one for the app (an app's own web view doesn't count as a website), then for the host.
    /// `fallback`: the style where nothing else says (B6's Style: Clean by default).
    public static func style(for target: InsertionTarget, overrides: [String: DictationStyle] = [:], fallback: DictationStyle = .neutral) -> DictationStyle {
        let bundle = target.bundleID?.lowercased()
        let host = Self.host(of: target.url)
        let yours = overrides.map { (key: $0.key.trimmingCharacters(in: .whitespaces).lowercased(), style: $0.value) }
        if let host, let style = best(yours.compactMap { entry in Self.host(of: entry.key).map { ($0, entry.style) } }, matching: host) {
            return style
        }
        if let bundle {
            if let exact = yours.first(where: { $0.key == bundle }) { return exact.style }
            // "com.jetbrains" covers "com.jetbrains.pycharm".
            if let family = yours.filter({ bundle.hasPrefix($0.key + ".") }).max(by: { $0.key.count < $1.key.count }) { return family.style }
            if let app = apps.filter({ bundle.hasPrefix($0.prefix) }).max(by: { $0.prefix.count < $1.prefix.count }) { return app.style }
        }
        if let host, let style = best(sites.map { ($0.host, $0.style) }, matching: host) { return style }
        return fallback
    }

    /// The most specific entry for `host`: itself, else its nearest parent domain.
    static func best(_ entries: [(String, DictationStyle)], matching host: String) -> DictationStyle? {
        entries.filter { host == $0.0 || host.hasSuffix("." + $0.0) }.max { $0.0.count < $1.0.count }?.1
    }

    /// "https://www.mail.google.com/mail/u/0" → "mail.google.com"; a bare host passes through.
    public static func host(of url: String?) -> String? {
        guard let url = url?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty, !url.contains(" ") else { return nil }
        let parsed = url.contains("://") ? URL(string: url)?.host() : URL(string: "https://" + url)?.host()
        guard var host = parsed?.lowercased(), host.contains(".") else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    /// How a style asks the model to write (M2.2).
    static func rules(for style: DictationStyle) -> String {
        switch style {
        case .casual:
            """
            Casual, for a chat message: relaxed and natural, the way people text, with contractions; a final period \
            can go. Still punctuate: capitals at sentence starts and for "I", commas where they help, question marks \
            on questions. Keep the speaker's tone and slang.
            """
        case .formal:
            """
            Formal, for an email or a document: complete, grammatical sentences with standard capitals and \
            punctuation; polite and professional; no slang or text-speak.
            """
        case .neutral:
            "Neutral: clean, correctly punctuated sentences in the speaker's own words and tone."
        case .verbatim:
            "Verbatim: exactly the words said, in the same order."
        }
    }

    /// The same for command mode, where Verbatim apps (terminals, editors) want plain text or code.
    static func commandRules(for style: DictationStyle) -> String {
        style == .verbatim
            ? "This is a terminal or a code editor: write plain text or code exactly as it should appear, with no Markdown and no code fences."
            : rules(for: style)
    }
}
