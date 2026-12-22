import Foundation
import Testing
@testable import MindoraCore

/// A seeded generator, so a failing case can be replayed from its iteration number.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct ManagedRegionTests {
    let document = "intro\n" + ManagedRegion.wrap("summary", "old summary") + "\nmy own text\n"

    @Test func replacesOnlyTheRegion() throws {
        let (updated, outcomes) = try ManagedRegion.update(document, [("summary", "new summary")])
        let marker = ManagedRegion.begin("summary", hash: ManagedRegion.hash("new summary"))
        #expect(updated == "intro\n\(marker)\nnew summary\n%% mindora:end summary %%\nmy own text\n")
        #expect(outcomes == ["summary": .written])
        #expect(ManagedRegion.body("summary", in: updated) == "new summary")
    }

    @Test func appendsAMissingRegion() throws {
        let (updated, outcomes) = try ManagedRegion.update(document, [("transcript", "lines")])
        #expect(updated.hasPrefix(document + "\n"))
        #expect(outcomes == ["transcript": .added])
        #expect(ManagedRegion.body("transcript", in: updated) == "lines")
    }

    @Test func keepsARegionYouEdited() throws {
        let edited = document.replacingOccurrences(of: "old summary", with: "old summary, with my correction")
        let (updated, outcomes) = try ManagedRegion.update(edited, [("summary", "new summary")])
        #expect(updated == edited)
        #expect(outcomes == ["summary": .keptYourEdits])
        let (forced, _) = try ManagedRegion.update(edited, [("summary", "new summary")], force: true)
        #expect(ManagedRegion.body("summary", in: forced) == "new summary")
    }

    @Test func rewritesARegionYouEmptied() throws {
        let emptied = document.replacingOccurrences(of: "old summary\n", with: "\n")
        let (updated, outcomes) = try ManagedRegion.update(emptied, [("summary", "fresh")])
        #expect(outcomes == ["summary": .written])
        #expect(ManagedRegion.body("summary", in: updated) == "fresh")
    }

    @Test func ignoresWhitespaceThatEditorsChange() throws {
        // Trailing spaces and Windows line breaks don't count as your edits.
        let touched = document.replacingOccurrences(of: "old summary", with: "old summary   ").replacingOccurrences(of: "\n", with: "\r\n")
        let (updated, outcomes) = try ManagedRegion.update(touched, [("summary", "new\nlines")])
        #expect(outcomes == ["summary": .written])
        #expect(updated.contains("new\r\nlines\r\n%% mindora:end summary %%\r\nmy own text\r\n"))  // Keeps the note's line breaks.
    }

    @Test func treatsRegionsFromBeforeHashesAsYours() throws {
        // Without a hash Mindora can't tell whether you edited it, so it doesn't rewrite it unless you empty it.
        let legacy = "intro\n%% mindora:begin summary %%\nold\n%% mindora:end summary %%\n"
        let (kept, outcomes) = try ManagedRegion.update(legacy, [("summary", "new")])
        #expect(kept == legacy && outcomes == ["summary": .keptYourEdits])
        let emptied = legacy.replacingOccurrences(of: "old\n", with: "")
        let (updated, _) = try ManagedRegion.update(emptied, [("summary", "new")])
        #expect(try ManagedRegion.regions(in: updated).first?.hash == ManagedRegion.hash("new"))
    }

    @Test func addsBackOnlyTheRegionsAskedFor() throws {
        let (updated, outcomes) = try ManagedRegion.update(document, [("summary", "new"), ("transcript", "lines")], adding: ["summary"])
        #expect(outcomes == ["summary": .written, "transcript": .leftOut])
        #expect(ManagedRegion.body("transcript", in: updated) == nil)
    }

    @Test func reportsNoChangeWhenTheBodyIsTheSame() throws {
        let (updated, outcomes) = try ManagedRegion.update(document, [("summary", "old summary")])
        #expect(updated == document)
        #expect(outcomes == ["summary": .unchanged])
    }

    @Test func refusesDamagedMarkers() {
        let begin = ManagedRegion.begin("summary", hash: "00000000")
        let cases: [(String, ManagedRegion.Problem)] = [
            ("\(begin)\nbody\n", .unclosed("summary")),
            ("body\n%% mindora:end summary %%\n", .unopened("summary")),
            ("\(begin)\n%% mindora:begin transcript %%\n", .nested("transcript", inside: "summary")),
            ("\(begin)\n%% mindora:end transcript %%\n", .mismatched(open: "summary", closed: "transcript")),
            ("\(begin)\nx\n%% mindora:end summary %%\n\(begin)\ny\n%% mindora:end %%\n", .duplicate("summary")),
        ]
        for (text, problem) in cases {
            #expect(throws: problem) { try ManagedRegion.update(text, [("summary", "new")]) }
        }
    }

    @Test func countsMarkersOnlyOnLinesOfTheirOwn() throws {
        let text = "I wrote %% mindora:begin summary %% in a sentence.\n%% my own comment %%\n"
        #expect(try ManagedRegion.regions(in: text).isEmpty)
    }

    // MARK: - Property tests

    static let yourLines = [
        "", "Plain text.", "## My notes", "- [ ] a task", "---", "%% a comment of my own %%", "%% mindora:begin", "mindora:end summary",
        "text %% mindora:begin summary %% inline", "    indented code", "😀 emoji 👩🏽‍💻", "नमस्ते, Hinglish bhi chalega", "trailing spaces   ",
        "%%", "> a quote", "[[A link]]", "| a | b |", "%% mindora:begin %%", "%%mindora:end summary%%",
    ]
    static let bodyLines = ["## Summary", "A line.", "- item", "**Me** · 00:03: Hello", "", "%% not a marker %%", "😀", "  spaced  "]

    static func lines(_ pool: [String], _ count: ClosedRange<Int>, _ rng: inout SplitMix64) -> [String] {
        (0..<Int.random(in: count, using: &rng)).map { _ in pool.randomElement(using: &rng)! }
    }

    /// The note with every region cut out: what must never change.
    static func outside(_ text: String) throws -> String {
        var rest = ""
        var cursor = text.startIndex
        for region in try ManagedRegion.regions(in: text) {
            rest += text[cursor..<region.range.lowerBound]
            cursor = region.range.upperBound
        }
        return rest + text[cursor...]
    }

    /// Random notes of your text and regions, some of which you've edited, updated at random.
    @Test func regenerationNeverAltersYourText() throws {
        var rng = SplitMix64(state: 0x4D49_4E44_4F52_41)
        for iteration in 0..<4_000 {
            let newline = Bool.random(using: &rng) ? "\r\n" : "\n"
            let names = Array(["summary", "transcript", "slides"].shuffled(using: &rng).prefix(Int.random(in: 1...3, using: &rng)))
            var document = ""
            var edited = Set<String>()
            for name in names {
                document += Self.lines(Self.yourLines, 0...4, &rng).map { $0 + newline }.joined()
                var region = ManagedRegion.wrap(name, Self.lines(Self.bodyLines, 0...5, &rng).joined(separator: "\n"), newline: newline)
                if Int.random(in: 0..<3, using: &rng) == 0 {
                    region = region.replacingOccurrences(of: ManagedRegion.end(name), with: "my edit" + newline + ManagedRegion.end(name))
                    edited.insert(name)
                }
                document += region + newline
            }
            document += Self.lines(Self.yourLines, 0...4, &rng).map { $0 + newline }.joined()
            if Bool.random(using: &rng) { document = String(document.dropLast(newline.count)) }  // No final line break.

            let force = Int.random(in: 0..<10, using: &rng) == 0
            let updates: [(name: String, body: String)] = names.shuffled(using: &rng).map {
                ($0, Self.lines(Self.bodyLines, 1...5, &rng).joined(separator: "\n") + " v2")
            }
            let (text, outcomes) = try ManagedRegion.update(document, updates, force: force)

            #expect(try Self.outside(text) == Self.outside(document), "iteration \(iteration): text outside the regions changed")
            for (name, body) in updates {
                let kept = edited.contains(name) && !force
                #expect(outcomes[name] == (kept ? .keptYourEdits : .written), "iteration \(iteration): \(name)")
                let now = ManagedRegion.body(name, in: text)?.replacingOccurrences(of: "\r\n", with: "\n")
                let before = ManagedRegion.body(name, in: document)?.replacingOccurrences(of: "\r\n", with: "\n")
                #expect(now == (kept ? before : body.trimmingCharacters(in: .newlines)), "iteration \(iteration): \(name) body")
            }
            // Applying the same update again changes nothing.
            let (again, _) = try ManagedRegion.update(text, updates)
            #expect(again == text, "iteration \(iteration): a second update changed the note")
        }
    }

    /// Notes with damaged markers are never changed.
    @Test func damagedNotesAreRefused() throws {
        var rng = SplitMix64(state: 0x5245_4655_5345)
        for iteration in 0..<1_000 {
            let names = ["summary", "transcript"]
            var lines = Self.lines(Self.yourLines, 0...3, &rng)
            var markers: [Int] = []  // Where the real markers are; your look-alike lines aren't markers.
            for name in names {
                markers += [lines.count, lines.count + 2]
                lines += [ManagedRegion.begin(name, hash: ManagedRegion.hash("x")), "x", ManagedRegion.end(name)] + Self.lines(Self.yourLines, 0...3, &rng)
            }
            // Damage it: drop a marker, repeat a region, or add a stray end marker.
            switch Int.random(in: 0..<3, using: &rng) {
            case 0: lines.remove(at: markers.randomElement(using: &rng)!)
            case 1: lines += [ManagedRegion.begin("summary"), "again", ManagedRegion.end("summary")]
            default: lines.insert("%% mindora:end transcript %%", at: Int.random(in: 0...lines.count, using: &rng))
            }
            let document = lines.joined(separator: "\n")
            #expect(throws: ManagedRegion.Problem.self, "iteration \(iteration)") {
                try ManagedRegion.update(document, [("summary", "new")])
            }
        }
    }
}

@Suite struct ManagedRegionRemoveTests {
    @Test func removesAnUntouchedRegionButKeepsAnEditedOne() throws {
        let note = "# Note\n\n" + ManagedRegion.wrap("slides", "## Slides\n- one") + "\n\n" + ManagedRegion.wrap("transcript", "## Transcript") + "\n"
        let removed = try ManagedRegion.remove("slides", from: note)
        #expect(!removed.contains("slides") && removed.contains("## Transcript"))
        #expect(removed == "# Note\n\n" + ManagedRegion.wrap("transcript", "## Transcript") + "\n")
        let edited = note.replacingOccurrences(of: "- one", with: "- one (my note)")
        #expect(try ManagedRegion.remove("slides", from: edited) == edited)
    }
}
