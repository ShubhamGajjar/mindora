import Darwin
import Foundation
import MindoraCore

/// Runs a command-line tool for the agent's tools (M4.2):
/// - in a process group of its own, so the time limit, Stop and the end of the run reach everything
///   it started, background jobs included (review fix: `sleep 600 &` kept the pipes open forever);
/// - output and errors read together, so a full error pipe can't block it;
/// - only the first `maxBytes` kept;
/// - no other descriptor of Mindora's inherited.
enum ProcessRunner {
    struct Outcome: Sendable {
        var output: String
        var errors: String
        var status: Int32
        var timedOut: Bool
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    static func run(
        _ tool: String, _ arguments: [String], folder: URL? = nil, environment: [String: String]? = nil, timeout: TimeInterval,
        maxBytes: Int = 1 << 20
    ) async throws -> Outcome {
        let child = try Child(tool: tool, arguments: arguments, folder: folder, environment: environment)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: child.finish(timeout: timeout, maxBytes: maxBytes))
                }
            }
        } onCancel: {
            // Stopped: the whole group goes (review fix: a stopped run left its command running).
            child.stop()
        }
    }

    /// `run`, throwing when the tool fails or takes too long; its output when it succeeds.
    static func output(_ tool: String, _ arguments: [String], timeout: TimeInterval, maxBytes: Int = 1 << 20) async throws -> String {
        let outcome = try await run(tool, arguments, timeout: timeout, maxBytes: maxBytes)
        let name = URL(filePath: tool).lastPathComponent
        if outcome.timedOut { throw AgentToolError("\(name) took too long, or was stopped") }
        guard outcome.status == 0 else {
            let problem = outcome.errors.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AgentToolError("\(name) failed: \(problem.isEmpty ? "exit status \(outcome.status)" : String(problem.prefix(2_000)))")
        }
        return outcome.output
    }

    /// One spawned process and its pipes.
    final class Child: @unchecked Sendable {
        let pid: pid_t
        private let out: Int32
        private let err: Int32
        private let stopped = Flag()

        init(tool: String, arguments: [String], folder: URL?, environment: [String: String]?) throws {
            var outPipe: [Int32] = [0, 0]
            var errPipe: [Int32] = [0, 0]
            guard pipe(&outPipe) == 0, pipe(&errPipe) == 0 else { throw Failure(description: "no pipe for \(tool)") }
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
            posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
            if let folder { posix_spawn_file_actions_addchdir_np(&actions, folder.path) }
            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            // Its own group (to stop everything it starts), and nothing of Mindora's but 0–2.
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
            posix_spawnattr_setpgroup(&attributes, 0)
            let argv = ([tool] + arguments).map { strdup($0) } + [nil]
            let envp = (environment ?? ProcessInfo.processInfo.environment).map { strdup("\($0.key)=\($0.value)") } + [nil]
            defer {
                argv.forEach { free($0) }
                envp.forEach { free($0) }
            }
            var pid: pid_t = 0
            let status = posix_spawn(&pid, tool, &actions, &attributes, argv, envp)
            close(outPipe[1])
            close(errPipe[1])
            guard status == 0 else {
                close(outPipe[0])
                close(errPipe[0])
                throw Failure(description: "\(URL(filePath: tool).lastPathComponent) couldn't start (\(String(cString: strerror(status))))")
            }
            self.pid = pid
            out = outPipe[0]
            err = errPipe[0]
        }

        /// Ends the group: politely, then for sure.
        func stop() {
            stopped.set()
            kill(-pid, SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [pid] in kill(-pid, SIGKILL) }
        }

        /// Reads both pipes and waits for the process, within `timeout`. Once it exits, anything it
        /// left running in its group is ended, and reading stops a second later at most.
        func finish(timeout: TimeInterval, maxBytes: Int) -> Outcome {
            let timer = DispatchWorkItem { [self] in stop() }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
            let output = Reader(fd: out, limit: maxBytes)
            let errors = Reader(fd: err, limit: 16_000)
            let reading = DispatchGroup()
            for reader in [output, errors] {
                reading.enter()
                DispatchQueue.global(qos: .utility).async {
                    reader.read()
                    reading.leave()
                }
            }
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1, errno == EINTR {}
            timer.cancel()
            // Background jobs it left behind would hold the pipes open.
            kill(-pid, SIGKILL)
            if reading.wait(timeout: .now() + 1) == .timedOut {
                output.abandon()
                errors.abandon()
                _ = reading.wait(timeout: .now() + 1)
            }
            close(out)
            close(err)
            let exit: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
            return Outcome(
                output: String(decoding: output.data, as: UTF8.self), errors: String(decoding: errors.data, as: UTF8.self), status: exit,
                timedOut: stopped.value)
        }
    }

    /// Reads one pipe to its end (or until abandoned), keeping the first `limit` bytes.
    final class Reader: @unchecked Sendable {
        private let fd: Int32
        private let limit: Int
        private let lock = NSLock()
        private var buffer = Data()
        private let gaveUp = Flag()

        init(fd: Int32, limit: Int) {
            self.fd = fd
            self.limit = limit
        }

        var data: Data { lock.withLock { buffer } }

        func abandon() { gaveUp.set() }

        func read() {
            var chunk = [UInt8](repeating: 0, count: 65_536)
            while !gaveUp.value {
                // Waits a quarter second at a time, so an abandoned read ends.
                var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&poller, 1, 250)
                if ready == 0 { continue }
                if ready < 0 { if errno == EINTR { continue } else { return } }
                let count = Darwin.read(fd, &chunk, chunk.count)
                if count <= 0 { return }
                lock.withLock {
                    if buffer.count < limit { buffer.append(contentsOf: chunk[0..<min(count, limit - buffer.count)]) }
                }
            }
        }
    }
}

/// A write to a program that exited gives EPIPE, never the signal that ends the process. The app
/// sets this at launch; the agent's clients make sure of it wherever they run (tests too).
enum BrokenPipes {
    static let ignored: Void = { signal(SIGPIPE, SIG_IGN) }()
}

/// Set once, read after.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false

    func set() { lock.withLock { raised = true } }
    var value: Bool { lock.withLock { raised } }
}
