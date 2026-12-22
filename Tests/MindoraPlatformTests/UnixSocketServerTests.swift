import Darwin
import Foundation
import MindoraCore
import Testing
@testable import MindoraPlatform

@Suite struct UnixSocketServerTests {
    /// Sends one line over a plain Unix socket, as the terminal UI will, and reads one line back.
    func roundTrip(_ line: String, to path: String) throws -> String {
        for _ in 0..<50 {  // The listener starts asynchronously.
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            defer { close(fd) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            withUnsafeMutableBytes(of: &address.sun_path) { raw in
                raw.copyBytes(from: bytes)
                raw[bytes.count] = 0
            }
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connected == 0 else {
                usleep(20_000)
                continue
            }
            let request = Array((line + "\n").utf8)
            _ = request.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            shutdown(fd, SHUT_WR)  // Half-close, as `nc` does: the reply must still arrive.
            var reply = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while !reply.contains(UInt8(ascii: "\n")) {
                let count = read(fd, &buffer, buffer.count)
                guard count > 0 else { break }
                reply.append(contentsOf: buffer[0..<count])
            }
            return String(decoding: reply, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        throw POSIXError(.ECONNREFUSED)
    }

    @Test func answersAJSONRPCRequestOverTheSocket() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "m-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: folder) }
        let router = JSONRPCRouter()
        await router.register("ping") { "pong" }
        let server = UnixSocketServer(path: folder.appending(path: "mindora.sock")) { await router.handle(line: $0) }
        try server.start()
        defer { server.stop() }

        let reply = try roundTrip(#"{"jsonrpc":"2.0","id":7,"method":"ping"}"#, to: server.path.path)
        #expect(reply == #"{"id":7,"jsonrpc":"2.0","result":"pong"}"#)

        let folderMode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
        #expect(folderMode == 0o700)
    }
}
