import Foundation

/// What the MediaRemote adapter's stream says is playing (N1): one JSON line per change, run as
/// `stream --micros --debounce=200`. Lines are `{"type":"data","diff":<bool>,"payload":{…}}`; a
/// diff is merged into the last full payload, a key set to null is removed, and an empty full
/// payload means nothing is playing.
public struct MediaRemoteState: Sendable, Equatable {
    public private(set) var payload: [String: JSONValue] = [:]

    public init() {}

    /// Applies one line; true when the payload changed. A line that isn't the adapter's data is
    /// ignored.
    @discardableResult
    public mutating func apply(line: Data) -> Bool {
        guard let message = try? JSONDecoder().decode([String: JSONValue].self, from: line),
            case .string("data") = message["type"], case .object(let update) = message["payload"]
        else { return false }
        let before = payload
        if case .bool(true) = message["diff"] {
            for (key, value) in update {
                if value == .null { payload[key] = nil } else { payload[key] = value }
            }
        } else {
            payload = update.filter { $0.value != .null }
        }
        return payload != before
    }

    /// The track, with its position worked out for `now` from the position at the payload's
    /// timestamp and the playback rate. nil when nothing is playing or paused.
    public func nowPlaying(at now: Date = Date()) -> NowPlaying? {
        guard case .string(let app) = payload["bundleIdentifier"], case .string(let title) = payload["title"], !title.isEmpty
        else { return nil }
        let playing = bool("playing") ?? false
        let duration = seconds("durationMicros").flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        var position = seconds("elapsedTimeMicros")
        if playing, let at = seconds("elapsedTimeMicros"), let stamp = seconds("timestampEpochMicros") {
            let rate = number("playbackRate").flatMap { $0 > 0 ? $0 : nil } ?? 1
            position = at + max(0, now.timeIntervalSince1970 - stamp) * rate
        }
        if let duration, let current = position { position = min(duration, max(0, current)) }
        // A browser tab plays through its helper; name the app the user knows.
        let parent = string("parentApplicationBundleIdentifier")
        return NowPlaying(
            app: parent ?? app, title: title, artist: string("artist"), album: string("album"), duration: duration, position: position,
            isPlaying: playing, artwork: string("artworkData").flatMap { Data(base64Encoded: $0) })
    }

    /// The adapter's `send` IDs (MediaRemote's MRCommand).
    public static func commandID(_ command: MediaCommand) -> Int {
        switch command {
        case .playPause: 2
        case .next: 4
        case .previous: 5
        }
    }

    private func string(_ key: String) -> String? {
        if case .string(let value) = payload[key], !value.isEmpty { return value }
        return nil
    }

    private func number(_ key: String) -> Double? {
        if case .number(let value) = payload[key] { return value }
        return nil
    }

    private func bool(_ key: String) -> Bool? {
        switch payload[key] {
        case .bool(let value): value
        case .number(let value): value != 0
        default: nil
        }
    }

    /// A microsecond key in seconds.
    private func seconds(_ key: String) -> Double? { number(key).map { $0 / 1_000_000 } }
}
