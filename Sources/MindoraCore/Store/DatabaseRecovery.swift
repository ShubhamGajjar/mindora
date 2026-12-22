import Foundation

/// What happens when `mindora.db` won't open (R3). There's no silent in-memory database: the app
/// asks (Retry, Quit, or move the file aside and start fresh), and this carries the answer out, so
/// the decisions are tested apart from the alert.
public enum DatabaseRecovery {
    public enum Choice: Sendable, Equatable {
        case retry
        case quit
        /// Rename the database and its `-wal`/`-shm` files aside (never delete them), then open a new one.
        case startFresh
    }

    public enum Outcome {
        case opened(Store)
        case quit
    }

    /// Opens the database at `url`. When it fails, `ask` gets a short description of what went
    /// wrong and returns the person's choice, until a database opens or they quit.
    public static func open(
        at url: URL,
        open: (URL) throws -> Store = { try Store(url: $0) },
        now: () -> Date = Date.init,
        ask: (_ problem: String) -> Choice
    ) -> Outcome {
        var problem: String?
        while true {
            if problem == nil {
                do {
                    return .opened(try open(url))
                } catch {
                    problem = "\(url.lastPathComponent) couldn't be opened: \(error)"
                }
            }
            let choice = ask(problem ?? "")
            problem = nil
            switch choice {
            case .retry:
                continue
            case .quit:
                return .quit
            case .startFresh:
                do {
                    _ = try moveAside(url, at: now())
                } catch {
                    // Asked again with this error; the old database is never deleted to make room.
                    problem = "\(url.lastPathComponent) couldn't be moved aside: \(error)"
                }
            }
        }
    }

    /// Renames the database and its `-wal` and `-shm` files to `<name>.broken-<timestamp>.<ext>`
    /// (plus the same suffixes) in the same folder, so SQLite can still open the set. Returns the
    /// new locations of the files that existed. Never deletes anything.
    @discardableResult
    public static func moveAside(_ url: URL, at date: Date, fileManager: FileManager = .default) throws -> [URL] {
        let folder = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension.isEmpty ? "" : "." + url.pathExtension
        let suffixes = ["", "-wal", "-shm"]
        let existing = suffixes.filter { fileManager.fileExists(atPath: url.path + $0) }
        guard !existing.isEmpty else { return [] }
        // One timestamp for the set; a second move in the same second gets a counter.
        let stamp = timestamp(date)
        var name = "\(base).broken-\(stamp)"
        var number = 2
        while suffixes.contains(where: { fileManager.fileExists(atPath: folder.appending(path: name + ext + $0).path) }) {
            name = "\(base).broken-\(stamp)-\(number)"
            number += 1
        }
        var moved: [(from: URL, to: URL)] = []
        do {
            for suffix in existing {
                let source = URL(fileURLWithPath: url.path + suffix)
                let target = folder.appending(path: name + ext + suffix)
                try fileManager.moveItem(at: source, to: target)
                moved.append((source, target))
            }
        } catch {
            // All or nothing: a database separated from its WAL would lose what the WAL holds.
            for (source, target) in moved.reversed() { try? fileManager.moveItem(at: target, to: source) }
            throw error
        }
        return moved.map(\.to)
    }

    /// `2026-12-17-153012`, in local time: sorts by date and reads in Finder.
    static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter.string(from: date)
    }
}
