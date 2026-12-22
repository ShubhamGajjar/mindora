import Foundation
import Logging

/// Calls another app's MCP tools (M1.7). On macOS: `StdioMCPClient`, which starts the app's MCP binary.
public protocol MCPToolCalling: Sendable {
    /// The tool's text reply. Throws `MCPToolError` for a refusal (`isError`), and
    /// `MCPConnectionClosed` when the server went away.
    func call(_ tool: String, _ arguments: [String: JSONValue]) async throws -> String
}

/// The MCP server's connection ended (its app quit, updated or crashed). The next call starts it
/// again; a batch stops, since the rest would only fail the same way (Q2).
public struct MCPConnectionClosed: Error, Equatable, CustomStringConvertible {
    public var description: String

    public init(_ description: String = "The MCP server closed the connection.") {
        self.description = description
    }
}

/// Brings your Yogurt history into Mindora through Yogurt's own MCP (M1.7): `list_meetings`
/// page by page, then each meeting's `get_meeting`, `get_transcript` (lines) and `get_audio`.
/// Meetings already imported (by Yogurt id) are skipped, so it can run again for new ones.
public struct YogurtImporter: Sendable {
    public static let source = "yogurt"
    public static let job = "importYogurt"
    public static let binary = URL(fileURLWithPath: "/Applications/Yogurt.app/Contents/Resources/bin/yogurt-mcp")

    /// A meeting as `list_meetings` gives it.
    public struct Listing: Sendable, Equatable {
        public var id: String
        public var title: String
        public var start: Date
        public var end: Date?
        public var attendees: [String]
        public var app: String?
    }

    public struct Report: Sendable, Equatable {
        /// Not imported yet, left for the next run.
        public var remaining: Int = 0
        /// The run stopped because Yogurt went away (its MCP closed twice in a row): the next run
        /// should wait a while rather than reopen it at once.
        public var stoppedEarly = false
        public var found: Int
        public var alreadyImported: Int
        public var imported: [String]
        public var failed: [String: String]
    }

    public static let bundleID = "so.yogurt.app"

    let client: any MCPToolCalling
    let service: MeetingService
    /// Runs before the first call: on macOS, opens Yogurt, whose MCP binary needs it running.
    let prepare: @Sendable () async -> Void
    private let log = Logger(label: "import")

    public init(client: any MCPToolCalling, service: MeetingService, prepare: @escaping @Sendable () async -> Void = {}) {
        self.client = client
        self.service = service
        self.prepare = prepare
    }

    /// Every meeting Yogurt lists, newest first, read 100 at a time.
    public func listings() async throws -> [Listing] {
        await prepare()
        var all: [Listing] = []
        var seen = Set<String>()
        var before: String?
        // Until a page brings nothing new: Yogurt may give fewer than asked per page, and the next
        // page starts just after the oldest start seen, so meetings sharing it aren't skipped.
        while true {
            var arguments: [String: JSONValue] = ["limit": .number(100)]
            if let before { arguments["before"] = .string(before) }
            let page = try Self.parseListings(try await client.call("list_meetings", arguments))
            let fresh = page.filter { seen.insert($0.id).inserted }
            guard !fresh.isEmpty, let oldest = page.map(\.start).min() else { break }
            all += fresh
            before = ISO8601DateFormatter.mindora.string(from: oldest.addingTimeInterval(0.001))
        }
        return all
    }

    /// What would come in: Yogurt's meetings not imported yet.
    public func pending() async throws -> (all: [Listing], new: [Listing]) {
        let all = try await listings()
        let done = try await service.store.importedIDs(source: Self.source)
        return (all, all.filter { !done.contains($0.id) })
    }

    /// Imports up to `limit` meetings not imported yet, oldest first; `remaining` says how many are
    /// left. One that fails is reported and the rest go on.
    public func run(limit: Int = .max) async throws -> Report {
        let (all, new) = try await pending()
        let batch = Array(new.reversed().prefix(limit))
        var report = Report(remaining: new.count - batch.count, found: all.count, alreadyImported: all.count - new.count, imported: [], failed: [:])
        var closedInARow = 0
        for (index, listing) in batch.enumerated() {
            do {
                report.imported.append(try await service.importMeeting(try await meeting(listing)))
                closedInARow = 0
            } catch let closed as MCPConnectionClosed {
                // One meeting can make the MCP exit; the client starts it again for the next. Twice
                // in a row means Yogurt itself went away (quit, updating): the rest wait (review fix).
                report.failed[listing.id] = "\(closed)"
                closedInARow += 1
                if closedInARow >= 2 {
                    report.remaining += batch.count - index - 1
                    report.stoppedEarly = true
                    log.error("Yogurt's MCP closed twice; the import continues later", metadata: ["error": "\(closed)"])
                    break
                }
            } catch {
                report.failed[listing.id] = "\(error)"
                log.error("Couldn't import Yogurt meeting \(listing.id)", metadata: ["error": "\(error)"])
            }
        }
        log.notice("Imported \(report.imported.count) Yogurt meetings (\(report.failed.count) failed)")
        return report
    }

    /// One meeting with its notes, summary, lines and audio.
    func meeting(_ listing: Listing) async throws -> ImportedMeeting {
        let arguments: [String: JSONValue] = ["id": .string(listing.id)]
        let details = Self.object(try await client.call("get_meeting", arguments)) ?? [:]
        let lines = Self.parseLines(try await client.call("get_transcript", ["id": .string(listing.id), "format": .string("lines")]))
        // A meeting without audio (imported into Yogurt, or audio not kept) refuses; it comes in without.
        let audio = (try? await client.call("get_audio", arguments)).map(Self.audioFiles) ?? []
        return ImportedMeeting(
            title: listing.title, start: listing.start, end: listing.end, app: listing.app ?? "yogurt", attendees: listing.attendees,
            lines: lines, summary: Self.text(details["summary"]), myNotes: Self.text(details["myNotes"]),
            source: Self.source, sourceID: listing.id, audio: audio)
    }

    // MARK: Reading Yogurt's replies

    static func object(_ text: String) -> [String: JSONValue]? {
        guard case .object(let object)? = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else { return nil }
        return object
    }

    static func text(_ value: JSONValue?) -> String? {
        guard case .string(let text)? = value, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    static func date(_ value: JSONValue?) -> Date? {
        guard let text = text(value) else { return nil }
        return ISO8601DateFormatter.mindora.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    static func parseListings(_ text: String) throws -> [Listing] {
        guard case .array(let items)? = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else {
            throw MCPToolError("Yogurt's list_meetings didn't answer with a list: \(text.prefix(200))")
        }
        return items.compactMap { item -> Listing? in
            guard case .object(let object) = item, let id = Self.text(object["id"]), let start = date(object["start"]) else { return nil }
            var attendees: [String] = []
            if case .array(let people)? = object["attendees"] {
                for person in people {
                    if case .object(let fields) = person, let name = Self.text(fields["name"]) ?? Self.text(fields["email"]) {
                        attendees.append(name)
                    } else if let name = Self.text(person) {
                        attendees.append(name)
                    }
                }
            }
            return Listing(
                id: id, title: Self.text(object["title"]) ?? "Yogurt meeting", start: start, end: date(object["end"]),
                attendees: attendees, app: Self.text(object["app"]))
        }
    }

    /// `get_transcript` with format "lines": `start_ms`, `end_ms`, `speaker`, `is_me`, `text`.
    static func parseLines(_ text: String) -> [TranscriptSegment] {
        guard case .array(let items)? = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else { return [] }
        return items.compactMap { item -> TranscriptSegment? in
            guard case .object(let line) = item, let words = Self.text(line["text"]) else { return nil }
            func seconds(_ key: String) -> Double? {
                if case .number(let ms)? = line[key] { return ms / 1_000 }
                return nil
            }
            let start = seconds("start_ms") ?? 0
            let isMe: Bool = if case .bool(let value)? = line["is_me"] { value } else { false }
            let speaker = Self.text(line["speaker"])
            let named = speaker.flatMap { ["me", "them", "you"].contains($0.lowercased()) ? nil : $0 }
            return TranscriptSegment(
                speaker: isMe ? .me : .them, start: start, end: seconds("end_ms") ?? start + 1, text: words, name: isMe ? nil : named)
        }
    }

    /// Every audio file in `get_audio`'s reply, whatever its shape, with its side: the object's
    /// `track` ("me" or "them") when it has one, else guessed from the file's name.
    static func audioFiles(_ text: String) -> [ImportedAudio] {
        var files: [ImportedAudio] = []
        func isAudio(_ path: String) -> Bool {
            path.hasPrefix("/") && [".m4a", ".ogg", ".wav", ".caf", ".mp3"].contains(where: path.lowercased().hasSuffix)
        }
        func add(_ path: String, track: String?) {
            guard isAudio(path), !files.contains(where: { $0.url.path == path }) else { return }
            let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
            let me = track.map { $0.lowercased() == "me" } ?? !(name.contains("them") || name.contains("system") || name.contains("other"))
            files.append(ImportedAudio(track: me ? .me : .them, url: URL(fileURLWithPath: path)))
        }
        func walk(_ value: JSONValue, track: String?) {
            switch value {
            case .string(let string): add(string, track: track)
            case .array(let items): items.forEach { walk($0, track: track) }
            case .object(let object):
                let own = Self.text(object["track"]) ?? track
                object.keys.sorted().compactMap { object[$0] }.forEach { walk($0, track: own) }
            default: break
            }
        }
        if let json = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) {
            walk(json, track: nil)
        } else {
            text.split(whereSeparator: \.isWhitespace).forEach { add(String($0), track: nil) }
        }
        return files
    }
}

extension ISO8601DateFormatter {
    /// `2026-12-15T10:30:00.000Z`, as Yogurt and the meeting tools write times.
    nonisolated(unsafe) static let mindora: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}
