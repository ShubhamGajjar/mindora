import Foundation

/// Line handling shared by `ManagedRegion` and `FrontMatter`. Notes may use `\n` or
/// `\r\n`; Swift treats `\r\n` as one character, so both are matched explicitly.
enum NoteText {
    struct Line {
        /// The line without its line break.
        var content: Range<String.Index>
        /// The line with its line break, if it has one.
        var full: Range<String.Index>
    }

    static func lines(of text: String) -> [Line] {
        var result: [Line] = []
        var start = text.startIndex
        while start < text.endIndex {
            let end = text[start...].firstIndex { $0 == "\n" || $0 == "\r\n" } ?? text.endIndex
            let next = end < text.endIndex ? text.index(after: end) : end
            result.append(Line(content: start..<end, full: start..<next))
            start = next
        }
        return result
    }

    /// The note's line break: `\r\n` if it uses any, so inserted lines match.
    static func newline(of text: String) -> String {
        text.contains("\r\n") ? "\r\n" : "\n"
    }

    static func trimmingTrailingSpaces<S: StringProtocol>(_ line: S) -> String {
        var end = line.endIndex
        while end > line.startIndex {
            let before = line.index(before: end)
            guard line[before] == " " || line[before] == "\t" else { break }
            end = before
        }
        return String(line[..<end])
    }

    /// 32-bit FNV-1a over UTF-8, as 8 hex digits.
    static func hash(_ text: String) -> String {
        var hash: UInt32 = 0x811c_9dc5
        for byte in text.utf8 {
            hash = (hash ^ UInt32(byte)) &* 0x0100_0193
        }
        let digits = String(hash, radix: 16)
        return String(repeating: "0", count: 8 - digits.count) + digits
    }
}
