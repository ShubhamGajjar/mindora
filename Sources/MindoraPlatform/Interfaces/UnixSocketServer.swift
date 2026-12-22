import Foundation
import MindoraCore
import Logging
import Network

/// Serves newline-delimited requests on a Unix domain socket (PLAN.md §4.4:
/// `run/mindora.sock`). The socket lives in a folder only the user can open
/// (0700) and is itself 0600, so no other user can connect.
public final class UnixSocketServer: @unchecked Sendable {
    public let path: URL
    /// Answers one request line, sending any lines that come before its reply through `send`.
    public typealias Handler = @Sendable (_ line: Data, _ send: @escaping @Sendable (Data) async -> Void) async -> Data?
    private let handler: Handler
    private let queue = DispatchQueue(label: "dev.mindora.socket")
    private var listener: NWListener?
    private let log = Logger(label: "socket")

    /// `handler` answers one request line; nil means no reply.
    public init(path: URL, handler: @escaping @Sendable (Data) async -> Data?) {
        self.path = path
        self.handler = { line, _ in await handler(line) }
    }

    /// A handler that can send lines (notifications) before its reply.
    public init(path: URL, streamingHandler: @escaping Handler) {
        self.path = path
        self.handler = streamingHandler
    }

    /// The standard location: `~/Library/Application Support/Mindora/run/mindora.sock`.
    public static let defaultPath = URL.applicationSupportDirectory.appending(path: "Mindora/run/mindora.sock")

    public func start() throws {
        let manager = FileManager.default
        let folder = path.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try? manager.removeItem(at: path)  // A socket left behind by a crash.

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .unix(path: path.path)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.serve(connection)
        }
        let path = path
        listener.stateUpdateHandler = { [log] state in
            switch state {
            case .ready:
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
                log.notice("Local API listening at \(path.path)")
            case .failed(let error):
                log.error("Local API socket failed: \(error)")
            default:
                break
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        try? FileManager.default.removeItem(at: path)
    }

    /// Each connection answers its lines one at a time, in order, and closes only
    /// after the last reply has gone out, even when the client half-closes early.
    private func serve(_ connection: NWConnection) {
        let (lines, continuation) = AsyncStream.makeStream(of: Data.self)
        let handler = handler
        let work = WorkSlot()
        // A failed send means the client is gone (it pressed Esc, say): stop the request's
        // work, such as a model still generating. A client half-closing after its request is normal.
        @Sendable func send(_ data: Data) async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                connection.send(content: data + Data("\n".utf8), completion: .contentProcessed { error in
                    if error != nil { work.cancel() }
                    done.resume()
                })
            }
        }
        work.set(Task {
            await withTaskGroup(of: Void.self) { group in
                for await line in lines {
                    guard !Task.isCancelled else { break }
                    if Self.runsAlongside(line) {
                        // An MCP tool call can take minutes (ask, an import); the client's other
                        // requests, such as ping or another tool, don't wait behind it.
                        group.addTask {
                            if let reply = await handler(line, send) { await send(reply) }
                        }
                    } else if let reply = await handler(line, send) {
                        await send(reply)
                    }
                }
                await group.waitForAll()
            }
            connection.cancel()
        })
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: work.cancel()
            default: break
            }
        }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data(), lines: continuation)
    }

    private struct Envelope: Decodable {
        var method: String?
        var id: JSONValue?
    }

    /// MCP `tools/call` requests (with an id) run alongside the connection's other lines; everything
    /// else, notifications included, keeps its order.
    static func runsAlongside(_ line: Data) -> Bool {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: line) else { return false }
        // An agent run waits for approvals that may come on the same connection (M4.1).
        // ACP's prompt waits for permission answers on the same connection too (M4.6b).
        return ["tools/call", "agent.run", "session/prompt"].contains(envelope.method) && envelope.id != nil && envelope.id != .null
    }

    /// The longest request line taken (Q5): without a limit, a client that never sends a line break
    /// grew the buffer until Mindora ran out of memory. Transcripts sent to `create_meeting` are at
    /// most 5 MB.
    static let maxLine = 32 << 20

    private func receive(on connection: NWConnection, buffer: Data, lines: AsyncStream<Data>.Continuation) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, log] data, _, isComplete, error in
            var buffer = buffer
            if let data {
                buffer.append(data)
            }
            if buffer.count > Self.maxLine, !buffer.contains(UInt8(ascii: "\n")) {
                log.error("A local API request was over \(Self.maxLine >> 20) MB; its connection was closed")
                lines.finish()
                return
            }
            while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = buffer[buffer.startIndex..<newline]
                buffer = Data(buffer[buffer.index(after: newline)...])
                if !line.isEmpty {
                    lines.yield(Data(line))
                }
            }
            if isComplete || error != nil || self == nil {
                lines.finish()
            } else {
                self?.receive(on: connection, buffer: buffer, lines: lines)
            }
        }
    }
}

/// Holds a connection's work so a dead connection can cancel it.
private final class WorkSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelled = false

    func set(_ task: Task<Void, Never>) {
        lock.lock()
        self.task = task
        let cancelNow = cancelled
        lock.unlock()
        if cancelNow { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = task
        lock.unlock()
        task?.cancel()
    }
}
