import Foundation
import Synchronization
import Testing
@testable import MindoraCore

// M4.2a: the path policy and the Mac tools on a temporary home, with fake system services.

/// Files services over a temporary home: a Trash folder of its own, tags in memory.
final class FakeFileServices: AgentFileServices {
    let trashFolder: URL
    let tagStore = Mutex<[String: [String]]>([:])
    let found = Mutex<[URL]>([])
    let failTrash = Mutex<Set<String>>([])
    let revealed = Mutex<[URL]>([])

    init(trash: URL) { trashFolder = trash }

    func search(_ query: String, in folder: URL, excluding: [URL], limit: Int) async throws -> [URL] { found.withLock { $0 } }

    func trash(_ url: URL) throws -> URL {
        if failTrash.withLock({ $0.contains(url.lastPathComponent) }) { throw AgentToolError("can't") }
        try FileManager.default.createDirectory(at: trashFolder, withIntermediateDirectories: true)
        let target = AgentPaths.freeName(for: trashFolder.appending(path: url.lastPathComponent))
        try FileManager.default.moveItem(at: url, to: target)
        return target
    }

    func tags(of url: URL) throws -> [String] { tagStore.withLock { $0[url.path] ?? [] } }
    let failTags = Mutex<Set<String>>([])
    func setTags(_ tags: [String], on url: URL) throws {
        if failTags.withLock({ $0.contains(url.lastPathComponent) }) { throw AgentToolError("locked") }
        tagStore.withLock { $0[url.path] = tags }
    }
    func reveal(_ urls: [URL]) async { revealed.withLock { $0 += urls } }
    func zip(_ items: [URL], to output: URL) async throws { try Data("zip".utf8).write(to: output) }
}

/// Conversions that write marker files and remember what they were asked.
final class FakeConverter: AgentConverting {
    let calls = Mutex<[String]>([])
    let pages = 10

    private func make(_ url: URL, _ call: String) throws {
        calls.withLock { $0.append(call) }
        try Data(call.utf8).write(to: url)
    }

    let failPDF = Mutex(false)
    func imagesToPDF(_ images: [URL], output: URL) async throws {
        if failPDF.withLock({ $0 }) { throw AgentToolError("no PDF") }
        try make(output, "images \(images.count)")
    }
    func mergePDFs(_ pdfs: [URL], output: URL) async throws { try make(output, "merge \(pdfs.count)") }
    func splitPDF(_ pdf: URL, ranges: [ClosedRange<Int>], outputs: [URL]) async throws {
        for (range, output) in zip(ranges, outputs) { try make(output, "split \(range)") }
    }
    func pageCount(of pdf: URL) async throws -> Int { pages }
    func compressPDF(_ pdf: URL, output: URL) async throws { try make(output, "compress") }
    func convertImage(_ image: URL, format: String, maxPixels: Int?, output: URL) async throws { try make(output, "image \(format) \(maxPixels ?? 0)") }
    func recognizeText(in image: URL) async throws -> String { "RECEIPT TOTAL 12.50" }
    func extractText(from file: URL) async throws -> String { "text of \(file.lastPathComponent)" }
    func extractPages(from file: URL) async throws -> (pages: [String], unit: String) {
        (["Page one of \(file.lastPathComponent): the infra budget is approved.", "Page two: hiring plan for Q1."], "page")
    }
    func markdownToPDF(_ markdown: String, output: URL) async throws { try make(output, "markdown") }
    func transcode(_ media: URL, format: String, output: URL) async throws { try make(output, "media \(format)") }
}

final class FakeSystemServices: AgentSystemServices {
    let clipboard = Mutex<String?>("old clip")
    let volume = Mutex(40)
    let opened = Mutex<[String]>([])

    func runningApps() async -> [AgentRunningApp] {
        [AgentRunningApp(name: "Finder", bundleID: "com.apple.finder", frontmost: false), AgentRunningApp(name: "Dia", bundleID: nil, frontmost: true)]
    }
    func openApp(_ app: String) async throws -> String { opened.withLock { $0.append(app) }; return app }
    func quitApp(_ app: String) async throws -> String { app }
    func openURL(_ url: URL) async throws { opened.withLock { $0.append(url.absoluteString) } }
    func clipboardText() async -> String? { clipboard.withLock { $0 } }
    func setClipboardText(_ text: String) async { clipboard.withLock { $0 = text } }
    func screenText() async throws -> String { "screen text" }
    func screenshot(to output: URL) async throws { try Data("png".utf8).write(to: output) }
    func cameraStill(to output: URL) async throws { try Data("jpg".utf8).write(to: output) }
    func status() async -> AgentSystemStatus { AgentSystemStatus(battery: 80, charging: false, onBattery: true, wifi: "Home", wifiOn: true, volume: volume.withLock { $0 }) }
    func setVolume(_ percent: Int) async throws { volume.withLock { $0 = percent } }
}

/// A temporary home with Documents, Downloads, a vault and a Library.
struct MacToolsFixture {
    let root: URL
    let home: URL
    let files: FakeFileServices
    let convert = FakeConverter()
    let system = FakeSystemServices()

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "mindora-mac-\(UUID().uuidString)")
        home = root.appending(path: "home")
        files = FakeFileServices(trash: root.appending(path: "Trash"))
        for folder in ["Documents", "Downloads", "Library/Keychains", ".ssh", "Documents/Vault/.obsidian"] {
            try FileManager.default.createDirectory(at: home.appending(path: folder), withIntermediateDirectories: true)
        }
        try write("Downloads/invoice.pdf", "pdf")
        try write("Downloads/photo.heic", "heic")
        try write("Documents/notes.txt", "hello notes")
        try write("Library/Keychains/login.keychain", "secret")
        try write(".ssh/id_ed25519", "secret")
        try write("Documents/Vault/Note.md", "vault note")
    }

    var paths: AgentPaths { AgentPaths(home: home, blocked: [home.appending(path: "Documents/Vault")]) }

    func write(_ path: String, _ text: String) throws {
        let url = home.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: home.appending(path: path).path) }

    var tools: [AgentTool] {
        let paths = paths
        return MacTools(files: files, convert: convert, system: system, paths: { paths }).tools()
    }

    func run(_ name: String, _ arguments: [String: JSONValue]) async throws -> ToolResult {
        guard let tool = tools.first(where: { $0.name == name }) else { throw AgentToolError("no \(name)") }
        return try await tool.handler(.object(arguments), ToolContext(runID: "r", broker: ApprovalBroker()))
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

func list(_ items: String...) -> JSONValue { .array(items.map(JSONValue.string)) }

@Suite struct AgentPathsTests {
    @Test func onlyYourHomeAndNeverLibraryHiddenOrTheVault() throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        let paths = fixture.paths
        #expect(paths.display(try paths.resolve("~/Downloads/invoice.pdf")) == "~/Downloads/invoice.pdf")
        #expect(paths.display(try paths.resolve("Documents/notes.txt")) == "~/Documents/notes.txt")
        #expect(paths.display(try paths.resolve(fixture.home.appending(path: "Downloads").path)) == "~/Downloads")
        for refused in ["/etc/hosts", "~/Library/Keychains/login.keychain", "~/.ssh/id_ed25519", "~/Documents/Vault/Note.md", "~/../outside.txt", "~/Documents/../../x", ""] {
            #expect(throws: AgentPaths.Refusal.self, "\(refused)") { try paths.resolve(refused) }
        }
        // A link out of your home doesn't lead out of it.
        try FileManager.default.createSymbolicLink(at: fixture.home.appending(path: "Documents/etc"), withDestinationURL: URL(filePath: "/etc"))
        #expect(throws: AgentPaths.Refusal.self) { try paths.resolve("~/Documents/etc/hosts") }
        #expect(throws: AgentPaths.Refusal.self) { try paths.existing("~/Documents/missing.txt") }
    }

    @Test func homeAndItsMainFoldersDontMove() throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        #expect(throws: AgentPaths.Refusal.self) { try fixture.paths.movable("~") }
        #expect(throws: AgentPaths.Refusal.self) { try fixture.paths.movable("~/Documents") }
        #expect(try fixture.paths.movable("~/Documents/notes.txt").lastPathComponent == "notes.txt")
    }

    @Test func freeNamesNeverOverwrite() throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        let taken = fixture.home.appending(path: "Downloads/invoice.pdf")
        #expect(AgentPaths.freeName(for: taken).lastPathComponent == "invoice 2.pdf")
        let planned: Set<String> = [fixture.home.appending(path: "Downloads/invoice 2.pdf").standardizedFileURL.path]
        #expect(AgentPaths.freeName(for: taken, taken: planned).lastPathComponent == "invoice 3.pdf")
    }
}

@Suite struct MacToolsTests {
    @Test func everyToolDeclaresItsRiskAndTheSensitiveOnesAlwaysAsk() throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        let tools = fixture.tools
        #expect(Set(tools.map(\.name)).count == tools.count)
        let byName = Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0) })
        #expect(byName["app_quit"]?.risk == .destructive)
        #expect(byName["url_open"]?.risk == .external)
        for name in ["screen_read", "screenshot", "camera_capture"] { #expect(byName[name]?.alwaysAsk == true, "\(name)") }
        #expect(byName["files_search"]?.alwaysAsk == false)
    }

    @Test func searchShowsOnlyAllowedFiles() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        fixture.files.found.withLock {
            $0 = [
                fixture.home.appending(path: "Downloads/invoice.pdf"), fixture.home.appending(path: "Library/Keychains/login.keychain"),
                fixture.home.appending(path: "Documents/Vault/Note.md"), URL(filePath: "/etc/hosts"),
            ]
        }
        let result = try await fixture.run("files_search", ["query": .string("invoice")])
        #expect(result.text == "- ~/Downloads/invoice.pdf")
    }

    @Test func readIsUntrustedAndRefusesTheVault() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        let text = try await fixture.run("file_read", ["path": .string("~/Documents/notes.txt")])
        #expect(text.text == "hello notes" && text.untrusted)
        let pdf = try await fixture.run("file_read", ["path": .string("~/Downloads/invoice.pdf")])
        #expect(pdf.text == "text of invoice.pdf")
        await #expect(throws: (any Error).self) { try await fixture.run("file_read", ["path": .string("~/Documents/Vault/Note.md")]) }
        await #expect(throws: (any Error).self) { try await fixture.run("file_read", ["path": .string("~/.ssh/id_ed25519")]) }
    }

    @Test func copyAndUndo() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        let result = try await fixture.run("files_copy", ["from": .string("~/Downloads/invoice.pdf"), "to_folder": .string("~/Downloads")])
        #expect(result.text == "Copied to ~/Downloads/invoice 2.pdf.")
        #expect(fixture.exists("Downloads/invoice 2.pdf"))
        try await result.undo?()
        #expect(!fixture.exists("Downloads/invoice 2.pdf"))
        #expect(fixture.exists("Downloads/invoice.pdf"))
    }

    @Test func movesAreAllOrNothingAndUndoPutsThemBack() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        let moves = JSONValue.array([
            .object(["from": .string("~/Downloads/invoice.pdf"), "to": .string("~/Documents/Projects/X/Invoice 2026.pdf")]),
            .object(["from": .string("~/Downloads/photo.heic"), "to": .string("~/Documents")]),
        ])
        let result = try await fixture.run("files_move", ["moves": moves])
        #expect(fixture.exists("Documents/Projects/X/Invoice 2026.pdf") && fixture.exists("Documents/photo.heic"))
        #expect(!fixture.exists("Downloads/invoice.pdf"))
        try await result.undo?()
        #expect(fixture.exists("Downloads/invoice.pdf") && fixture.exists("Downloads/photo.heic"))
        // The folders the move made go once empty.
        #expect(!fixture.exists("Documents/Projects"))

        // One bad move: nothing moves.
        let bad = JSONValue.array([
            .object(["from": .string("~/Downloads/invoice.pdf"), "to": .string("~/Documents")]),
            .object(["from": .string("~/Downloads/missing.pdf"), "to": .string("~/Documents")]),
        ])
        await #expect(throws: (any Error).self) { try await fixture.run("files_move", ["moves": bad]) }
        #expect(fixture.exists("Downloads/invoice.pdf"))
        // Into the vault, or moving a main folder: refused.
        await #expect(throws: (any Error).self) {
            try await fixture.run("files_move", ["moves": .array([.object(["from": .string("~/Downloads/invoice.pdf"), "to": .string("~/Documents/Vault")])])])
        }
        await #expect(throws: (any Error).self) {
            try await fixture.run("files_move", ["moves": .array([.object(["from": .string("~/Downloads"), "to": .string("~/Documents")])])])
        }
    }

    @Test func twoMovesToOneNameGetTwoNames() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        try fixture.write("Downloads/a/report.pdf", "a")
        try fixture.write("Downloads/b/report.pdf", "b")
        let moves = JSONValue.array([
            .object(["from": .string("~/Downloads/a/report.pdf"), "to": .string("~/Documents")]),
            .object(["from": .string("~/Downloads/b/report.pdf"), "to": .string("~/Documents")]),
        ])
        _ = try await fixture.run("files_move", ["moves": moves])
        #expect(fixture.exists("Documents/report.pdf") && fixture.exists("Documents/report 2.pdf"))
    }

    @Test func trashIsAllOrNothingAndUndoable() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        fixture.files.failTrash.withLock { $0 = ["photo.heic"] }
        await #expect(throws: (any Error).self) {
            try await fixture.run("files_trash", ["paths": list("~/Downloads/invoice.pdf", "~/Downloads/photo.heic")])
        }
        #expect(fixture.exists("Downloads/invoice.pdf"))
        fixture.files.failTrash.withLock { $0 = [] }
        let result = try await fixture.run("files_trash", ["paths": list("~/Downloads/invoice.pdf")])
        #expect(!fixture.exists("Downloads/invoice.pdf"))
        try await result.undo?()
        #expect(fixture.exists("Downloads/invoice.pdf"))
        await #expect(throws: (any Error).self) { try await fixture.run("files_trash", ["paths": list("~/Documents")]) }
    }

    @Test func tagsAndUndo() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        let url = try fixture.paths.existing("~/Documents/notes.txt")
        try fixture.files.setTags(["Red"], on: url)
        let result = try await fixture.run("files_tag", ["paths": list("~/Documents/notes.txt"), "tags": list("Work")])
        #expect(try fixture.files.tags(of: url) == ["Red", "Work"])
        try await result.undo?()
        #expect(try fixture.files.tags(of: url) == ["Red"])
        _ = try await fixture.run("files_tag", ["paths": list("~/Documents/notes.txt"), "tags": list("Red"), "mode": .string("remove")])
        #expect(try fixture.files.tags(of: url).isEmpty)
    }

    @Test func conversionsNameOutputsBesideTheirInputsAndUndo() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        let pdf = try await fixture.run("images_to_pdf", ["images": list("~/Downloads/photo.heic"), "name": .string("Receipt")])
        #expect(pdf.text == "Made ~/Downloads/Receipt.pdf (1 pages).")
        try await pdf.undo?()
        #expect(!fixture.exists("Downloads/Receipt.pdf"))
        let parts = try await fixture.run("pdf_split", ["pdf": .string("~/Downloads/invoice.pdf"), "ranges": list("1-3", "4")])
        #expect(fixture.exists("Downloads/invoice (pages 1-3).pdf") && fixture.exists("Downloads/invoice (page 4).pdf"))
        try await parts.undo?()
        #expect(!fixture.exists("Downloads/invoice (page 4).pdf"))
        await #expect(throws: (any Error).self) { try await fixture.run("pdf_split", ["pdf": .string("~/Downloads/invoice.pdf"), "ranges": list("8-12")]) }
        await #expect(throws: (any Error).self) { try await fixture.run("images_to_pdf", ["images": list("~/Documents/notes.txt")]) }
        let small = try await fixture.run("image_convert", ["image": .string("~/Downloads/photo.heic"), "format": .string("jpeg"), "max_pixels": .number(1e20)])
        #expect(small.text.hasPrefix("Made ~/Downloads/photo (small).jpg"))
        #expect(fixture.convert.calls.withLock { $0.last } == "image jpg 20000")
        // A name can't climb out of its folder.
        let doc = try await fixture.run("markdown_to_pdf", ["markdown": .string("# Hi"), "name": .string("../../escape")])
        #expect(doc.text.hasPrefix("Made ~/Documents/"))
    }

    @Test func pageRanges() throws {
        #expect(try MacTools.pageRange("3", pages: 5) == 3...3)
        #expect(try MacTools.pageRange("2 – 4", pages: 5) == 2...4)
        for bad in ["0", "4-2", "1-9", "x", "1-2-3"] {
            #expect(throws: AgentToolError.self) { try MacTools.pageRange(bad, pages: 5) }
        }
    }

    @Test func urlsMustBeWebAddresses() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.run("url_open", ["url": .string("https://example.com/a?b=c")])
        for bad in ["file:///etc/hosts", "javascript:alert(1)", "mindora://meeting/x", "https://"] {
            await #expect(throws: (any Error).self, "\(bad)") { try await fixture.run("url_open", ["url": .string(bad)]) }
        }
    }

    @Test func clipboardAndVolumeUndo() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        let read = try await fixture.run("clipboard_read", [:])
        #expect(read.text == "old clip" && read.untrusted && read.localOnly)
        let write = try await fixture.run("clipboard_write", ["text": .string("new")])
        #expect(fixture.system.clipboard.withLock { $0 } == "new")
        try await write.undo?()
        #expect(fixture.system.clipboard.withLock { $0 } == "old clip")
        let volume = try await fixture.run("volume_set", ["percent": .number(150)])
        #expect(fixture.system.volume.withLock { $0 } == 100)
        try await volume.undo?()
        #expect(fixture.system.volume.withLock { $0 } == 40)
        #expect(try await fixture.run("system_status", [:]).text.contains("battery: 80%, on battery"))
    }

    @Test func cameraSavesAPhotoAndAPDFAndReadsIt() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        try FileManager.default.createDirectory(at: fixture.home.appending(path: "Pictures"), withIntermediateDirectories: true)
        let result = try await fixture.run("camera_capture", ["pdf": .bool(true), "name": .string("Receipt")])
        #expect(fixture.exists("Pictures/Receipt.jpg") && fixture.exists("Pictures/Receipt.pdf"))
        #expect(result.text.contains("RECEIPT TOTAL 12.50") && result.untrusted && result.localOnly)
        try await result.undo?()
        #expect(!fixture.exists("Pictures/Receipt.jpg") && !fixture.exists("Pictures/Receipt.pdf"))
    }

    @Test func alwaysAskToolsAskEveryTime() async {
        let broker = ApprovalBroker()
        let tool = AgentTool(name: "look", description: "", parameters: .schema([:]), risk: .read, alwaysAsk: true) { _, _ in ToolResult(text: "saw") }
        let runner = AgentRunner(
            model: ScriptedAgentModel([
                ScriptedAgentModel.call("look"), ScriptedAgentModel.answer("ok"), ScriptedAgentModel.call("look"), ScriptedAgentModel.answer("ok"),
                ScriptedAgentModel.call("look"),
            ]).model,
            tools: [tool], broker: broker)
        let asked = Mutex(0)
        let answering = Task {
            for await requests in await broker.changes() {
                for request in requests {
                    asked.withLock { $0 += 1 }
                    await broker.answer(request.id, .session)
                }
            }
        }
        defer { answering.cancel() }
        _ = await collect(await runner.run("one"))
        _ = await collect(await runner.run("two"))
        #expect(asked.withLock { $0 } == 2)
        // A deny rule still wins.
        let denied = await collect(await runner.run("three", policy: AgentPolicy(rules: [.read: .deny])))
        #expect(denied.contains { if case .toolResult(_, _, "denied", _) = $0 { true } else { false } })
    }
}

// MARK: - Review fixes (M4.2a)

@Suite struct MacToolsReviewFixTests {
    @Test func caseDoesntGetPastThePolicy() throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        for path in ["~/library/Keychains/login.keychain", "~/LIBRARY", "~/documents/vault/Note.md", "~/Documents/VAULT"] {
            #expect(throws: AgentPaths.Refusal.self, "\(path)") { try fixture.paths.resolve(path) }
        }
    }

    @Test func aSymlinkIsMovedOrTrashedItselfNotWhatItPointsTo() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        try fixture.write("Projects/Real/file.txt", "keep")
        try FileManager.default.createSymbolicLink(at: fixture.home.appending(path: "Downloads/Link"), withDestinationURL: fixture.home.appending(path: "Projects/Real"))
        let result = try await fixture.run("files_trash", ["paths": list("~/Downloads/Link")])
        #expect(result.text.contains("~/Downloads/Link"))
        #expect(fixture.exists("Projects/Real/file.txt"))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: fixture.home.appending(path: "Downloads/Link").path)) == nil)
        try await result.undo?()
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: fixture.home.appending(path: "Downloads/Link").path)) != nil)
    }

    @Test func wholeFoldersHoldingBlockedPlacesAreRefused() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        await #expect(throws: (any Error).self) { try await fixture.run("files_zip", ["paths": list("~")]) }
        await #expect(throws: (any Error).self) { try await fixture.run("files_copy", ["from": .string("~"), "to_folder": .string("~/Downloads")]) }
        // ~/Documents holds the vault.
        await #expect(throws: (any Error).self) { try await fixture.run("files_copy", ["from": .string("~/Documents"), "to_folder": .string("~/Downloads")]) }
        // A deeper vault: its parent folder can't be trashed or moved.
        try FileManager.default.createDirectory(at: fixture.home.appending(path: "Notes/Obsidian/Vault"), withIntermediateDirectories: true)
        let paths = AgentPaths(home: fixture.home, blocked: [fixture.home.appending(path: "Notes/Obsidian/Vault")])
        #expect(throws: AgentPaths.Refusal.self) { try paths.movable("~/Notes/Obsidian") }
        #expect(throws: AgentPaths.Refusal.self) { try paths.whole("~/Notes") }
    }

    @Test func aFolderCantBeCopiedOrZippedIntoItself() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        try fixture.write("Projects/A/sub/file.txt", "x")
        await #expect(throws: (any Error).self) { try await fixture.run("files_copy", ["from": .string("~/Projects/A"), "to_folder": .string("~/Projects/A/sub")]) }
        await #expect(throws: (any Error).self) { try await fixture.run("files_zip", ["paths": list("~/Projects/A"), "folder": .string("~/Projects/A/sub")]) }
        #expect(!fixture.exists("Projects/A/sub/A"))
    }

    @Test func aTagFailurePutsTheOthersBack() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        try fixture.write("Documents/b.txt", "b")
        let notes = try fixture.paths.existing("~/Documents/notes.txt")
        try fixture.files.setTags(["Red"], on: notes)
        fixture.files.failTags.withLock { $0 = ["b.txt"] }
        await #expect(throws: (any Error).self) {
            try await fixture.run("files_tag", ["paths": list("~/Documents/notes.txt", "~/Documents/b.txt"), "tags": list("Work"), "mode": .string("set")])
        }
        #expect(try fixture.files.tags(of: notes) == ["Red"])
    }

    @Test func aFailedPDFLeavesNoPhotoBehind() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        try FileManager.default.createDirectory(at: fixture.home.appending(path: "Pictures"), withIntermediateDirectories: true)
        fixture.convert.failPDF.withLock { $0 = true }
        await #expect(throws: (any Error).self) { try await fixture.run("camera_capture", ["pdf": .bool(true), "name": .string("Scan")]) }
        #expect(!fixture.exists("Pictures/Scan.jpg"))
    }

    @Test func bigTextFilesAreReadInPart() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        try fixture.write("Documents/big.md", String(repeating: "word ", count: 200_000))
        let result = try await fixture.run("file_read", ["path": .string("~/Documents/big.md")])
        #expect(result.text.count == 256 << 10)
    }
}
