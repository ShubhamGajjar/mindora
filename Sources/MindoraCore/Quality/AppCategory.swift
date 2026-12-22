import Foundation

/// The kind of app text goes into (MQ1, MQ5): counts are split by it, and style cards and word
/// counts are kept per kind. Worked out from the bundle ID, or a browser page's host, with the
/// same built-in tables dictation's styles use; your own style overrides don't change it.
public enum AppCategory: String, Codable, Sendable, CaseIterable, Identifiable {
    case chat, email, notes, documents, code, other

    public var id: Self { self }

    public var title: String {
        switch self {
        case .chat: "Chat"
        case .email: "Email"
        case .notes: "Notes"
        case .documents: "Documents"
        case .code: "Code"
        case .other: "Other"
        }
    }

    /// Notes and document apps, by bundle ID prefix (lowercased); chat, email and code come from
    /// `DictationStyles.apps`.
    static let apps: [(prefix: String, category: AppCategory)] = [
        ("com.apple.notes", .notes), ("md.obsidian", .notes), ("notion.id", .notes), ("net.shinyfrog.bear", .notes),
        ("com.agiletortoise.drafts", .notes), ("com.craft.", .notes), ("com.logseq.", .notes), ("com.apple.reminders", .notes),
        ("com.apple.iwork.pages", .documents), ("com.microsoft.word", .documents), ("com.apple.textedit", .documents),
        ("com.microsoft.powerpoint", .documents), ("com.apple.iwork.keynote", .documents), ("com.ulyssesapp.", .documents),
        ("com.literatureandlatte.", .documents),
    ]

    static let sites: [(host: String, category: AppCategory)] = [
        ("docs.google.com", .documents), ("notion.so", .notes), ("www.notion.so", .notes), ("keep.google.com", .notes),
        ("github.com", .code), ("gitlab.com", .code), ("colab.research.google.com", .code),
    ]

    /// The category for an app (its bundle ID) and, in a browser, the page (a URL or a bare host).
    public static func of(bundleID: String?, url: String? = nil) -> AppCategory {
        let host = DictationStyles.host(of: url)
        if let host {
            if let site = sites.filter({ host == $0.host || host.hasSuffix("." + $0.host) }).max(by: { $0.host.count < $1.host.count }) {
                return site.category
            }
            if let style = DictationStyles.best(DictationStyles.sites.map { ($0.host, $0.style) }, matching: host), let category = category(of: style) {
                return category
            }
        }
        guard let bundle = bundleID?.lowercased(), !bundle.isEmpty else { return .other }
        if let app = apps.filter({ bundle.hasPrefix($0.prefix) }).max(by: { $0.prefix.count < $1.prefix.count }) { return app.category }
        if let styled = DictationStyles.apps.filter({ bundle.hasPrefix($0.prefix) }).max(by: { $0.prefix.count < $1.prefix.count }),
            let category = category(of: styled.style)
        {
            return category
        }
        return .other
    }

    /// Chat is Casual, email Formal, code Verbatim; Neutral says nothing.
    static func category(of style: DictationStyle) -> AppCategory? {
        switch style {
        case .casual: .chat
        case .formal: .email
        case .verbatim: .code
        case .neutral: nil
        }
    }
}
