import Foundation

/// Another tool that watches or remaps keys, or draws its own suggestions, and so may fight with
/// autocomplete over Tab, ` or Esc (PLAN.md §8).
public struct AutocompleteConflict: Codable, Sendable, Equatable {
    public var tool: String
    public var warning: String

    public init(tool: String, warning: String) {
        self.tool = tool
        self.warning = warning
    }
}

/// Spots conflicting tools among the running apps and processes.
public enum ConflictDetector {
    struct Known: Sendable {
        var tool: String
        /// Bundle ID prefixes, lowercased.
        var bundlePrefixes: [String]
        /// App or process name prefixes, lowercased (process names are cut to 16 characters).
        var namePrefixes: [String]
        var warning: String
    }

    static let known: [Known] = [
        Known(
            tool: "Grammarly", bundlePrefixes: ["com.grammarly."], namePrefixes: ["grammarly"],
            warning: "Grammarly draws its own suggestions in text fields and can take Tab: turn it off in apps where you use Mindora's autocomplete."),
        Known(
            tool: "Karabiner-Elements", bundlePrefixes: ["org.pqrs."], namePrefixes: ["karabiner"],
            warning: "Karabiner-Elements changes keys before Mindora sees them: check that Tab, ` and Esc aren't remapped."),
        Known(
            tool: "TextExpander", bundlePrefixes: ["com.smileonmymac.textexpander", "com.textexpander."], namePrefixes: ["textexpander"],
            warning: "TextExpander also watches what you type: make sure Tab isn't one of its expansion keys."),
        Known(
            tool: "espanso", bundlePrefixes: ["com.federicoterzi.espanso"], namePrefixes: ["espanso"],
            warning: "espanso also watches what you type: make sure Tab isn't one of its triggers."),
        Known(
            tool: "Typinator", bundlePrefixes: ["com.ergonis.typinator"], namePrefixes: ["typinator"],
            warning: "Typinator also watches what you type: make sure Tab isn't one of its expansion keys."),
        Known(
            tool: "Cotypist", bundlePrefixes: ["app.cotypist", "com.cotypist"], namePrefixes: ["cotypist"],
            warning: "Cotypist also completes text and takes Tab: quit it while you use Mindora's autocomplete."),
    ]

    /// Tools that complete text themselves and take Tab: Mindora pauses while one runs.
    public static let exclusive: Set<String> = ["Cotypist"]

    /// Whether a running app (by bundle ID or name) is `tool`, as detection finds it: the same
    /// prefixes, so a button that quits it finds the app that paused autocomplete (review fix).
    public static func isTool(_ tool: String, bundleID: String?, name: String?) -> Bool {
        guard let known = known.first(where: { $0.tool == tool }) else { return name == tool }
        if let id = bundleID?.lowercased(), known.bundlePrefixes.contains(where: { id.hasPrefix($0) }) { return true }
        if let name = name?.lowercased(), known.namePrefixes.contains(where: { name.hasPrefix($0) }) { return true }
        return false
    }

    /// One warning per tool found running, in the table's order.
    public static func detect(_ running: [RunningAppInfo]) -> [AutocompleteConflict] {
        let bundles = running.compactMap { $0.bundleID?.lowercased() }
        let names = running.compactMap { $0.name?.lowercased() }
        return known.filter { tool in
            bundles.contains { id in tool.bundlePrefixes.contains { id.hasPrefix($0) } }
                || names.contains { name in tool.namePrefixes.contains { name.hasPrefix($0) } }
        }.map { AutocompleteConflict(tool: $0.tool, warning: $0.warning) }
    }
}
