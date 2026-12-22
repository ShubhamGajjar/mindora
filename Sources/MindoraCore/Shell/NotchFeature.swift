import Foundation

/// The notch's optional features (N1), each a switch in the Notch section and a key under
/// `shell` in config.json.
public enum NotchFeature: String, CaseIterable, Sendable, Identifiable {
    case nowPlayingAnyApp, visualizer, cameraButton, battery, systemHUD, gestures, liveActivities
    /// The player in the album art's colours (N3), listed under Media player.
    case artVisualizer, artTint, artSeekBar

    /// Only with the notch, or only with the pill: the Notch section shows each with its own place.
    public var onlyAtNotch: Bool { self == .systemHUD || self == .gestures }
    public var onlyWithPill: Bool { self == .liveActivities }

    /// The player's colour options (N3), shown in their own group.
    public static let mediaColors: [NotchFeature] = [.artVisualizer, .artTint, .artSeekBar]

    public var id: Self { self }

    public func isOn(in shell: MindoraConfig.Shell) -> Bool {
        switch self {
        case .nowPlayingAnyApp: shell.nowPlayingAnyApp
        case .visualizer: shell.visualizer
        case .cameraButton: shell.cameraButton
        case .battery: shell.battery
        case .systemHUD: shell.systemHUD
        case .gestures: shell.gestures
        case .liveActivities: shell.liveActivities
        case .artVisualizer: shell.artVisualizer
        case .artTint: shell.artTint
        case .artSeekBar: shell.artSeekBar
        }
    }

    public func set(_ on: Bool, in shell: inout MindoraConfig.Shell) {
        switch self {
        case .nowPlayingAnyApp: shell.nowPlayingAnyApp = on
        case .visualizer: shell.visualizer = on
        case .cameraButton: shell.cameraButton = on
        case .battery: shell.battery = on
        case .systemHUD: shell.systemHUD = on
        case .gestures: shell.gestures = on
        case .liveActivities: shell.liveActivities = on
        case .artVisualizer: shell.artVisualizer = on
        case .artTint: shell.artTint = on
        case .artSeekBar: shell.artSeekBar = on
        }
    }

    /// The switch's name.
    public var title: String {
        switch self {
        case .nowPlayingAnyApp: "Now playing from any app"
        case .visualizer: "Playback visualizer"
        case .cameraButton: "Camera preview button"
        case .battery: "Battery"
        case .systemHUD: "Volume and brightness"
        case .gestures: "Gestures"
        case .liveActivities: "Live Activities in the menu bar"
        case .artVisualizer: "Coloured visualizer"
        case .artTint: "Tinted player"
        case .artSeekBar: "Seek bar in album colour"
        }
    }

    /// What it does, under the switch.
    public var detail: String {
        switch self {
        case .nowPlayingAnyApp: "Browsers and every other player, not just Spotify and Music"
        case .visualizer: "Bars beside the track in the open notch while it plays"
        case .cameraButton: "A button beside the calendar that shows your camera, as a mirror"
        case .battery: "Charging, unplugging and low battery at the notch, and the level in the hub"
        case .systemHUD: "The volume and brightness keys show their level at the notch instead of macOS's overlay"
        case .gestures: "Swipe down on the notch to open it, up to close it, sideways on a track to skip"
        case .liveActivities: "Where the pill would show, a live item beside the clock instead: the recording's time, an approval, a summary"
        case .artVisualizer: "The bars take the album art's colours"
        case .artTint: "A soft wash of the album's colour behind the player"
        case .artSeekBar: "The played part of the bar in the album's colour"
        }
    }
}
