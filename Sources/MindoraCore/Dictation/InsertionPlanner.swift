import Foundation

/// Which insertion methods to try in an app, in order: dictation's (M2.1) and autocomplete's (M3.3),
/// from one list of apps.
public enum InsertionPlanner {
    /// Apps that accept an Accessibility write and then ignore it (Chromium, Electron) or have no
    /// text field to write to (terminals): paste comes first there.
    static let pasteFirst = [
        "com.google.chrome", "com.brave.browser", "com.microsoft.edgemac", "com.vivaldi.vivaldi", "com.operasoftware.opera",
        "company.thebrowser.", "org.mozilla.firefox", "com.microsoft.vscode", "com.todesktop.", "com.tinyspeck.slackmacgap",
        "com.hnc.discord", "com.microsoft.teams", "notion.id", "md.obsidian", "net.whatsapp.whatsapp", "desktop.whatsapp",
        "com.figma.desktop", "com.linear", "com.spotify.client",
        "com.mitchellh.ghostty", "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp", "co.zeit.hyper",
        "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty", "com.github.wez.wezterm",
    ]

    /// The order for `bundleID`: what worked there last time first, then the usual order for that
    /// kind of app. Keystrokes are always the last resort.
    /// `readable` is whether the field shares its text: when it doesn't, an Accessibility write
    /// can't be checked, so paste (which can't silently go nowhere) comes first there too.
    public static func order(for bundleID: String?, remembered: InsertionMethod?, readable: Bool = true) -> [InsertionMethod] {
        let usual: [InsertionMethod] = isPasteFirst(bundleID) || !readable
            ? [.paste, .accessibility, .keystrokes]
            : [.accessibility, .paste, .keystrokes]
        guard let remembered else { return usual }
        return [remembered] + usual.filter { $0 != remembered }
    }

    /// Whether paste (dictation) or keystrokes (autocomplete) come first in `bundleID`.
    static func isPasteFirst(_ bundleID: String?) -> Bool {
        let id = bundleID?.lowercased() ?? ""
        return pasteFirst.contains(where: { id.hasPrefix($0) })
    }

    /// Autocomplete's order (M3.3). Never the clipboard: a Tab mustn't touch what you copied. Apps
    /// that accept an Accessibility write and then ignore it (the paste-first list) get keystrokes
    /// at once.
    public static func autocompleteOrder(for bundleID: String?, remembered: InsertionMethod?) -> [InsertionMethod] {
        let usual: [InsertionMethod] = isPasteFirst(bundleID) ? [.keystrokes] : [.accessibility, .keystrokes]
        guard let remembered, usual.contains(remembered) else { return usual }
        return [remembered] + usual.filter { $0 != remembered }
    }
}

/// What worked in each app, kept across launches in `insertion.json` (M2.1).
public actor InsertionMemory {
    let file: URL
    private var methods: [String: InsertionMethod]

    public init(file: URL) {
        self.file = file
        methods = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: InsertionMethod].self, from: $0) } ?? [:]
    }

    public func method(for bundleID: String?) -> InsertionMethod? {
        bundleID.flatMap { methods[$0] }
    }

    public func remember(_ method: InsertionMethod, for bundleID: String?) {
        guard let bundleID, methods[bundleID] != method else { return }
        methods[bundleID] = method
        save()
    }

    /// Forgets one app's method, or every app's when nil.
    public func forget(_ bundleID: String? = nil) {
        if let bundleID { methods[bundleID] = nil } else { methods = [:] }
        save()
    }

    public func all() -> [String: InsertionMethod] { methods }

    private func save() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(methods).write(to: file, options: .atomic)
    }
}

/// A space before dictated text when it would otherwise run into the word before the caret (M2.1).
public enum DictationSpacing {
    public static func apply(_ text: String, after before: String?) -> String {
        guard let previous = before?.last, let first = text.first else { return text }
        // Already separated, or opening a bracket or quote.
        if previous.isWhitespace || previous.isNewline || "([{\"'“‘«¿¡/-".contains(previous) { return text }
        // Punctuation attaches to what's before it.
        guard first.isLetter || first.isNumber else { return text }
        return " " + text
    }
}
