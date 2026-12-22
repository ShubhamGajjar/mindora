import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What a streaming reply sends: text as it arrives, then the whole reply with its usage.
public enum ChatStreamEvent: Sendable, Equatable {
    case text(String)
    case done(ChatReply)
}

/// For providers without streaming: the whole reply as one chunk.
func completeAsStream(
    _ provider: any ModelProvider, _ messages: [ChatMessage], model: String, maxTokens: Int
) -> AsyncThrowingStream<ChatStreamEvent, any Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            do {
                let reply = try await provider.complete(messages, model: model, maxTokens: maxTokens)
                continuation.yield(.text(reply.text))
                continuation.yield(.done(reply))
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
    }
}

/// Hides `<think>…</think>` in streamed text, even when a tag is split across chunks,
/// and drops the whitespace before the first visible text.
struct ThinkFilter {
    private var buffer = ""
    private var thinking = false
    private var started = false

    /// The text from `chunk` that's safe to show now.
    mutating func feed(_ chunk: String) -> String {
        buffer += chunk
        var visible = ""
        while true {
            if thinking {
                guard let close = buffer.range(of: "</think>") else {
                    buffer = String(buffer.suffix("</think>".count - 1))
                    break
                }
                buffer.removeSubrange(..<close.upperBound)
                thinking = false
            } else if let open = buffer.range(of: "<think>") {
                visible += buffer[..<open.lowerBound]
                buffer.removeSubrange(..<open.upperBound)
                thinking = true
            } else {
                // Hold back an ending that could be the start of "<think>".
                let held = (1..<"<think>".count).last { buffer.hasSuffix("<think>".prefix($0)) } ?? 0
                visible += buffer.dropLast(held)
                buffer = String(buffer.suffix(held))
                break
            }
        }
        return trimStart(visible)
    }

    /// Whatever was held back, once the stream has ended.
    mutating func finish() -> String {
        defer { buffer = "" }
        return thinking ? "" : trimStart(buffer)
    }

    private mutating func trimStart(_ text: String) -> String {
        guard !started else { return text }
        let trimmed = String(text.drop { $0.isWhitespace })
        started = !trimmed.isEmpty
        return trimmed
    }
}

/// Server-sent events: the payloads of `data:` lines.
enum EventStream {
    #if canImport(Darwin)
    /// Opens a streaming request. A non-2xx status throws with the response body.
    static func open(_ request: URLRequest, session: URLSession) async throws -> URLSession.AsyncBytes {
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            throw ChatClientError.unreachable(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw ChatClientError.badResponse("not HTTP") }
        guard (200..<300).contains(http.statusCode) else {
            var body = Data()
            // At most 64 KB, then stop reading (Q5: the `where` only skipped bytes, so a large or slow
            // error body was read to its end).
            for try await byte in bytes {
                body.append(byte)
                if body.count >= 65_536 { break }
            }
            throw StatusError(status: http.statusCode, body: body, retryAfter: http.value(forHTTPHeaderField: "retry-after").flatMap(Double.init))
        }
        return bytes
    }

    /// The `data:` payloads, ending at `[DONE]` or the end of the stream.
    static func payloads(_ bytes: URLSession.AsyncBytes) -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" { break }
                        continuation.yield(Data(payload.utf8))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: ChatClientError.unreachable(error.localizedDescription))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    #endif

    struct StatusError: Error {
        var status: Int
        var body: Data
        var retryAfter: Double?
    }
}
