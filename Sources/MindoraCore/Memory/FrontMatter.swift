import Foundation

/// A note's YAML frontmatter (Obsidian's properties), kept as its lines. Setting a key
/// replaces only that key's lines and appends a missing key, so everything else (your
/// keys, comments, order, formatting) stays byte for byte. Values are written the way
/// Obsidian's property editor writes them.
public struct FrontMatter: Equatable, Sendable {
    public enum Value: Equatable, Sendable {
        /// A string, quoted when YAML or Obsidian needs it (links always are).
        case text(String)
        /// Written as is: dates (`2026-12-15`), date-times (`2026-12-15T10:30:00`), numbers, booleans.
        case raw(String)
        /// One `- item` per line, as Obsidian writes lists.
        case list([String])
    }

    /// The lines between the `---` fences.
    public private(set) var lines: [String]

    public init(lines: [String] = []) {
        self.lines = lines
    }

    /// The top-level keys, in order.
    public var keys: [String] { blocks().map(\.key) }

    /// A scalar value as text, or nil when the key is missing or holds a list.
    public func text(_ key: String) -> String? {
        if case .text(let text) = value(key) { return text }
        return nil
    }

    public func value(_ key: String) -> Value? {
        guard let block = blocks().first(where: { $0.key == key }) else { return nil }
        let rest = Self.valueText(of: lines[block.range.lowerBound])
        if rest.isEmpty {
            let items = lines[block.range].dropFirst().compactMap { line -> String? in
                let item = line.trimmingCharacters(in: .whitespaces)
                guard item.hasPrefix("-") else { return nil }
                return Self.unquoted(item.dropFirst().trimmingCharacters(in: .whitespaces))
            }
            return items.isEmpty ? .text("") : .list(items)
        }
        if rest.hasPrefix("["), rest.hasSuffix("]") {
            return .list(Self.flowItems(String(rest.dropFirst().dropLast())))
        }
        return .text(Self.unquoted(rest))
    }

    /// Replaces the key's lines, or appends the key when it's missing.
    public mutating func set(_ key: String, _ value: Value) {
        let rendered = Self.render(key, value)
        if let block = blocks().first(where: { $0.key == key }) {
            lines.replaceSubrange(block.range, with: rendered)
        } else {
            lines += rendered
        }
    }

    public mutating func remove(_ key: String) {
        guard let block = blocks().first(where: { $0.key == key }) else { return }
        lines.removeSubrange(block.range)
    }

    /// The frontmatter with its fences, without a trailing line break.
    public func rendered(newline: String = "\n") -> String {
        (["---"] + lines + ["---"]).joined(separator: newline)
    }

    /// The frontmatter of `document`, or nil when it has none or it isn't closed.
    public static func read(_ document: String) -> FrontMatter? {
        guard case .closed(let frontMatter, _, _) = parse(document) else { return nil }
        return frontMatter
    }

    /// `document` with `change` applied to its frontmatter, which is added at the top
    /// when there's none. Nil when the frontmatter isn't closed, so the note is left alone.
    public static func update(_ document: String, _ change: (inout FrontMatter) -> Void) -> String? {
        let newline = NoteText.newline(of: document)
        switch parse(document) {
        case .none:
            var frontMatter = FrontMatter()
            change(&frontMatter)
            guard !frontMatter.lines.isEmpty else { return document }
            return frontMatter.rendered(newline: newline) + newline + document
        case .unclosed:
            return nil
        case .closed(let original, let inside, let after):
            var frontMatter = original
            change(&frontMatter)
            guard frontMatter != original else { return document }
            // The fences and everything after them are kept exactly; only the lines between change.
            let head = String(document[..<inside.lowerBound])
            let body = frontMatter.lines.map { $0 + newline }.joined()
            return head + body + String(document[after...])
        }
    }

    // MARK: - Parsing

    private enum Parsed {
        case none
        case unclosed
        /// `inside`: the lines between the fences, with their line breaks. `after`: where the closing fence starts.
        case closed(FrontMatter, inside: Range<String.Index>, after: String.Index)
    }

    private static func parse(_ document: String) -> Parsed {
        let lines = NoteText.lines(of: document)
        guard let first = lines.first, NoteText.trimmingTrailingSpaces(document[first.content]) == "---" else { return .none }
        guard let closing = lines.dropFirst().firstIndex(where: {
            let line = NoteText.trimmingTrailingSpaces(document[$0.content])
            return line == "---" || line == "..."
        }) else { return .unclosed }
        let inside = lines[1..<closing].map { String(document[$0.content]) }
        let start = first.full.upperBound
        let end = lines[closing].full.lowerBound
        return .closed(FrontMatter(lines: inside), inside: start..<end, after: end)
    }

    /// Each top-level key with the lines that belong to it: the key line, then indented
    /// lines and `- item` lines. A blank line or a comment ends a key.
    private func blocks() -> [(key: String, range: Range<Int>)] {
        var result: [(String, Range<Int>)] = []
        var index = 0
        while index < lines.count {
            guard let key = Self.key(of: lines[index]) else {
                index += 1
                continue
            }
            var end = index + 1
            while end < lines.count, Self.continues(lines[end]) { end += 1 }
            result.append((key, index..<end))
            index = end
        }
        return result
    }

    private static func key(of line: String) -> String? {
        guard let first = line.first, !" \t#-".contains(first) else { return nil }
        if first == "\"" || first == "'" {
            guard let close = line.dropFirst().firstIndex(of: first), line[line.index(after: close)...].hasPrefix(":") else { return nil }
            return String(line[line.index(after: line.startIndex)..<close])
        }
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let after = line[line.index(after: colon)...]
        guard after.isEmpty || after.first == " " || after.first == "\t" else { return nil }
        return line[..<colon].trimmingCharacters(in: .whitespaces)
    }

    private static func continues(_ line: String) -> Bool {
        guard let first = line.first else { return false }
        return first == " " || first == "\t" || line == "-" || line.hasPrefix("- ")
    }

    /// What follows `key:` on its line.
    private static func valueText(of line: String) -> String {
        var rest = Substring(line)
        if let first = rest.first, first == "\"" || first == "'", let close = rest.dropFirst().firstIndex(of: first) {
            rest = rest[rest.index(after: close)...]
        }
        guard let colon = rest.firstIndex(of: ":") else { return "" }
        return rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }

    private static func flowItems(_ inside: String) -> [String] {
        var items: [String] = []
        var current = ""
        var quote: Character?
        for character in inside {
            if let open = quote {
                current.append(character)
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
                current.append(character)
            } else if character == "," {
                items.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        items.append(current)
        return items.map { unquoted($0.trimmingCharacters(in: .whitespaces)) }.filter { !$0.isEmpty }
    }

    static func unquoted(_ text: String) -> String {
        if text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") {
            var result = ""
            var escaping = false
            for character in text.dropFirst().dropLast() {
                if escaping {
                    result.append(character == "n" ? "\n" : character == "t" ? "\t" : character)
                    escaping = false
                } else if character == "\\" {
                    escaping = true
                } else {
                    result.append(character)
                }
            }
            return result
        }
        if text.count >= 2, text.hasPrefix("'"), text.hasSuffix("'") {
            return String(text.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        return text
    }

    // MARK: - Writing

    private static func render(_ key: String, _ value: Value) -> [String] {
        let name = needsQuotes(key) ? quoted(key) : key
        switch value {
        case .text(let text): return ["\(name): \(needsQuotes(text) ? quoted(text) : text)"]
        case .raw(let text): return ["\(name): \(text)"]
        case .list(let items) where items.isEmpty: return ["\(name): []"]
        case .list(let items): return ["\(name):"] + items.map { "  - \(needsQuotes($0) ? quoted($0) : $0)" }
        }
    }

    /// Whether a string must be quoted to stay a string in YAML, or for Obsidian to read a link in it.
    static func needsQuotes(_ text: String) -> Bool {
        guard let first = text.first, let last = text.last else { return true }
        if first.isWhitespace || last.isWhitespace || "-?:,[]{}#&*!|>'\"%@`".contains(first) { return true }
        if text.contains(": ") || text.contains(" #") || text.contains("[[") || text.hasSuffix(":") { return true }
        if text.contains(where: \.isNewline) || text.contains("\t") { return true }
        if ["true", "false", "yes", "no", "on", "off", "null", "~", "y", "n"].contains(text.lowercased()) { return true }
        if Double(text) != nil { return true }
        // Something YAML would read as a date or time, like 2026-12-15 or 10:30.
        if first.isNumber, text.allSatisfy({ $0.isNumber || "-:.T Z+".contains($0) }) { return true }
        return false
    }

    static func quoted(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }
}
