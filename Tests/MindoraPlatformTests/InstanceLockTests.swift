import Darwin
import Foundation
import Testing
@testable import MindoraPlatform

/// R3: one copy of Mindora at a time. `flock` locks belong to an open file, so a second open in
/// this process conflicts just as a second copy's would.
@Suite struct InstanceLockTests {
    let base = FileManager.default.temporaryDirectory.appending(path: "mindora-lock-\(UUID().uuidString)", directoryHint: .isDirectory)
    var url: URL { base.appending(path: "run/mindora.lock") }

    @Test func aSecondCopyFindsTheHolder() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        guard case .acquired(let first) = try InstanceLock.acquire(at: url) else {
            Issue.record("The first copy didn't get the lock")
            return
        }
        try withExtendedLifetime(first) {
            guard case .heldBy(let pid) = try InstanceLock.acquire(at: url) else {
                Issue.record("Two copies got the lock")
                return
            }
            #expect(pid == getpid())  // The holder wrote its pid, so the second copy can bring it forward.
        }
        let folder = url.deletingLastPathComponent().path
        #expect((try FileManager.default.attributesOfItem(atPath: folder)[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect((try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func theLockFreesWhenTheHolderGoes() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        var first: InstanceLock?
        if case .acquired(let lock) = try InstanceLock.acquire(at: url) { first = lock }
        #expect(first != nil)
        first = nil  // The process ending does the same: the descriptor closes.
        guard case .acquired = try InstanceLock.acquire(at: url) else {
            Issue.record("The lock stayed held")
            return
        }
    }
}
