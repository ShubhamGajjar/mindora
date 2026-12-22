import Darwin
import Foundation

/// One copy of Mindora at a time (R3): an exclusive, non-blocking `flock` on
/// `run/mindora.lock`, held for the life of the process.
///
/// A second copy (Debug and Release share the bundle ID and the data folder) would rebind the
/// socket, requeue the first copy's running jobs and finalize its live recording, so it must quit
/// before it starts any service. The kernel drops the lock when the holder exits, however it exits.
public final class InstanceLock: Sendable {
    /// `~/Library/Application Support/Mindora/run/mindora.lock`, beside the socket.
    public static let defaultPath = URL.applicationSupportDirectory.appending(path: "Mindora/run/mindora.lock")

    public enum Outcome: Sendable {
        /// This process holds the lock; keep the value alive for as long as the process runs.
        case acquired(InstanceLock)
        /// Another process holds it; its pid, when the file says.
        case heldBy(pid_t?)
    }

    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        close(descriptor)  // Releases the lock.
    }

    /// Takes the lock at `url`, creating its folder (0700) and file (0600) if needed. Throws only
    /// when the file can't be opened at all.
    public static func acquire(at url: URL = defaultPath) throws -> Outcome {
        let folder = url.deletingLastPathComponent()
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        // O_CLOEXEC: a child process must never inherit the lock and keep it after Mindora quits.
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let holder = readPID(descriptor)
            close(descriptor)
            return .heldBy(holder)
        }
        // The holder's pid, so a second copy can bring this one forward.
        let pid = Array("\(getpid())\n".utf8)
        _ = ftruncate(descriptor, 0)
        _ = pid.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, 0) }
        return .acquired(InstanceLock(descriptor: descriptor))
    }

    /// The pid written by the holder, if the file has one.
    private static func readPID(_ descriptor: Int32) -> pid_t? {
        var bytes = [UInt8](repeating: 0, count: 32)
        let count = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, 0) }
        guard count > 0 else { return nil }
        let text = String(decoding: bytes.prefix(count), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return pid_t(text).flatMap { $0 > 0 ? $0 : nil }
    }
}
