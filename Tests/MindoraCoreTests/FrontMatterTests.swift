import Foundation
import Testing
@testable import MindoraCore

@Suite struct FrontMatterTests {
    let note = """
        ---
        type: meeting
        # my own comment
        title: "Planning: Q1"
        status: transcribed
        tags:
        - work
        - planning
        aliases: [Q1 sync, "Planning, again"]
        rating: 4
        ---
        Body text.
        ---
        A horizontal rule above, not frontmatter.

        """

    @Test func readsKeysAndValues() throws {
        let frontMatter = try #require(FrontMatter.read(note))
        #expect(frontMatter.keys == ["type", "title", "status", "tags", "aliases", "rating"])
        #expect(frontMatter.text("title") == "Planning: Q1")
        #expect(frontMatter.value("tags") == .list(["work", "planning"]))
        #expect(frontMatter.value("aliases") == .list(["Q1 sync", "Planning, again"]))
        #expect(frontMatter.text("rating") == "4")
        #expect(frontMatter.text("missing") == nil)
    }

    @Test func changesOnlyTheKeySet() throws {
        let updated = try #require(FrontMatter.update(note) { $0.set("status", .text("summarized")) })
        #expect(updated == note.replacingOccurrences(of: "status: transcribed", with: "status: summarized"))
    }

    @Test func replacesAListKeepingTheRest() throws {
        let updated = try #require(FrontMatter.update(note) { $0.set("tags", .list(["work", "[[Projects/Q1]]"])) })
        #expect(updated.contains("tags:\n  - work\n  - \"[[Projects/Q1]]\"\naliases: [Q1 sync, \"Planning, again\"]\n"))
        #expect(updated.contains("# my own comment\ntitle: \"Planning: Q1\"\n"))
        #expect(updated.hasSuffix("---\nBody text.\n---\nA horizontal rule above, not frontmatter.\n"))
    }

    @Test func appendsAMissingKeyAndRemovesOne() throws {
        let updated = try #require(FrontMatter.update(note) {
            $0.set("start", .raw("2026-12-15T10:30:00"))
            $0.remove("rating")
        })
        #expect(updated.contains("aliases: [Q1 sync, \"Planning, again\"]\nstart: 2026-12-15T10:30:00\n---\nBody text."))
        #expect(!updated.contains("rating"))
    }

    @Test func addsFrontMatterToANoteWithout() throws {
        let updated = try #require(FrontMatter.update("Just text.\n") { $0.set("type", .text("meeting")) })
        #expect(updated == "---\ntype: meeting\n---\nJust text.\n")
        #expect(FrontMatter.update("Just text.\n") { _ in } == "Just text.\n")
    }

    @Test func leavesUnclosedFrontMatterAlone() {
        #expect(FrontMatter.update("---\ntype: meeting\nno closing fence\n") { $0.set("status", .text("x")) } == nil)
        #expect(FrontMatter.read("---\ntype: meeting\n") == nil)
    }

    @Test func keepsTheNotesLineBreaks() throws {
        let windows = "---\r\ntype: meeting\r\nstatus: old\r\n---\r\nBody\r\n"
        let updated = try #require(FrontMatter.update(windows) { $0.set("status", .text("new")) })
        #expect(updated == "---\r\ntype: meeting\r\nstatus: new\r\n---\r\nBody\r\n")
    }

    @Test func quotesWhatYAMLOrObsidianWouldMisread() {
        let plain = ["Teams call", "mtg_01JFQ7Z3", "mindora://meeting/mtg_1", "32m", "Budget sync (draft)", "नमस्ते"]
        let quoted = ["", " padded", "Q1: plan", "yes", "No", "null", "42", "3.5", "2026-12-15", "10:30", "- dash", "#tag", "[[Link]]",
                      "see [[Link]]", "a # b", "line\nbreak", "\"quoted\"", "trailing:"]
        for text in plain { #expect(!FrontMatter.needsQuotes(text), "\(text)") }
        for text in quoted { #expect(FrontMatter.needsQuotes(text), "\(text)") }
        #expect(FrontMatter.quoted("say \"hi\"\\") == #""say \"hi\"\\""#)
        #expect(FrontMatter.unquoted(#""say \"hi\"\\""#) == "say \"hi\"\\")
        #expect(FrontMatter.unquoted("'it''s'") == "it's")
    }

    @Test func roundTripsWhatItWrites() throws {
        var frontMatter = FrontMatter()
        let values: [(String, FrontMatter.Value)] = [
            ("title", .text("Q1: plan \"draft\"")), ("attendees", .list(["[[People/Priya Sharma]]", "Alex"])), ("empty", .list([])),
        ]
        for (key, value) in values { frontMatter.set(key, value) }
        let read = try #require(FrontMatter.read(frontMatter.rendered() + "\n"))
        #expect(read.value("title") == .text("Q1: plan \"draft\""))
        #expect(read.value("attendees") == .list(["[[People/Priya Sharma]]", "Alex"]))
        #expect(read.value("empty") == .list([]))
    }

    /// Random frontmatter of your keys: setting Mindora's keys keeps every line of yours, in order.
    @Test func settingKeysKeepsYourLines() throws {
        var rng = SplitMix64(state: 0x5052_4F50)
        let yours = [
            ["project: \"[[Platform]]\""], ["tags:", "  - work", "  - q1"], ["aliases: [one, two]"], ["# a comment"], [""],
            ["rating: 5"], ["notes: |", "  multi", "  line"], ["\"odd key\": value"], ["cssclasses:", "- wide"],
        ]
        for iteration in 0..<1_000 {
            var groups = (0..<Int.random(in: 0...6, using: &rng)).map { _ in yours.randomElement(using: &rng)! }
            let hasStatus = Bool.random(using: &rng)
            if hasStatus { groups.insert(["status: transcribed"], at: Int.random(in: 0...groups.count, using: &rng)) }
            let document = (["---"] + groups.flatMap { $0 } + ["---", "Body"]).joined(separator: "\n") + "\n"
            let updated = try #require(FrontMatter.update(document) { frontMatter in
                if frontMatter.text("status") != nil { frontMatter.set("status", .text("summarized")) }
            })
            let expected = hasStatus ? document.replacingOccurrences(of: "status: transcribed", with: "status: summarized") : document
            #expect(updated == expected, "iteration \(iteration)")
        }
    }
}
