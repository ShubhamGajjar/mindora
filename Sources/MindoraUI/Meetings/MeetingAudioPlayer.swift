import AVFoundation
import Foundation
import Observation
import SwiftUI

/// Plays a meeting's mixed recording: play and pause, seek, speed, and jumps from the transcript.
@Observable
final class MeetingAudioPlayer {
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    var rate: Float = 1 {
        didSet { if isPlaying { player?.rate = rate } }
    }
    /// The speeds the menu offers.
    static let rates: [Float] = [0.75, 1, 1.25, 1.5, 2]

    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: (any NSObjectProtocol)?
    @ObservationIgnored private(set) var url: URL?
    /// The last recording loaded and its fallback length, kept through `unload`: Play loads it again
    /// if the view dropped the player while the meeting stayed open (it then did nothing at all).
    @ObservationIgnored private var source: (url: URL, duration: TimeInterval)?

    /// Points the player at a recording; does nothing if it's the same one.
    func load(_ url: URL, fallbackDuration: TimeInterval) {
        guard url != self.url else { return }
        unload()
        self.url = url
        source = (url, fallbackDuration)
        // A CAF named .m4a (recordings from before the fix, until they're repaired): told what it is,
        // or AVFoundation goes by the name and can't open it.
        let asset = Self.isCAF(url) ? AVURLAsset(url: url, options: [AVURLAssetOverrideMIMETypeKey: "audio/x-caf"]) : AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        self.player = player
        duration = fallbackDuration
        Task { [weak self] in
            guard let seconds = try? await item.asset.load(.duration).seconds, seconds.isFinite, seconds > 0 else { return }
            self?.duration = seconds
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) {
            [weak self] time in
            MainActor.assumeIsolated { self?.currentTime = time.seconds.isFinite ? time.seconds : 0 }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isPlaying = false
                self?.player?.seek(to: .zero)
                self?.currentTime = 0
            }
        }
    }

    static func isCAF(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4)) == Data("caff".utf8)
    }

    func togglePlay() {
        isPlaying ? pause() : play()
    }

    private func ensureLoaded() {
        if player == nil, let source { load(source.url, fallbackDuration: source.duration) }
    }

    func play() {
        ensureLoaded()
        guard let player else { return }
        player.playImmediately(atRate: rate)
        isPlaying = true
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    /// Jumps to a moment, keeping whether it plays.
    func seek(to seconds: TimeInterval) {
        ensureLoaded()
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        currentTime = clamped
        player?.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// Plays from a moment (a transcript line's start).
    func play(from seconds: TimeInterval) {
        seek(to: seconds)
        play()
    }

    func skip(_ seconds: TimeInterval) {
        seek(to: currentTime + seconds)
    }

    func unload() {
        player?.pause()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        timeObserver = nil
        endObserver = nil
        player = nil
        url = nil
        isPlaying = false
        currentTime = 0
        duration = 0
    }

    /// `1:05:09` or `4:07`.
    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds.isFinite ? seconds : 0))
        let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

/// The recording's player: play, back and forward 15 seconds, a scrubber, the time and speed.
struct MeetingAudioBar: View {
    let player: MeetingAudioPlayer
    @State private var scrubbing: Double?

    var body: some View {
        HStack(spacing: 10) {
            Button { player.togglePlay() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Palette.onBrand)
                    .frame(width: 28, height: 28)
                    .background(Brand.blue, in: Circle())
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .help(player.isPlaying ? "Pause" : "Play")
            .accessibilityLabel(player.isPlaying ? "Pause recording" : "Play recording")

            Button { player.skip(-15) } label: { Image(systemName: "gobackward.15") }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.secondaryText)
                .help("Back 15 seconds")
                .accessibilityLabel("Back 15 seconds")

            Text(MeetingAudioPlayer.clock(scrubbing ?? player.currentTime))
                .windowText(.meta)
                .monospacedDigit()
                .foregroundStyle(Palette.secondaryText)

            Slider(
                value: Binding(get: { scrubbing ?? player.currentTime }, set: { scrubbing = $0 }),
                in: 0...max(player.duration, 1)
            ) { editing in
                if !editing, let scrubbing {
                    player.seek(to: scrubbing)
                    self.scrubbing = nil
                }
            }
            .controlSize(.small)
            .tint(Brand.blue)
            .accessibilityLabel("Position")
            .accessibilityValue(MeetingAudioPlayer.clock(player.currentTime))

            Text(MeetingAudioPlayer.clock(player.duration))
                .windowText(.meta)
                .monospacedDigit()
                .foregroundStyle(Palette.secondaryText)

            Button { player.skip(15) } label: { Image(systemName: "goforward.15") }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.secondaryText)
                .help("Forward 15 seconds")
                .accessibilityLabel("Forward 15 seconds")

            Menu {
                ForEach(MeetingAudioPlayer.rates, id: \.self) { rate in
                    Button {
                        player.rate = rate
                    } label: {
                        if rate == player.rate { Label(Self.rateLabel(rate), systemImage: "checkmark") } else { Text(Self.rateLabel(rate)) }
                    }
                }
            } label: {
                Text(Self.rateLabel(player.rate))
                    .windowText(.meta)
                    .monospacedDigit()
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .fixedSize()
            .foregroundStyle(Palette.secondaryText)
            .help("Playback speed")
            .accessibilityLabel("Speed \(Self.rateLabel(player.rate))")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.cardBorder))
    }

    static func rateLabel(_ rate: Float) -> String {
        rate == rate.rounded() ? "\(Int(rate))×" : "\(rate.formatted(.number.precision(.fractionLength(0...2))))×"
    }
}
