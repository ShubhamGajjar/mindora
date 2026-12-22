import Foundation
import MindoraCore
import Network

/// The model gateway's HTTP listener (M4.6c): 127.0.0.1 only, one request per connection, JSON or
/// server-sent events back. Requests go to `Gateway`.
public final class GatewayServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.mindora.gateway")
    private var listener: NWListener?
    private var port: Int?
    private var failure: String?

    /// Why the gateway isn't listening (its port taken, say); nil while it is or it's off.
    public var problem: String? { queue.sync { failure } }
    private let handle: @Sendable (GatewayRequest) async -> GatewayResponse

    /// The largest request body taken.
    static let maxBody = 16 << 20

    public init(handle: @escaping @Sendable (GatewayRequest) async -> GatewayResponse) {
        self.handle = handle
    }

    /// Listens on `port` (nil: stops).
    public func listen(on port: Int?) {
        queue.sync {
            guard port != self.port else { return }
            listener?.cancel()
            listener = nil
            self.port = port
            failure = nil
            guard let port, let number = NWEndpoint.Port(rawValue: UInt16(port)) else { return }
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: number)
            parameters.allowLocalEndpointReuse = true
            guard let listener = try? NWListener(using: parameters) else {
                failure = "port \(port) can't be used"
                self.port = nil
                return
            }
            // A port taken by another program: said, and tried again on the next change (review fix).
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, case .failed(let error) = state else { return }
                self.failure = "port \(port) can't be used: \(error.localizedDescription)"
                self.port = nil
                self.listener = nil
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
            self.listener = listener
        }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, buffer: Data())
    }

    /// Reads until the headers and a body of `Content-Length` bytes are in.
    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer), request.method == "BAD" {
                Self.write(connection, status: 400, headers: ["Content-Type": "text/plain"], body: Data("bad request".utf8), close: true)
            } else if let request = Self.parse(buffer) {
                Task { await self.answer(request, on: connection) }
            } else if buffer.count > Self.maxBody + 65_536 || complete || error != nil {
                Self.write(connection, status: 400, headers: ["Content-Type": "text/plain"], body: Data("bad request".utf8), close: true)
            } else {
                self.read(connection, buffer: buffer)
            }
        }
    }

    /// A whole request from `data`, or nil while more is to come.
    static func parse(_ data: Data) -> GatewayRequest? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let parts = (head.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        // A length that isn't a number from 0 up is refused (review fix: -1 crashed the app).
        guard let length = Int(headers["content-length"] ?? "0"), length >= 0 else {
            return GatewayRequest(method: "BAD", path: "/", headers: [:], body: Data())
        }
        let clamped = min(length, maxBody)
        let body = data[end.upperBound...]
        guard body.count >= clamped else { return nil }
        return GatewayRequest(method: String(parts[0]), path: String(parts[1]), headers: headers, body: Data(body.prefix(clamped)))
    }

    private func answer(_ request: GatewayRequest, on connection: NWConnection) async {
        switch await handle(request) {
        case .json(let status, let body):
            let data = (try? JSONEncoder().encode(body)) ?? Data("{}".utf8)
            Self.write(connection, status: status, headers: ["Content-Type": "application/json"], body: data, close: true)
        case .events(let stream):
            Self.write(connection, status: 200, headers: ["Content-Type": "text/event-stream", "Cache-Control": "no-cache"], body: nil, close: false)
            do {
                // A client that hung up stops the answer (review fix: the model kept writing).
                for try await payload in stream {
                    guard await Self.send(connection, Data("data: \(payload)\n\n".utf8)) else { break }
                }
            } catch {
                let failure = JSONValue.object(["error": .object(["message": .string("\(error)"), "type": .string("server_error")])])
                await Self.send(connection, Data("data: \(failure.compactJSON)\n\n".utf8))
            }
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    static func write(_ connection: NWConnection, status: Int, headers: [String: String], body: Data?, close: Bool) {
        var head = "HTTP/1.1 \(status) \(reason(status))\r\nConnection: close\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        if let body { head += "Content-Length: \(body.count)\r\n" }
        head += "\r\n"
        var data = Data(head.utf8)
        if let body { data.append(body) }
        connection.send(content: data, completion: .contentProcessed { _ in if close { connection.cancel() } })
    }

    /// False when the client is gone.
    @discardableResult
    static func send(_ connection: NWConnection, _ data: Data) async -> Bool {
        await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            connection.send(content: data, completion: .contentProcessed { error in done.resume(returning: error == nil) })
        }
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 404: "Not Found"
        default: "Error"
        }
    }
}
