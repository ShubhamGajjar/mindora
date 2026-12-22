import Foundation

/// Text Mindora owns inside a note (PLAN.md §4.4). A region is a begin marker line,
/// the body, and an end marker line:
///
///     %% mindora:begin summary 1a2b3c4d %%
///     ## Summary
///     …
///     %% mindora:end summary %%
///
/// The markers are Obsidian comments, invisible in reading view. The hash records the
/// body as Mindora wrote it. When the body no longer matches, you've edited it and
/// automatic updates leave the region alone. Text outside the regions is never rewritten.
public enum ManagedRegion {
    /// What an update did to one region.
    public enum Outcome: String, Codable, Sendable, Equatable {
        /// Replaced with the new body.
        case written
        /// Missing, so added at the end.
        case added
        /// Already held this body.
        case unchanged
        /// You edited it, so it was left as you wrote it.
        case keptYourEdits
        /// Missing, and not one to add back (you may have deleted it).
        case leftOut
    }

    /// Why a note's markers can't be trusted. A note with any of these isn't changed at all.
    public enum Problem: Error, Equatable, Sendable, CustomStringConvertible {
        case unclosed(String)
        case unopened(String)
        case mismatched(open: String, closed: String)
        case nested(String, inside: String)
        case duplicate(String)

        public var description: String {
            switch self {
            case .unclosed(let name): "the \(name) region has no end marker"
            case .unopened(let name): "an end marker for \(name.isEmpty ? "a region" : "the \(name) region") has no begin marker"
            case .mismatched(let open, let closed): "the \(open) region is closed by an end marker for \(closed)"
            case .nested(let name, let outer): "the \(name) region starts inside the \(outer) region"
            case .duplicate(let name): "the \(name) region appears twice"
            }
        }
    }

    public struct Region: Equatable, Sendable {
        public var name: String
        /// Nil in notes written before M0.4, which had no hashes.
        public var hash: String?
        /// From the start of the begin marker line to the end of the end marker line (its line break excluded).
        public var range: Range<String.Index>
        /// The lines between the markers.
        public var bodyRange: Range<String.Index>
    }

    public static func begin(_ name: String, hash: String? = nil) -> String {
        "%% mindora:begin \(name)" + (hash.map { " \($0)" } ?? "") + " %%"
    }

    public static func end(_ name: String) -> String { "%% mindora:end \(name) %%" }

    /// Text from outside (your notes, imports, a model's reply, MCP) with every line that would read
    /// as a marker given a zero-width space after its opening `%%`, so it can't open or close a
    /// region (Q2: one stray marker made every later update of the note fail as "damaged"). Exactly
    /// the lines `Marker` accepts, whatever their spacing (review fix). `wrap` and `update` apply it
    /// to every body, so no path writes one unescaped.
    public static func escapingMarkers(_ text: String) -> String {
        guard text.contains("mindora:") else { return text }
        return text.components(separatedBy: "\n").map { line in
            guard isMarkerLine(line), let open = line.range(of: "%%") else { return line }
            return line.replacingCharacters(in: open, with: "%%\u{200B}")
        }
        .joined(separator: "\n")
    }

    /// Whether a line is one of Mindora's markers, as the region scanner reads them (a line break's
    /// carriage return aside).
    public static func isMarkerLine(_ line: String) -> Bool {
        Marker(line.hasSuffix("\r") ? line.dropLast() : Substring(line)) != nil
    }

    /// `body` between its markers, the begin marker carrying the body's hash. No trailing line break.
    public static func wrap(_ name: String, _ body: String, newline: String = "\n") -> String {
        let body = escapingMarkers(body.replacingOccurrences(of: "\r\n", with: "\n"))
        let trimmed = body.trimmingCharacters(in: .newlines)
        let lines = trimmed.isEmpty ? [] : trimmed.components(separatedBy: "\n")
        return ([begin(name, hash: hash(body))] + lines + [end(name)]).joined(separator: newline)
    }

    /// A body's fingerprint, ignoring line breaks, trailing spaces and blank lines at either end,
    /// which editors and sync tools may change without anyone editing the text.
    public static func hash(_ body: String) -> String {
        let normalized = body.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { NoteText.trimmingTrailingSpaces($0) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .newlines)
        return NoteText.hash(normalized)
    }

    /// The regions in `document`, in order. Markers count only on lines of their own.
    public static func regions(in document: String) throws(Problem) -> [Region] {
        var result: [Region] = []
        var open: (name: String, hash: String?, start: String.Index, bodyStart: String.Index)?
        var seen = Set<String>()
        for line in NoteText.lines(of: document) {
            guard let marker = Marker(document[line.content]) else { continue }
            switch marker {
            case .begin(let name, let hash):
                if let open { throw .nested(name, inside: open.name) }
                if seen.contains(name) { throw .duplicate(name) }
                open = (name, hash, line.content.lowerBound, line.full.upperBound)
            case .end(let name):
                guard let current = open else { throw .unopened(name ?? "") }
                if let name, name != current.name { throw .mismatched(open: current.name, closed: name) }
                seen.insert(current.name)
                result.append(Region(
                    name: current.name, hash: current.hash, range: current.start..<line.content.upperBound,
                    bodyRange: current.bodyStart..<line.content.lowerBound))
                open = nil
            }
        }
        if let open { throw .unclosed(open.name) }
        return result
    }

    /// The note without region `name` (and the blank line after it), when the region is still as
    /// Mindora wrote it. A region you edited stays: the text is returned unchanged.
    public static func remove(_ name: String, from document: String) throws(Problem) -> String {
        guard let region = try regions(in: document).first(where: { $0.name == name }) else { return document }
        let body = String(document[region.bodyRange])
        guard region.hash != nil, region.hash == hash(body) else { return document }
        let newline = NoteText.newline(of: document)
        var end = region.range.upperBound
        // The marker's line break, then one blank line, go with it.
        for _ in 0..<2 where document[end...].hasPrefix(newline) {
            end = document.index(end, offsetBy: newline.count)
        }
        return String(document[..<region.range.lowerBound]) + document[end...]
    }

    /// The body of region `name`, or nil if the note doesn't have it (or its markers are broken).
    public static func body(_ name: String, in document: String) -> String? {
        guard let region = (try? regions(in: document))?.first(where: { $0.name == name }) else { return nil }
        return String(document[region.bodyRange]).trimmingCharacters(in: .newlines)
    }

    /// Sets each region's body and reports what happened to each. Text outside the
    /// regions is kept byte for byte. Missing regions are added at the end when named in
    /// `adding` (all of them when it's nil).
    ///
    /// A region keeps your edits unless `force` is set. It's rewritten when its body still
    /// matches its hash, or when you've emptied it. A region from before hashes (P1, M0.2)
    /// can't show whether you edited it, so it counts as yours.
    public static func update(
        _ document: String, _ bodies: [(name: String, body: String)], adding: Set<String>? = nil, force: Bool = false
    ) throws(Problem) -> (text: String, outcomes: [String: Outcome]) {
        let regions = try regions(in: document)
        let newline = NoteText.newline(of: document)
        var outcomes: [String: Outcome] = [:]
        var replacements: [(range: Range<String.Index>, text: String)] = []
        var added: [String] = []
        for (name, raw) in bodies {
            let body = escapingMarkers(raw.replacingOccurrences(of: "\r\n", with: "\n"))  // As `wrap` writes it.
            guard let region = regions.first(where: { $0.name == name }) else {
                if adding?.contains(name) ?? true {
                    added.append(wrap(name, body, newline: newline))
                    outcomes[name] = .added
                } else {
                    outcomes[name] = .leftOut
                }
                continue
            }
            let current = String(document[region.bodyRange])
            let currentHash = hash(current)
            let untouched = region.hash != nil && region.hash == currentHash
            if untouched, region.hash == hash(body), currentHash == hash(body) {
                outcomes[name] = .unchanged
            } else if force || untouched || current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                replacements.append((region.range, wrap(name, body, newline: newline)))
                outcomes[name] = .written
            } else {
                outcomes[name] = .keptYourEdits
            }
        }
        var text = ""
        var cursor = document.startIndex
        for replacement in replacements.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            text += document[cursor..<replacement.range.lowerBound]
            text += replacement.text
            cursor = replacement.range.upperBound
        }
        text += document[cursor...]
        if !added.isEmpty {
            if !text.isEmpty && !text.hasSuffix(newline + newline) {
                text += text.hasSuffix(newline) ? newline : newline + newline
            }
            text += added.joined(separator: newline + newline) + newline
        }
        return (text, outcomes)
    }

    private enum Marker {
        case begin(name: String, hash: String?)
        case end(name: String?)

        /// `%% mindora:begin <name> [hash] %%` or `%% mindora:end [name] %%`, alone on the line.
        init?(_ line: Substring) {
            // Exactly as Mindora writes them; a near miss such as `%%mindora:end x%%` stays your text.
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.count >= 6, trimmed.hasPrefix("%% "), trimmed.hasSuffix(" %%") else { return nil }
            let words = trimmed.dropFirst(2).dropLast(2).split(separator: " ", omittingEmptySubsequences: true)
            func isName(_ word: Substring) -> Bool {
                !word.isEmpty && word.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
            }
            switch words.first {
            case "mindora:begin":
                guard (2...3).contains(words.count), isName(words[1]) else { return nil }
                let hash = words.count == 3 && words[2].count == 8 && words[2].allSatisfy(\.isHexDigit) ? String(words[2]).lowercased() : nil
                self = .begin(name: String(words[1]), hash: hash)
            case "mindora:end":
                guard words.count <= 2, words.count == 1 || isName(words[1]) else { return nil }
                self = .end(name: words.count == 2 ? String(words[1]) : nil)
            default:
                return nil
            }
        }
    }
}
