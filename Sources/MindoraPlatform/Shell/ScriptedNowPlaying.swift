import AppKit
import Foundation
import MindoraCore
import Synchronization

/// Now playing from Spotify and Music through their public AppleScript interfaces (M1.8). Only
/// players that are already running are asked, so this never launches one. macOS asks once per
/// player for Automation permission. Playback in browsers isn't covered.
public final class ScriptedNowPlaying: MediaControl, @unchecked Sendable {
    // @unchecked: `compiled` is touched only on `queue`, `artworkCache` only under its lock.

    /// NSAppleScript isn't thread-safe: every script runs on this queue.
    private let queue = DispatchQueue(label: "dev.mindora.nowplaying")
    /// Scripts compiled once (Q1), keyed by source; a handful of fixed sources, so it stays small.
    private var compiled: [String: NSAppleScript] = [:]
    private let artworkCache = Mutex<(key: String, data: Data?)?>(nil)

    public static let players = ["com.spotify.client", "com.apple.Music"]

    public init() {}

    public func playerRunning() async -> Bool {
        Self.players.contains { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
    }

    public func playerChanges() -> AsyncStream<Void>? {
        RunningApps.launchesAndQuits()
    }

    public func current() async -> NowPlaying? {
        let running = Self.players.filter { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
        var paused: NowPlaying?
        for app in running {
            guard let state = await read(app) else { continue }
            if state.isPlaying { return state }
            paused = paused ?? state
        }
        return paused
    }

    public func send(_ command: MediaCommand, to app: String) async {
        guard Self.players.contains(app), !NSRunningApplication.runningApplications(withBundleIdentifier: app).isEmpty else { return }
        let verb = switch command {
        case .playPause: "playpause"
        case .next: "next track"
        case .previous: "previous track"
        }
        _ = await run("tell application id \"\(app)\" to \(verb)")
    }

    /// Spotify and Music both take a player position in seconds.
    public func seek(to seconds: Double, in app: String) async {
        guard Self.players.contains(app), !NSRunningApplication.runningApplications(withBundleIdentifier: app).isEmpty, seconds.isFinite else { return }
        _ = await run("tell application id \"\(app)\" to set player position to \(max(0, seconds))")
    }

    private func read(_ app: String) async -> NowPlaying? {
        let script = app == "com.spotify.client"
            ? """
            tell application id "com.spotify.client"
                set s to player state as string
                if s is "stopped" then return {}
                set t to current track
                return {name of t, artist of t, album of t, (duration of t) / 1000, player position, s, artwork url of t}
            end tell
            """
            : """
            tell application id "com.apple.Music"
                set s to player state as string
                if s is "stopped" then return {}
                set t to current track
                return {name of t, artist of t, album of t, duration of t, player position, s, ""}
            end tell
            """
        guard let list = await run(script), list.numberOfItems >= 6 else { return nil }
        func text(_ index: Int) -> String? {
            let value = list.atIndex(index)?.stringValue?.trimmingCharacters(in: .whitespaces)
            return value?.isEmpty == false ? value : nil
        }
        func number(_ index: Int) -> Double? {
            guard let item = list.atIndex(index) else { return nil }
            let value = item.doubleValue
            return value.isFinite && value > 0 ? value : Double(item.stringValue ?? "")
        }
        guard let title = text(1) else { return nil }
        var playing = NowPlaying(
            app: app, title: title, artist: text(2), album: text(3), duration: number(4), position: number(5),
            isPlaying: text(6) == "playing", artworkURL: text(7).flatMap(URL.init(string:)))
        if app == "com.apple.Music" { playing.artwork = await musicArtwork(key: "\(title)|\(playing.artist ?? "")") }
        return playing
    }

    /// Music's cover for the current track, read once per track.
    private func musicArtwork(key: String) async -> Data? {
        if let cache = artworkCache.withLock({ $0 }), cache.key == key { return cache.data }
        let data = await run("tell application id \"com.apple.Music\" to get raw data of artwork 1 of current track")?.data
        let image = data.flatMap { $0.isEmpty ? nil : $0 }
        artworkCache.withLock { $0 = (key, image) }
        return image
    }

    private func run(_ source: String) async -> NSAppleEventDescriptor? {
        await withCheckedContinuation { continuation in
            queue.async {
                var error: NSDictionary?
                var result = self.script(source)?.executeAndReturnError(&error)
                if error != nil, self.compiled[source] != nil {
                    // A compiled script keeps its connection to the player; after a relaunch it fails
                    // ("Connection is invalid"), so compile it again and retry once (review fix).
                    self.compiled[source] = nil
                    error = nil
                    result = self.script(source)?.executeAndReturnError(&error)
                }
                continuation.resume(returning: error == nil ? result : nil)
            }
        }
    }

    /// The compiled script for `source`, compiling it the first time. Only on `queue`.
    private func script(_ source: String) -> NSAppleScript? {
        if let script = compiled[source] { return script }
        guard let script = NSAppleScript(source: source) else { return nil }
        var error: NSDictionary?
        guard script.compileAndReturnError(&error) else { return script }  // Run uncompiled: it reports its own error.
        compiled[source] = script
        return script
    }
}
