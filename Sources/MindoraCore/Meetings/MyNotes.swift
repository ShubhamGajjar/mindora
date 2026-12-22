import Foundation

/// What you typed under `## My notes` in a meeting note (M1.6). The summary builds on these
/// lines and repeats them word for word; the section itself is never changed.
public enum MyNotes {
    /// The heading Mindora writes in every new meeting note.
    public static let heading = "## My notes"
    /// More lines than this are left out of the prompt.
    public static let limit = 80

    /// Your lines as written (indentation dropped), from the line after `## My notes` up to the
    /// first Mindora region, so your own `##` headings stay inside. Blank lines, Obsidian comments
    /// and empty bullets are skipped.
    public static func lines(in note: String) -> [String] {
        var lines: [String] = []
        var inside = false
        var inComment = false
        for raw in note.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if !inside {
                inside = line.lowercased() == heading.lowercased()
                continue
            }
            if line.hasPrefix("%% mindora:") { break }
            // An Obsidian comment, on one line or across several.
            if inComment {
                if line.contains("%%") { inComment = false }
                continue
            }
            if line.hasPrefix("%%") {
                inComment = !(line.count > 2 && line.dropFirst(2).contains("%%"))
                continue
            }
            guard !line.isEmpty, !stripped(line).isEmpty else { continue }
            lines.append(line)
            if lines.count == limit { break }
        }
        return lines
    }

    /// A line without its list marker, checkbox or heading hashes: "- [ ] ask about budget" → "ask about budget".
    public static func stripped(_ line: String) -> String {
        // A trailing space lets a bare "-" or "- [ ]" count as an empty marker.
        var text = Substring(line.trimmingCharacters(in: .whitespaces) + " ")
        let hashes = text.prefix { $0 == "#" }.count
        if hashes > 0, text.dropFirst(hashes).first == " " { text = text.dropFirst(hashes + 1) }
        for marker in ["- ", "* ", "+ "] where text.hasPrefix(marker) {
            text = text.dropFirst(2)
            break
        }
        if let dot = text.firstIndex(of: "."), text[..<dot].allSatisfy(\.isNumber), !text[..<dot].isEmpty, text[dot...].hasPrefix(". ") {
            text = text[text.index(dot, offsetBy: 2)...]
        }
        for box in ["[ ] ", "[x] ", "[X] "] where text.hasPrefix(box) {
            text = text.dropFirst(4)
            break
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// The note with its `## My notes` section's text replaced by `markdown`, or `markdown` added
    /// after what's there. The section ends where `lines(in:)` stops reading; a note without one
    /// gets it after the front matter. Nothing else changes.
    public static func setting(_ markdown: String, in note: String, append: Bool) -> String {
        var lines = note.components(separatedBy: "\n")
        let text = ManagedRegion.escapingMarkers(markdown.trimmingCharacters(in: .whitespacesAndNewlines))  // Q2
        guard let headingIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).lowercased() == heading.lowercased() }) else {
            // After the front matter, or at the top.
            var insertAt = 0
            if lines.first?.trimmingCharacters(in: .whitespaces) == "---",
                let close = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" })
            {
                insertAt = close + 1
            }
            lines.insert(contentsOf: ["", heading, ""] + (text.isEmpty ? [] : [text, ""]), at: insertAt)
            return lines.joined(separator: "\n")
        }
        var end = headingIndex + 1
        while end < lines.count {
            let line = lines[end].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("%% mindora:") { break }
            end += 1
        }
        let existing = lines[(headingIndex + 1)..<end].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let body = append && !existing.isEmpty ? (text.isEmpty ? existing : existing + "\n" + text) : text
        lines.replaceSubrange((headingIndex + 1)..<end, with: [""] + (body.isEmpty ? [] : [body, ""]))
        return lines.joined(separator: "\n")
    }
}
