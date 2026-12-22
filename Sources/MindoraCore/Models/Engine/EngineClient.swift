import Foundation

/// Typed calls to the model engine over any `EngineTransport`.
public struct EngineClient: Sendable {
    public var transport: any EngineTransport
    /// How long to wait for each reply. The first call also covers launching the helper.
    public var timeout: Duration

    public init(transport: any EngineTransport, timeout: Duration = .seconds(10)) {
        self.transport = transport
        self.timeout = timeout
    }

    /// The engine's identity. Throws `EngineClientError.protocolMismatch` if the
    /// helper speaks another protocol version, such as one left over from an older build.
    public func info() async throws -> EngineInfo {
        let reply = try await transport.send(.info, timeout: timeout)
        switch reply {
        case .info(let info) where info.protocolVersion == EngineProtocol.version:
            return info
        case .info(let info):
            throw EngineClientError.protocolMismatch(expected: EngineProtocol.version, actual: info.protocolVersion)
        case .failure(let failure):
            throw EngineClientError.engine(failure)
        default:
            throw EngineClientError.unexpectedReply(String(describing: reply))
        }
    }

    /// One round trip, timed on this side.
    public func ping() async throws -> EnginePing {
        let nonce = UInt64.random(in: .min ... .max)
        let clock = ContinuousClock()
        let start = clock.now
        let reply = try await transport.send(.ping(nonce: nonce), timeout: timeout)
        let roundTrip = start.duration(to: clock.now)
        switch reply {
        case .pong(let echoed, let pid) where echoed == nonce:
            return EnginePing(pid: pid, roundTrip: roundTrip)
        case .failure(let failure):
            throw EngineClientError.engine(failure)
        default:
            throw EngineClientError.unexpectedReply(String(describing: reply))
        }
    }

    /// Asks the helper to exit (debug builds only). The next call relaunches it.
    public func terminate() async throws {
        let reply: EngineReply
        do {
            reply = try await transport.send(.terminate, timeout: timeout)
        } catch EngineClientError.interrupted {
            return  // The helper exited before its reply got out; it stopped either way.
        }
        switch reply {
        case .terminating:
            return
        case .failure(let failure):
            throw EngineClientError.engine(failure)
        default:
            throw EngineClientError.unexpectedReply(String(describing: reply))
        }
    }

    /// Identity plus one timed round trip, for status displays.
    public func snapshot() async throws -> EngineSnapshot {
        let info = try await info()
        let ping = try await ping()
        return EngineSnapshot(info: info, roundTrip: ping.roundTrip)
    }
}

/// The result of one ping.
public struct EnginePing: Sendable, Equatable {
    public var pid: Int32
    public var roundTrip: Duration

    public init(pid: Int32, roundTrip: Duration) {
        self.pid = pid
        self.roundTrip = roundTrip
    }
}

/// What a status display shows about the engine.
public struct EngineSnapshot: Sendable, Equatable {
    public var info: EngineInfo
    public var roundTrip: Duration

    public init(info: EngineInfo, roundTrip: Duration) {
        self.info = info
        self.roundTrip = roundTrip
    }
}

/// Why a call to the engine failed.
public enum EngineClientError: Error, Equatable, Sendable {
    /// The helper exited or crashed before replying. The next call relaunches it.
    case interrupted(String)
    /// The helper can't be reached at all: missing from the app bundle, or the app runs outside it.
    case unavailable(String)
    /// No reply within the timeout; the helper may be stuck.
    case timedOut(Duration)
    case protocolMismatch(expected: Int, actual: Int)
    case unexpectedReply(String)
    /// The engine answered with an error.
    case engine(EngineFailure)
}

extension EngineClientError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .interrupted(let reason):
            "The engine stopped before replying (\(reason))."
        case .unavailable(let reason):
            "The engine can't be reached (\(reason))."
        case .timedOut(let timeout):
            "The engine didn't reply within \(timeout)."
        case .protocolMismatch(let expected, let actual):
            "The engine speaks protocol \(actual) but this app needs \(expected); quit Mindora and rebuild it."
        case .unexpectedReply(let reply):
            "The engine sent an unexpected reply: \(reply)."
        case .engine(let failure):
            "The engine refused: \(failure.message)."
        }
    }
}

/// Stands in when there can be no engine, such as when the app runs outside its
/// bundle. Every call fails with `EngineClientError.unavailable`.
public struct UnavailableEngineTransport: EngineTransport {
    public var reason: String

    public init(reason: String) {
        self.reason = reason
    }

    public func send(_ request: EngineRequest, timeout: Duration) async throws -> EngineReply {
        throw EngineClientError.unavailable(reason)
    }
}

extension Duration {
    /// Milliseconds with two decimals, for latency readouts: "0.42 ms".
    public var millisecondsText: String {
        let milliseconds = Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1e15
        return String(format: "%.2f ms", milliseconds)
    }
}
