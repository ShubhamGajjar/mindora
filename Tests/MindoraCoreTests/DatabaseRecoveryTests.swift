import Foundation
import GRDB
import Testing
@testable import MindoraCore

/// R3: a database that won't open is asked about (Retry, Quit, Start Fresh), never swapped for an
/// in-memory one, and starting fresh never deletes the old file.
@Suite struct DatabaseRecoveryTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-db-\(UUID().uuidString)", directoryHint: .isDirectory)
    var url: URL { folder.appending(path: "mindora.db") }
    let date = Date(timeIntervalSince1970: 1_800_000_000)

    struct Broken: Error, CustomStringConvertible {
        var description: String { "disk I/O error" }
    }

    func write(_ text: String, suffix: String = "") throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: url.path + suffix))
    }

    func text(_ name: String) throws -> String {
        try String(contentsOf: folder.appending(path: name), encoding: .utf8)
    }

    @Test func opensWithoutAsking() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var asked = 0
        let outcome = DatabaseRecovery.open(at: url) { _ in
            asked += 1
            return .quit
        }
        guard case .opened = outcome else {
            Issue.record("The database didn't open")
            return
        }
        #expect(asked == 0)
    }

    @Test func retryOpensOnceTheProblemGoesAway() throws {
        var failures = 2
        var problems: [String] = []
        let outcome = DatabaseRecovery.open(
            at: url,
            open: { _ in
                if failures > 0 {
                    failures -= 1
                    throw Broken()
                }
                return try Store.inMemory()
            },
            ask: { problem in
                problems.append(problem)
                return .retry
            })
        guard case .opened = outcome else {
            Issue.record("The database didn't open")
            return
        }
        #expect(problems == ["mindora.db couldn't be opened: disk I/O error", "mindora.db couldn't be opened: disk I/O error"])
    }

    @Test func quitLeavesTheFilesAlone() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write("old db")
        try write("old wal", suffix: "-wal")
        let outcome = DatabaseRecovery.open(at: url, open: { _ in throw Broken() }, ask: { _ in .quit })
        guard case .quit = outcome else {
            Issue.record("Didn't quit")
            return
        }
        #expect(try text("mindora.db") == "old db")
        #expect(try text("mindora.db-wal") == "old wal")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    @Test func startingFreshMovesTheWholeSetAsideAndOpensANewOne() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write("old db")
        try write("old wal", suffix: "-wal")
        try write("old shm", suffix: "-shm")
        var asked = 0
        let outcome = DatabaseRecovery.open(
            at: url,
            open: { url in
                // The old file is the broken one; a new one opens.
                if FileManager.default.fileExists(atPath: url.path) { throw Broken() }
                return try Store(url: url)
            },
            now: { date },
            ask: { _ in
                asked += 1
                return .startFresh
            })
        guard case .opened = outcome else {
            Issue.record("The new database didn't open")
            return
        }
        #expect(asked == 1)
        let stamp = DatabaseRecovery.timestamp(date)
        // One timestamp for the set, names SQLite still pairs up, nothing deleted.
        #expect(try text("mindora.broken-\(stamp).db") == "old db")
        #expect(try text("mindora.broken-\(stamp).db-wal") == "old wal")
        #expect(try text("mindora.broken-\(stamp).db-shm") == "old shm")
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func aSecondMoveInTheSameSecondGetsItsOwnName() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write("first")
        let first = try DatabaseRecovery.moveAside(url, at: date)
        try write("second")
        let second = try DatabaseRecovery.moveAside(url, at: date)
        let stamp = DatabaseRecovery.timestamp(date)
        #expect(first.map(\.lastPathComponent) == ["mindora.broken-\(stamp).db"])
        #expect(second.map(\.lastPathComponent) == ["mindora.broken-\(stamp)-2.db"])
        #expect(try text("mindora.broken-\(stamp).db") == "first")
        #expect(try text("mindora.broken-\(stamp)-2.db") == "second")
    }

    @Test func aMoveThatFailsHalfwayPutsTheFilesBack() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write("old db")
        try write("old wal", suffix: "-wal")
        #expect(throws: (any Error).self) { try DatabaseRecovery.moveAside(url, at: date, fileManager: FailsSecondMove()) }
        // A database apart from its WAL would lose what the WAL holds: both stay as they were.
        #expect(try text("mindora.db") == "old db")
        #expect(try text("mindora.db-wal") == "old wal")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    @Test func aMoveThatFailsIsAskedAboutWithItsError() throws {
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        try write("old db")
        // A folder that can't be changed: the rename fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        var problems: [String] = []
        let outcome = DatabaseRecovery.open(
            at: url, open: { _ in throw Broken() }, now: { date },
            ask: { problem in
                problems.append(problem)
                return problems.count == 1 ? .startFresh : .quit
            })
        guard case .quit = outcome else {
            Issue.record("Didn't quit")
            return
        }
        #expect(problems.count == 2)
        #expect(problems.last?.hasPrefix("mindora.db couldn't be moved aside:") == true)
        #expect(try text("mindora.db") == "old db")
    }

    @Test func aCorruptFileReallyFailsAndStartsFresh() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let garbage = String(repeating: "not a database ", count: 300)
        try write(garbage)
        var problems: [String] = []
        let outcome = DatabaseRecovery.open(at: url, now: { date }) { problem in
            problems.append(problem)
            return .startFresh
        }
        guard case .opened(let store) = outcome else {
            Issue.record("The new database didn't open")
            return
        }
        #expect(problems.count == 1)
        #expect(try text("mindora.broken-\(DatabaseRecovery.timestamp(date)).db") == garbage)
        #expect(try store.writer.read { try StoredJob.fetchCount($0) } == 0)  // A working, empty database.
    }
}

/// Moves the first file, then fails, like a disk that fills up mid-way.
private final class FailsSecondMove: FileManager, @unchecked Sendable {
    private var moves = 0

    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        moves += 1
        if moves == 2 { throw CocoaError(.fileWriteOutOfSpace) }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}
