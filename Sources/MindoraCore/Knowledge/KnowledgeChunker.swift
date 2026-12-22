import Foundation

/// Cuts sources into chunks for the index (M4.3): notes at their headings, meetings in windows of
/// their transcript, documents by page. Each chunk keeps where it is, for citing.
public enum KnowledgeChunker {
    /// The longest chunk, in characters; paragraphs are kept whole where they fit.
    public static let target = 1_200

    // MARK: Notes

    /// A Markdown note's chunks: front matter left out, Mindora's region markers dropped (their text
    /// stays), cut at headings, each cited by its heading path ("Decisions › Budget").
    public static func note(_ text: String) -> [KnowledgeChunkDraft] {
        var lines = text.components(separatedBy: "\n")
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---", let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            lines.removeSubrange(0...end)
        }
        var chunks: [KnowledgeChunkDraft] = []
        var headings: [(level: Int, title: String)] = []
        var section: [String] = []
        func flush() {
            let cite = headings.map(\.title).joined(separator: " › ")
            for piece in pieces(section) { chunks.append(KnowledgeChunkDraft(cite: cite, text: piece)) }
            section = []
        }
        var inCode = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") { inCode.toggle() }
            if trimmed.hasPrefix("%% mindora:") { continue }
            if !inCode, let level = headingLevel(trimmed) {
                flush()
                let title = trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
                headings.removeAll { $0.level >= level }
                headings.append((level, title))
                continue
            }
            section.append(line)
        }
        flush()
        return chunks
    }

    static func headingLevel(_ line: String) -> Int? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), line.count > hashes, line[line.index(line.startIndex, offsetBy: hashes)] == " " else { return nil }
        return hashes
    }

    /// Lines joined into pieces of at most `target` characters, cut between paragraphs where it can
    /// be, and inside a long paragraph between sentences.
    static func pieces(_ lines: [String]) -> [String] {
        let paragraphs = lines.split(whereSeparator: { $0.trimmingCharacters(in: .whitespaces).isEmpty }).map { $0.joined(separator: "\n") }
        var result: [String] = []
        var current = ""
        func push(_ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 3 { result.append(trimmed) }
        }
        for paragraph in paragraphs {
            for part in split(paragraph) {
                if current.isEmpty {
                    current = part
                } else if current.count + part.count + 2 <= target {
                    current += "\n\n" + part
                } else {
                    push(current)
                    current = part
                }
            }
        }
        push(current)
        return result
    }

    /// A paragraph longer than `target`, cut after sentences (or anywhere, failing that).
    static func split(_ paragraph: String) -> [String] {
        guard paragraph.count > target else { return [paragraph] }
        var parts: [String] = []
        var current = ""
        paragraph.enumerateSubstrings(in: paragraph.startIndex..<paragraph.endIndex, options: .bySentences) { sentence, _, _, _ in
            guard let sentence else { return }
            if current.count + sentence.count > target, !current.isEmpty {
                parts.append(current)
                current = ""
            }
            current += sentence
        }
        if !current.isEmpty { parts.append(current) }
        return parts.flatMap { part in
            part.count <= target * 2 ? [part] : stride(from: 0, to: part.count, by: target).map { start in
                let from = part.index(part.startIndex, offsetBy: start)
                return String(part[from..<(part.index(from, offsetBy: target, limitedBy: part.endIndex) ?? part.endIndex)])
            }
        }
    }

    // MARK: Meetings

    /// A transcript in windows of about 90 seconds (or `target` characters), each line "[12:03]
    /// Priya: …", cited by the window's start.
    public static func transcript(_ segments: [TranscriptSegment]) -> [KnowledgeChunkDraft] {
        var chunks: [KnowledgeChunkDraft] = []
        var lines: [String] = []
        var windowStart: TimeInterval?
        var size = 0
        func flush() {
            guard let start = windowStart, !lines.isEmpty else { return }
            chunks.append(KnowledgeChunkDraft(cite: "at \(clock(start))", text: lines.joined(separator: "\n")))
            lines = []
            windowStart = nil
            size = 0
        }
        for segment in segments where !segment.text.trimmingCharacters(in: .whitespaces).isEmpty {
            if let start = windowStart, segment.start - start > 90 || size > target { flush() }
            if windowStart == nil { windowStart = segment.start }
            let line = "[\(clock(segment.start))] \(segment.displayName): \(segment.text)"
            lines.append(line)
            size += line.count
        }
        flush()
        return chunks
    }

    /// "12:03", or "1:02:05" past an hour.
    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let (hours, minutes, rest) = (total / 3_600, total / 60 % 60, total % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }

    // MARK: Documents

    /// A document's pages (or slides), each cut into pieces cited "page 3" (`unit` "page" or
    /// "slide"); a document of one page is cited without one.
    public static func document(_ pages: [String], unit: String = "page") -> [KnowledgeChunkDraft] {
        pages.enumerated().flatMap { index, page in
            pieces(page.components(separatedBy: "\n")).map { KnowledgeChunkDraft(cite: pages.count > 1 ? "\(unit) \(index + 1)" : "", text: $0) }
        }
    }
}
