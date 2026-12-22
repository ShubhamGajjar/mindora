import Foundation
import Testing
@testable import MindoraCore

/// Code review findings on M1.9 and the Import pane.
@Suite struct ReviewFixesM19Tests {
    @Test func romanizingFollowsTheSpeechModelThatRuns() {
        var meetings = MindoraConfig.Meetings()
        meetings.script = .roman
        meetings.language = "hi"
        meetings.speechModel = .parakeet  // English out: nothing to romanize.
        #expect(!meetings.romanizes && meetings.recognizerLanguage == "en")
        meetings.language = "en"
        meetings.speechModel = .nemotron  // Detects the language: Hindi may come out in Devanagari.
        #expect(meetings.romanizes && meetings.recognizerLanguage == "auto")
    }

    @Test func aLaterHeadingStaysInTheNotes() {
        let withTitle = MeetingFileParser.markdown(
            "---\ntitle: Weekly sync\n---\n\nIntro line\n\n# Decisions\nShip it", fileName: "a.md", modified: Date(), source: "markdown")
        #expect(withTitle.title == "Weekly sync")
        #expect((withTitle.myNotes ?? "").contains("# Decisions"))
        let deep = MeetingFileParser.markdown("Some intro\n\n# Action items\nDo it", fileName: "Standup.md", modified: Date(), source: "markdown")
        #expect(deep.title == "Standup")
        #expect((deep.myNotes ?? "").contains("# Action items"))
        let section = MeetingFileParser.markdown("# Transcript\n[00:01] Asha: Hi\n[00:05] Ben: Hello", fileName: "Call.md", modified: Date(), source: "markdown")
        #expect(section.title == "Call")
    }

    @Test func aGranolaFolderTakesOnlyItsCache() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-granola-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["cache-v3.json", "storage.json", "user-preferences.json", "Export.md"] {
            try Data("{}".utf8).write(to: folder.appending(path: name))
        }
        let names = FileImporter.files(in: [folder], kind: .granola).map(\.lastPathComponent)
        #expect(names == ["Export.md", "cache-v3.json"])
        // Picked by hand, any JSON file is still tried.
        #expect(FileImporter.files(in: [folder.appending(path: "storage.json")], kind: .granola).count == 1)
    }
}
