import Foundation

/// What's playing, for the notch (M1.8).
public struct NowPlaying: Sendable, Equatable {
    /// The player's bundle ID: "com.spotify.client", "com.apple.Music".
    public var app: String
    public var title: String
    public var artist: String?
    public var album: String?
    /// Seconds.
    public var duration: Double?
    public var position: Double?
    public var isPlaying: Bool
    /// The cover, as an image file's bytes, or where to fetch it.
    public var artwork: Data?
    public var artworkURL: URL?
    /// The player's name as the system shows it ("Dia", "Safari"), when the platform knows it (N1).
    public var appTitle: String?

    public init(
        app: String, title: String, artist: String? = nil, album: String? = nil, duration: Double? = nil, position: Double? = nil,
        isPlaying: Bool, artwork: Data? = nil, artworkURL: URL? = nil
    ) {
        self.app = app
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.position = position
        self.isPlaying = isPlaying
        self.artwork = artwork
        self.artworkURL = artworkURL
    }

    /// "Spotify", "Music", "Dia".
    public var appName: String {
        if let appTitle { return appTitle }
        return switch app {
        case "com.spotify.client": "Spotify"
        case "com.apple.Music": "Music"
        default: app
        }
    }

    /// 0…1 through the track, when known.
    public var progress: Double? {
        guard let duration, duration > 0, let position else { return nil }
        return min(1, max(0, position / duration))
    }
}

public enum MediaCommand: String, Sendable, CaseIterable {
    case playPause, next, previous
}

/// Reads and controls the music player. On macOS: Spotify and Music through AppleScript.
public protocol MediaControl: Sendable {
    /// What's playing or paused now; nil when no supported player has a track.
    func current() async -> NowPlaying?
    func send(_ command: MediaCommand, to app: String) async
    /// Moves the playing track to `seconds` (the hub's seek bar, N1); a source that can't, ignores it.
    func seek(to seconds: Double, in app: String) async
    /// Whether a supported player is running at all. Cheap: no player is asked anything.
    func playerRunning() async -> Bool
    /// One element per app launch or quit, so polling can wait while no player runs (Q1); nil
    /// when the source can't tell, and the caller keeps polling.
    func playerChanges() -> AsyncStream<Void>?
}

extension MediaControl {
    public func seek(to seconds: Double, in app: String) async {}
    public func playerRunning() async -> Bool { true }
    public func playerChanges() -> AsyncStream<Void>? { nil }
}
