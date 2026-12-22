import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// A temporary folder that tests write fixture vaults into.
struct TemporaryFolder {
    let url = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-tests-\(UUID().uuidString)", directoryHint: .isDirectory)

    func write(_ path: String, _ text: String) throws {
        let file = url.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    func folder(_ path: String) throws {
        try FileManager.default.createDirectory(at: url.appending(path: path), withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

@Suite struct VaultWriterTests {
    let temp = TemporaryFolder()

    @Test func createsNotesAndFoldersAndLeavesNoTempFiles() async throws {
        defer { temp.remove() }
        let url = temp.url.appending(path: "Mindora/Meetings/2026/12/note.md")
        let writer = VaultWriter()
        #expect(try await writer.update(url) { $0 == nil ? "first" : nil } == "first")
        #expect(try await writer.update(url) { ($0 ?? "") + " second" } == "first second")
        let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(names == ["note.md"])  // Hidden temp files included: none are left.
    }

    @Test func keepsTheNotesCreationDate() async throws {
        defer { temp.remove() }
        try temp.write("note.md", "old")
        let url = temp.url.appending(path: "note.md")
        let created = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path)
        try await VaultWriter().update(url) { _ in "new" }
        let after = try FileManager.default.attributesOfItem(atPath: url.path)[.creationDate] as? Date
        #expect(after == created)
        #expect(try String(contentsOf: url, encoding: .utf8) == "new")
    }

    @Test func writesNothingWhenNothingChanges() async throws {
        defer { temp.remove() }
        try temp.write("note.md", "same")
        let url = temp.url.appending(path: "note.md")
        let before = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        try await Task.sleep(for: .milliseconds(20))
        try await VaultWriter().update(url) { $0 }
        try await VaultWriter().update(url) { _ in nil }
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == before)
    }

    @Test func reappliesTheUpdateWhenYouEditMeanwhile() async throws {
        defer { temp.remove() }
        try temp.write("note.md", "mine")
        let url = temp.url.appending(path: "note.md")
        let edits = Mutex(0)
        // Between Mindora's read and its swap, you save a change once.
        let writer = VaultWriter { url in
            let first = edits.withLock { count in
                count += 1
                return count == 1
            }
            if first { try? Data("mine, edited".utf8).write(to: url) }
        }
        let text = try await writer.update(url) { ($0 ?? "") + " +mindora" }
        #expect(text == "mine, edited +mindora")
        #expect(try String(contentsOf: url, encoding: .utf8) == "mine, edited +mindora")
    }

    @Test func givesUpRatherThanOverwriteANoteThatKeepsChanging() async throws {
        defer { temp.remove() }
        try temp.write("note.md", "mine")
        let url = temp.url.appending(path: "note.md")
        let count = Mutex(0)
        let writer = VaultWriter { url in
            let n = count.withLock { count in
                count += 1
                return count
            }
            try? Data("edit \(n)".utf8).write(to: url)
        }
        await #expect(throws: VaultWriter.WriteError.keptChanging(url.path)) {
            try await writer.update(url) { ($0 ?? "") + " +mindora" }
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == "edit 3")  // Your last edit, not Mindora's.
    }

    @Test func refusesANoteThatIsntUTF8() async throws {
        defer { temp.remove() }
        try temp.folder("")
        let url = temp.url.appending(path: "note.md")
        let latin1 = Data([0x63, 0x61, 0x66, 0xE9])  // "café" in Windows-1252.
        try latin1.write(to: url)
        await #expect(throws: VaultWriter.WriteError.notUTF8(url.path)) { try await VaultWriter().update(url) { ($0 ?? "") + "!" } }
        #expect(try Data(contentsOf: url) == latin1)
    }
}

@Suite struct VaultTests {
    let temp = TemporaryFolder()

    @Test func resolvesPathsOnlyInsideTheVault() {
        let vault = Vault(root: URL(filePath: "/V", directoryHint: .isDirectory))
        #expect(vault.url(for: "Mindora/Meetings/a b.md")?.path == "/V/Mindora/Meetings/a b.md")
        for path in ["../x.md", "/etc/hosts", "a//b.md", "", "a/./b.md", "Mindora/../../x"] {
            #expect(vault.url(for: path) == nil, "\(path)")
        }
    }

    @Test func explainsWhatsWrong() throws {
        defer { temp.remove() }
        #expect(Vault(root: temp.url).problems() == ["The vault folder \(temp.url.path) doesn't exist."])
        try temp.write("Mindora", "a file where the folder should be")
        let vault = Vault(root: temp.url)
        #expect(vault.problems() == ["Mindora in the vault is a file, not a folder."])
        #expect(vault.warnings().first?.contains("hasn't been opened in Obsidian") == true)
    }

    @Test func findsTheVaultAroundAFolderInsideIt() throws {
        defer { temp.remove() }
        try temp.folder(".obsidian")
        try temp.folder("Areas/Work")
        let inner = Vault(root: temp.url.appending(path: "Areas/Work"))
        #expect(Vault.enclosingVault(of: inner.root)?.standardizedFileURL.path == temp.url.standardizedFileURL.path)
        #expect(inner.warnings().first?.contains("inside the vault") == true)
        #expect(Vault(root: temp.url).isObsidianVault)
        #expect(Vault(root: temp.url).warnings().isEmpty)
    }

    @Test func cleansTheMainFolderSetting() {
        #expect(Vault.cleanFolder("Mindora") == "Mindora")
        #expect(Vault.cleanFolder(" Areas / Mindora/ ") == "Areas/Mindora")
        #expect(Vault.cleanFolder("./Mindora") == "Mindora")
        for bad in ["", "/", "../Mindora", "Areas/../..", ".hidden", "  "] {
            #expect(Vault.cleanFolder(bad) == nil, "\(bad)")
        }
        #expect(Vault(root: URL(filePath: "/V"), mainFolder: "../x").mainFolder == "Mindora")
        let config = try? JSONDecoder().decode(MindoraConfig.self, from: Data(#"{"vault": {"mainFolder": "../../etc"}}"#.utf8))
        #expect(config?.vault.mainFolder == "Mindora")
    }

    @Test func makesSafeFileNames() {
        #expect(Vault.safeFileName("Q1: roadmap / plan?") == "Q1 roadmap plan")
        #expect(Vault.safeFileName("a#b^c[d]e|f") == "a b c d e f")
        #expect(Vault.safeFileName("..hidden") == "hidden")
        #expect(Vault.safeFileName("  ") == "Untitled")
        #expect(Vault.safeFileName(String(repeating: "x", count: 300)).count == 120)
    }

    @Test func countsNoteNamesSkippingHiddenFolders() throws {
        defer { temp.remove() }
        try temp.write("People/Priya Sharma.md", "")
        try temp.write("Archive/Priya Sharma.md", "")
        try temp.write("Alex.md", "")
        try temp.write(".obsidian/workspace.md", "")
        try temp.write("image.png", "")
        let counts = Vault(root: temp.url).noteNameCounts()
        #expect(counts == ["Priya Sharma": 2, "Alex": 1])
    }

    @Test func buildsObsidianLinks() {
        let note = URL(filePath: "/Users/me/My Vault/a&b #1+c.md")
        #expect(ObsidianLink.open(note)?.absoluteString == "obsidian://open?path=/Users/me/My%20Vault/a%26b%20%231%2Bc.md")
        #expect(ObsidianLink.openVault(URL(filePath: "/Users/me/My Vault", directoryHint: .isDirectory))?.absoluteString == "obsidian://open?vault=My%20Vault")
    }

    @Test func reportsStatusForTheAPI() throws {
        defer { temp.remove() }
        try temp.folder(".obsidian")
        let ready = VaultStatus.check(MindoraConfig.Vault(path: temp.url.path, mainFolder: "Mindora"))
        #expect(ready.ready && ready.problems.isEmpty && ready.warnings.isEmpty)
        #expect(ready.conventions?.isObsidianVault == true)
        let none = VaultStatus.check(MindoraConfig.Vault())
        #expect(!none.ready && none.problems == ["No vault chosen yet."])
    }
}

@Suite struct VaultConventionsTests {
    let temp = TemporaryFolder()

    @Test func usesObsidiansDefaultsWhenThereAreNoSettings() throws {
        defer { temp.remove() }
        try temp.folder(".obsidian")
        let conventions = VaultConventions.read(vault: temp.url)
        #expect(conventions.isObsidianVault)
        #expect(conventions.linkStyle == .wikilink && conventions.linkPath == .shortest)
        #expect(conventions.attachmentFolder == "/")
        #expect(conventions.dailyNotes == .init(enabled: false, folder: "", format: "YYYY-MM-DD", source: "Daily notes"))
        #expect(VaultConventions.read(vault: temp.url.appending(path: "nowhere")).isObsidianVault == false)
    }

    @Test func readsTheVaultsSettings() throws {
        defer { temp.remove() }
        try temp.write(".obsidian/app.json", #"{"useMarkdownLinks": true, "newLinkFormat": "relative", "attachmentFolderPath": "./attachments", "newFileLocation": "folder", "newFileFolderPath": "Inbox"}"#)
        try temp.write(".obsidian/core-plugins.json", #"["daily-notes", "bases", "templates"]"#)
        try temp.write(".obsidian/community-plugins.json", #"["obsidian-tasks-plugin", "dataview"]"#)
        try temp.write(".obsidian/daily-notes.json", #"{"folder": "Journal/Daily/", "format": "YYYY/MM/YYYY-MM-DD"}"#)
        let conventions = VaultConventions.read(vault: temp.url)
        #expect(conventions.linkStyle == .markdown && conventions.linkPath == .relative)
        #expect(conventions.attachmentFolder == "./attachments")
        #expect(conventions.newNoteLocation == "folder:Inbox")
        #expect(conventions.hasBases && conventions.hasTasks && conventions.hasDataview && !conventions.hasTemplater)
        #expect(conventions.dailyNotes == .init(enabled: true, folder: "Journal/Daily", format: "YYYY/MM/YYYY-MM-DD", source: "Daily notes"))
    }

    @Test func readsBothCorePluginFormatsAndPeriodicNotes() throws {
        defer { temp.remove() }
        try temp.write(".obsidian/core-plugins.json", #"{"daily-notes": true, "bases": false, "templates": true}"#)
        try temp.write(".obsidian/community-plugins.json", #"["periodic-notes"]"#)
        try temp.write(".obsidian/plugins/periodic-notes/data.json", #"{"daily": {"enabled": true, "folder": "Periodic/Daily", "format": "YYYY-MM-DD dddd"}}"#)
        let conventions = VaultConventions.read(vault: temp.url)
        #expect(conventions.corePlugins == ["daily-notes", "templates"])
        #expect(conventions.dailyNotes == .init(enabled: true, folder: "Periodic/Daily", format: "YYYY-MM-DD dddd", source: "Periodic Notes"))
    }

    @Test func namesDailyNotesFromTheirFormat() {
        let utc = TimeZone(identifier: "UTC")!
        let date = ISO8601DateFormatter().date(from: "2026-12-15T09:05:07Z")!
        var conventions = VaultConventions.defaults
        let cases: [(String, String, String)] = [
            ("", "YYYY-MM-DD", "2026-12-15.md"),
            ("Journal", "YYYY/MM/YYYY-MM-DD", "Journal/2026/12/2026-12-15.md"),
            ("", "dddd, MMMM Do YYYY", "Tuesday, December 15th 2026.md"),
            ("", "ddd D MMM YY", "Tue 15 Dec 26.md"),
            ("", "[Week] WW, GGGG", "Week 51, 2026.md"),
            ("", "YYYY-MM-DD HH:mm:ss A", "2026-12-15 09:05:07 AM.md"),
            ("", "Q[Q]-DDDD", "4Q-349.md"),
        ]
        for (folder, format, expected) in cases {
            conventions.dailyNotes = .init(enabled: true, folder: folder, format: format, source: "Daily notes")
            #expect(conventions.dailyNotePath(for: date, timeZone: utc) == expected, "\(format)")
        }
    }

    @Test func placesAttachmentsTheWayObsidianWould() {
        var conventions = VaultConventions.defaults
        let note = "Mindora/Meetings/2026/12/note.md"
        let cases = [("/", ""), ("./", "Mindora/Meetings/2026/12"), ("./attachments", "Mindora/Meetings/2026/12/attachments"), ("Assets", "Assets"), ("/Assets/", "Assets")]
        for (setting, expected) in cases {
            conventions.attachmentFolder = setting
            #expect(conventions.attachmentFolder(forNoteAt: note) == expected, "\(setting)")
        }
    }
}

@Suite struct LinkFormatterTests {
    let source = "Mindora/Meetings/2026/12/2026-12-15 1030 Teams call.md"
    let person = "Mindora/People/Priya Sharma.md"
    let slide = "Mindora/Meetings/2026/12/_assets/sync/slide-03.webp"

    func formatter(_ style: VaultConventions.LinkStyle, _ path: VaultConventions.LinkPath, counts: [String: Int] = ["Priya Sharma": 1]) -> LinkFormatter {
        var conventions = VaultConventions.defaults
        conventions.linkStyle = style
        conventions.linkPath = path
        return LinkFormatter(conventions: conventions, nameCounts: counts)
    }

    @Test func writesWikilinks() {
        #expect(formatter(.wikilink, .shortest).link(to: person, from: source) == "[[Priya Sharma]]")
        #expect(formatter(.wikilink, .shortest, counts: ["Priya Sharma": 2]).link(to: person, from: source) == "[[Mindora/People/Priya Sharma]]")
        #expect(formatter(.wikilink, .shortest).link(to: person, from: source, label: "Priya") == "[[Priya Sharma|Priya]]")
        #expect(formatter(.wikilink, .absolute).link(to: person, from: source) == "[[Mindora/People/Priya Sharma]]")
        #expect(formatter(.wikilink, .relative).link(to: person, from: source) == "[[../../../People/Priya Sharma]]")
    }

    @Test func writesMarkdownLinks() {
        #expect(formatter(.markdown, .shortest).link(to: person, from: source) == "[Priya Sharma](Priya%20Sharma.md)")
        #expect(formatter(.markdown, .absolute).link(to: "Mindora/People/A (B).md", from: source, label: "A") == "[A](Mindora/People/A%20%28B%29.md)")
    }

    @Test func embedsAttachments() {
        #expect(formatter(.wikilink, .shortest).embed(slide, from: source, width: 640) == "![[\(slide)|640]]")
        #expect(formatter(.markdown, .absolute).embed(slide, from: source, width: 640) == "![|640](\(slide))")
        #expect(formatter(.wikilink, .relative).embed(slide, from: source) == "![[_assets/sync/slide-03.webp]]")
    }
}

@Suite struct NoteIDIndexTests {
    let temp = TemporaryFolder()

    @Test func aMovedNoteIsFoundAndRememberedAndMovedAgain() throws {
        defer { temp.remove() }
        try temp.write("Mindora/Meetings/a.md", "---\nid: mtg_A\n---\nbody")
        try temp.write("Mindora/Meetings/b.md", "---\nid: \"mtg_B\"\n---\nbody")
        let vault = Vault(root: temp.url)
        #expect(vault.note(withID: "mtg_A", under: "Mindora")?.lastPathComponent == "a.md")
        // Found in the same walk, remembered: still right after it moves, found again by walking.
        try FileManager.default.createDirectory(at: temp.url.appending(path: "Mindora/Archive"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: temp.url.appending(path: "Mindora/Meetings/a.md"), to: temp.url.appending(path: "Mindora/Archive/a.md"))
        #expect(vault.note(withID: "mtg_A", under: "Mindora")?.path.hasSuffix("Archive/a.md") == true)
        #expect(vault.note(withID: "mtg_B", under: "Mindora")?.lastPathComponent == "b.md")
        // A remembered note whose id was changed isn't returned for the old id.
        try temp.write("Mindora/Meetings/b.md", "---\nid: mtg_C\n---\nbody")
        #expect(vault.note(withID: "mtg_B", under: "Mindora") == nil)
        // A remembered note outside the folder asked about isn't returned.
        #expect(vault.note(withID: "mtg_A", under: "Mindora/Meetings") == nil)
    }

    @Test func readsTheFrontmatterID() {
        #expect(Vault.idLine(in: "---\ntitle: x\nid: mtg_1\n---\n") == "mtg_1")
        #expect(Vault.idLine(in: "---\nid: \"per_2\"\n---") == "per_2")
        #expect(Vault.idLine(in: "no frontmatter\nid: mtg_1") == nil)
        #expect(Vault.idLine(in: "---\ntitle: x\n---\nid: mtg_1") == nil)
    }
}
