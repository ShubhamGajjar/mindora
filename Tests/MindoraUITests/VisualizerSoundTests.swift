import Foundation
import MindoraCore
import Synchronization
import Testing

@testable import MindoraUI

/// The hub listens to the playing app only while the bars can show it (N1 fix, 2026-12-20).
@MainActor
struct VisualizerSoundTests {
    /// A player whose track and state the test sets.
    final class Player: MediaControl, Sendable {
        let state = Mutex<NowPlaying?>(nil)
        func current() async -> NowPlaying? { state.withLock { $0 } }
        func send(_ command: MediaCommand, to app: String) async {}
        func play(_ app: String, playing: Bool = true) {
            state.withLock { $0 = NowPlaying(app: app, title: "Track", isPlaying: playing) }
        }
    }

    /// Notes each start and stop.
    final class Meter: PlaybackMeter, @unchecked Sendable {
        var calls: [String] = []
        func start(app: String) -> PlaybackLevels {
            calls.append("start \(app)")
            return PlaybackLevels(clock: { 0 })
        }
        func stop() { calls.append("stop") }
    }

    struct Setup {
        var hub: HubModel
        var shell: ShellModel
        var player: Player
        var meter: Meter
    }

    static func setup(allowed: Bool = true) throws -> Setup {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-visualizer-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let config = ConfigStore.memoryOnly(url: folder.appending(path: "config.json"))
        let store = try Store.inMemory()
        let events = EventBus()
        let service = MeetingService(
            store: store, config: config, events: events, jobs: JobQueue(store: store, events: events),
            meetingsFolder: folder.appending(path: "meetings"),
            makeRecorder: { _, _, _, _, _ in fatalError("never records") },
            summarizer: { _, _, _ in throw ChatClientError.unreachable("no model") })
        let shell = ShellModel(config: config)
        let player = Player()
        let meter = Meter()
        let hub = HubModel(
            meetings: MeetingModel(service: service), shell: shell, media: player, calendar: nil,
            shelfStore: ShelfStore(file: folder.appending(path: "shelf.json")), config: config,
            meter: meter, canListen: { allowed })
        return Setup(hub: hub, shell: shell, player: player, meter: meter)
    }

    /// Whether this Mac lets anything move now (Low Power Mode or Reduce Motion keep it still).
    var moving: Bool { !MotionTierModel.shared.tier.isStill }

    @Test func listensOnlyWhileTheHubIsOpenAndATrackPlays() async throws {
        let s = try Self.setup()
        s.player.play("com.spotify.client")
        await s.hub.refreshNowPlaying()
        #expect(s.meter.calls.isEmpty)  // Closed: nothing shows the bars.
        s.hub.opened()
        #expect(s.meter.calls == (moving ? ["start com.spotify.client"] : []))
        #expect((s.hub.playbackLevels != nil) == moving)
        s.hub.closed()
        #expect(s.meter.calls == (moving ? ["start com.spotify.client", "stop"] : []))
        #expect(s.hub.playbackLevels == nil)
    }

    @Test func aPauseOrAnotherPlayerMovesTheTap() async throws {
        let s = try Self.setup()
        guard moving else { return }
        s.player.play("com.spotify.client")
        await s.hub.refreshNowPlaying()
        s.hub.opened()
        s.player.play("com.apple.Music")
        await s.hub.refreshNowPlaying()
        s.player.play("com.apple.Music", playing: false)
        await s.hub.refreshNowPlaying()
        #expect(s.meter.calls == ["start com.spotify.client", "start com.apple.Music", "stop"])
        #expect(s.hub.playbackLevels == nil)
    }

    @Test func neverWithoutPermissionOrWithTheSwitchOff() async throws {
        let denied = try Self.setup(allowed: false)
        denied.player.play("com.spotify.client")
        await denied.hub.refreshNowPlaying()
        denied.hub.opened()
        #expect(denied.meter.calls.isEmpty)

        let off = try Self.setup()
        off.shell.setVisualizerSound(false)
        off.player.play("com.spotify.client")
        await off.hub.refreshNowPlaying()
        off.hub.opened()
        #expect(off.meter.calls.isEmpty)

        let noBars = try Self.setup()
        noBars.shell.set(.visualizer, on: false)
        noBars.player.play("com.spotify.client")
        await noBars.hub.refreshNowPlaying()
        noBars.hub.opened()
        #expect(noBars.meter.calls.isEmpty)
    }

    @Test func turningTheSwitchOffWhileOpenStopsAtOnce() async throws {
        let s = try Self.setup()
        guard moving else { return }
        s.player.play("com.spotify.client")
        await s.hub.refreshNowPlaying()
        s.hub.opened()
        s.shell.setVisualizerSound(false)
        for _ in 0..<20 where s.meter.calls.count < 2 { await Task.yield() }
        #expect(s.meter.calls == ["start com.spotify.client", "stop"])
        s.shell.setVisualizerSound(true)
        for _ in 0..<20 where s.meter.calls.count < 3 { await Task.yield() }
        #expect(s.meter.calls == ["start com.spotify.client", "stop", "start com.spotify.client"])
    }

    /// A tap that hears only silence (system audio turned off since) stops, and that track isn't
    /// tapped again on the next open; the next track is (review).
    @Test func aTapThatHearsOnlySilenceStops() async throws {
        let s = try Self.setup()
        guard moving else { return }
        s.hub.silenceGrace = .milliseconds(30)
        s.player.play("com.spotify.client")
        await s.hub.refreshNowPlaying()
        s.hub.opened()
        // Waits for the 30 ms grace to pass, however busy the main actor is with other suites
        // (a fixed 150 ms sleep was starved once the suite grew).
        for _ in 0..<150 where s.meter.calls.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(s.meter.calls == ["start com.spotify.client", "stop"])
        #expect(s.hub.playbackLevels == nil)
        s.hub.closed()
        s.hub.opened()
        #expect(s.meter.calls.count == 2)
        s.player.state.withLock { $0 = NowPlaying(app: "com.spotify.client", title: "Next track", isPlaying: true) }
        await s.hub.refreshNowPlaying()
        #expect(s.meter.calls.last == "start com.spotify.client")
    }

    @Test func theBarsAnimateUntilSoundComesThenFollowIt() {
        let sound = PlaybackLevels(clock: { 1 })
        let animated = VisualizerBars.heights(sound, at: 10)
        #expect(animated == VisualizerBars.levels(at: 10))
        sound.push([1, 0, 0.5, 0], at: 0.95, audible: true)
        let heard = VisualizerBars.heights(sound, at: 10)
        #expect(zip(heard, [1, 0.12, 0.56, 0.12]).allSatisfy { abs($0 - $1) < 1e-9 })
        // The sound stopped coming: low bars, not the animation.
        let stopped = PlaybackLevels(clock: { 5 })
        stopped.push([1, 1, 1, 1], at: 1, audible: true)
        #expect(VisualizerBars.heights(stopped, at: 10).allSatisfy { abs($0 - 0.12) < 1e-9 })
    }
}
