import Foundation

/// How your vault is set up, read from `.obsidian/`, so Mindora writes in your style.
/// A missing or unreadable settings file means Obsidian's default.
public struct VaultConventions: Codable, Sendable, Equatable {
    public enum LinkStyle: String, Codable, Sendable { case wikilink, markdown }
    public enum LinkPath: String, Codable, Sendable { case shortest, relative, absolute }

    public struct DailyNotes: Codable, Sendable, Equatable {
        /// The Daily notes core plugin, or Periodic Notes' daily notes, is on.
        public var enabled: Bool
        /// The folder notes go in, vault-relative; empty for the vault root.
        public var folder: String
        /// A moment.js format, such as `YYYY-MM-DD`; slashes make subfolders.
        public var format: String
        /// "Daily notes" or "Periodic Notes".
        public var source: String
    }

    public var isObsidianVault: Bool
    public var linkStyle: LinkStyle
    public var linkPath: LinkPath
    /// Obsidian's setting: `/` (vault root), `./` (beside the note), `./name` (a subfolder there) or a folder path.
    public var attachmentFolder: String
    /// Where new notes go in Obsidian: `root`, `current`, or `folder:<path>`.
    public var newNoteLocation: String
    public var dailyNotes: DailyNotes
    /// Enabled core plugins, by ID.
    public var corePlugins: [String]
    /// Enabled community plugins, by ID.
    public var communityPlugins: [String]

    /// Tasks: action items can carry `📅 2026-12-19` due dates.
    public var hasTasks: Bool { communityPlugins.contains("obsidian-tasks-plugin") }
    public var hasDataview: Bool { communityPlugins.contains("dataview") }
    public var hasTemplater: Bool { communityPlugins.contains("templater-obsidian") }
    /// Bases: Mindora's dashboards (`Meetings.base` and the rest) need it.
    public var hasBases: Bool { corePlugins.contains("bases") }

    public static let defaults = VaultConventions(
        isObsidianVault: false, linkStyle: .wikilink, linkPath: .shortest, attachmentFolder: "/", newNoteLocation: "root",
        dailyNotes: DailyNotes(enabled: false, folder: "", format: "YYYY-MM-DD", source: "Daily notes"),
        corePlugins: [], communityPlugins: [])

    /// Reads the vault's settings.
    public static func read(vault root: URL) -> VaultConventions {
        let settings = root.appending(path: ".obsidian", directoryHint: .isDirectory)
        var conventions = defaults
        conventions.isObsidianVault = Vault(root: root).isObsidianVault
        guard conventions.isObsidianVault else { return conventions }

        let app = object(settings.appending(path: "app.json"))
        conventions.linkStyle = app["useMarkdownLinks"] as? Bool == true ? .markdown : .wikilink
        conventions.linkPath = (app["newLinkFormat"] as? String).flatMap(LinkPath.init(rawValue:)) ?? .shortest
        if let folder = app["attachmentFolderPath"] as? String, !folder.isEmpty { conventions.attachmentFolder = folder }
        switch app["newFileLocation"] as? String {
        case "current": conventions.newNoteLocation = "current"
        case "folder": conventions.newNoteLocation = "folder:\(app["newFileFolderPath"] as? String ?? "")"
        default: conventions.newNoteLocation = "root"
        }

        // core-plugins.json is a list of enabled IDs in older versions, and an {id: enabled} object in newer ones.
        switch json(settings.appending(path: "core-plugins.json")) {
        case let ids as [String]: conventions.corePlugins = ids
        case let flags as [String: Bool]: conventions.corePlugins = flags.filter(\.value).map(\.key).sorted()
        default: break
        }
        conventions.communityPlugins = json(settings.appending(path: "community-plugins.json")) as? [String] ?? []

        let periodic = object(settings.appending(path: "plugins/periodic-notes/data.json"))["daily"] as? [String: Any]
        if conventions.communityPlugins.contains("periodic-notes"), let periodic, periodic["enabled"] as? Bool == true {
            conventions.dailyNotes = DailyNotes(
                enabled: true, folder: folder(periodic["folder"]), format: format(periodic["format"]), source: "Periodic Notes")
        } else {
            let daily = object(settings.appending(path: "daily-notes.json"))
            conventions.dailyNotes = DailyNotes(
                enabled: conventions.corePlugins.contains("daily-notes"), folder: folder(daily["folder"]),
                format: format(daily["format"]), source: "Daily notes")
        }
        return conventions
    }

    /// The vault-relative path of the daily note for `date`, e.g. `Daily/2026-12-15.md`.
    public func dailyNotePath(for date: Date, timeZone: TimeZone = .current) -> String {
        let name = MomentFormat.string(from: date, format: dailyNotes.format, timeZone: timeZone)
        return (dailyNotes.folder.isEmpty ? "" : dailyNotes.folder + "/") + name + ".md"
    }

    /// Where attachments for the note at `notePath` (vault-relative) go, following Obsidian's setting.
    public func attachmentFolder(forNoteAt notePath: String) -> String {
        let noteFolder = notePath.split(separator: "/").dropLast().joined(separator: "/")
        let setting = attachmentFolder.trimmingCharacters(in: .whitespaces)
        if setting == "/" || setting.isEmpty { return "" }
        if setting == "./" || setting == "." { return noteFolder }
        if setting.hasPrefix("./") {
            let sub = String(setting.dropFirst(2))
            return noteFolder.isEmpty ? sub : noteFolder + "/" + sub
        }
        return setting.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func json(_ url: URL) -> Any? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private static func object(_ url: URL) -> [String: Any] {
        json(url) as? [String: Any] ?? [:]
    }

    private static func folder(_ value: Any?) -> String {
        (value as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    }

    private static func format(_ value: Any?) -> String {
        let text = (value as? String ?? "").trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? "YYYY-MM-DD" : text
    }
}

/// The moment.js date formats Obsidian uses for daily note names, in English.
enum MomentFormat {
    private static let months = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
    private static let weekdays = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
    /// Longest first, so `MMMM` wins over `MM`.
    private static let tokens = [
        "YYYY", "GGGG", "gggg", "MMMM", "dddd", "DDDD", "MMM", "ddd", "DDD", "YY", "MM", "DD", "Do", "dd", "WW", "ww", "HH", "hh", "mm", "ss",
        "M", "D", "d", "W", "w", "Q", "H", "h", "m", "s", "A", "a",
    ]

    static func string(from date: Date, format: String, timeZone: TimeZone) -> String {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = timeZone
        gregorian.firstWeekday = 1
        gregorian.minimumDaysInFirstWeek = 1
        var iso = Calendar(identifier: .iso8601)
        iso.timeZone = timeZone
        let c = gregorian.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday, .weekOfYear, .yearForWeekOfYear], from: date)
        let isoWeek = iso.dateComponents([.weekOfYear, .yearForWeekOfYear], from: date)
        let dayOfYear = gregorian.ordinality(of: .day, in: .year, for: date) ?? 1
        func pad(_ value: Int, _ width: Int = 2) -> String {
            let digits = String(value)
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
        let year = c.year ?? 0, month = c.month ?? 1, day = c.day ?? 1, hour = c.hour ?? 0, weekday = (c.weekday ?? 1) - 1
        let hour12 = hour % 12 == 0 ? 12 : hour % 12

        var result = ""
        var rest = Substring(format)
        while let first = rest.first {
            if first == "[" {
                // [text] is literal.
                let close = rest.firstIndex(of: "]") ?? rest.endIndex
                result += rest[rest.index(after: rest.startIndex)..<close]
                rest = close < rest.endIndex ? rest[rest.index(after: close)...] : ""
                continue
            }
            guard let token = tokens.first(where: { rest.hasPrefix($0) }) else {
                result.append(first)
                rest = rest.dropFirst()
                continue
            }
            switch token {
            case "YYYY": result += pad(year, 4)
            case "YY": result += pad(year % 100)
            case "GGGG": result += pad(isoWeek.yearForWeekOfYear ?? year, 4)
            case "gggg": result += pad(c.yearForWeekOfYear ?? year, 4)
            case "Q": result += String((month - 1) / 3 + 1)
            case "MMMM": result += months[month - 1]
            case "MMM": result += String(months[month - 1].prefix(3))
            case "MM": result += pad(month)
            case "M": result += String(month)
            case "DDDD": result += pad(dayOfYear, 3)
            case "DDD": result += String(dayOfYear)
            case "DD": result += pad(day)
            case "Do": result += ordinal(day)
            case "D": result += String(day)
            case "dddd": result += weekdays[weekday]
            case "ddd": result += String(weekdays[weekday].prefix(3))
            case "dd": result += String(weekdays[weekday].prefix(2))
            case "d": result += String(weekday)
            case "WW": result += pad(isoWeek.weekOfYear ?? 1)
            case "W": result += String(isoWeek.weekOfYear ?? 1)
            case "ww": result += pad(c.weekOfYear ?? 1)
            case "w": result += String(c.weekOfYear ?? 1)
            case "HH": result += pad(hour)
            case "H": result += String(hour)
            case "hh": result += pad(hour12)
            case "h": result += String(hour12)
            case "mm": result += pad(c.minute ?? 0)
            case "m": result += String(c.minute ?? 0)
            case "ss": result += pad(c.second ?? 0)
            case "s": result += String(c.second ?? 0)
            case "A": result += hour < 12 ? "AM" : "PM"
            case "a": result += hour < 12 ? "am" : "pm"
            default: result += token
            }
            rest = rest.dropFirst(token.count)
        }
        return result
    }

    private static func ordinal(_ day: Int) -> String {
        let suffix = (11...13).contains(day % 100) ? "th" : [1: "st", 2: "nd", 3: "rd"][day % 10] ?? "th"
        return "\(day)\(suffix)"
    }
}

/// Writes links the way your vault does (PLAN.md §10: the Scribe follows your conventions).
public struct LinkFormatter: Sendable {
    public var conventions: VaultConventions
    /// How many notes share each name (`Vault.noteNameCounts`), to tell when a short link is unambiguous.
    public var nameCounts: [String: Int]

    public init(conventions: VaultConventions, nameCounts: [String: Int] = [:]) {
        self.conventions = conventions
        self.nameCounts = nameCounts
    }

    /// A link from the note at `source` to the file at `target`, both vault-relative.
    public func link(to target: String, from source: String, label: String? = nil) -> String {
        switch conventions.linkStyle {
        case .wikilink:
            return "[[\(wikiTarget(target, from: source))" + (label.map { "|\($0)" } ?? "") + "]]"
        case .markdown:
            return "[\(label ?? Self.name(of: target))](\(markdownTarget(target, from: source)))"
        }
    }

    /// An embed of `target`, such as a slide image, optionally shown `width` points wide.
    public func embed(_ target: String, from source: String, width: Int? = nil) -> String {
        switch conventions.linkStyle {
        case .wikilink:
            return "![[\(wikiTarget(target, from: source))" + (width.map { "|\($0)" } ?? "") + "]]"
        case .markdown:
            return "![\(width.map { "|\($0)" } ?? "")](\(markdownTarget(target, from: source)))"
        }
    }

    /// The path the link should use: shortest (the bare name when no other note shares it), relative or absolute.
    private func path(_ target: String, from source: String) -> String {
        switch conventions.linkPath {
        case .absolute:
            return target
        case .shortest:
            let file = target.split(separator: "/").last.map(String.init) ?? target
            // Only note names are counted, so an attachment keeps its full path, which always resolves.
            guard file.lowercased().hasSuffix(".md") else { return target }
            return (nameCounts[String(file.dropLast(3))] ?? 0) <= 1 ? file : target
        case .relative:
            let from = source.split(separator: "/").dropLast().map(String.init)
            let to = target.split(separator: "/").map(String.init)
            var shared = 0
            while shared < from.count, shared < to.count - 1, from[shared] == to[shared] { shared += 1 }
            return (Array(repeating: "..", count: from.count - shared) + to[shared...]).joined(separator: "/")
        }
    }

    private func wikiTarget(_ target: String, from source: String) -> String {
        let chosen = path(target, from: source)
        return chosen.lowercased().hasSuffix(".md") ? String(chosen.dropLast(3)) : chosen
    }

    private func markdownTarget(_ target: String, from source: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "()")
        return path(target, from: source).addingPercentEncoding(withAllowedCharacters: allowed) ?? target
    }

    private static func name(of target: String) -> String {
        let file = target.split(separator: "/").last.map(String.init) ?? target
        return file.lowercased().hasSuffix(".md") ? String(file.dropLast(3)) : file
    }
}
