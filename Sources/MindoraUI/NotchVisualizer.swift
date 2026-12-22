import MindoraCore
import SwiftUI

/// Four bars that move while a track plays (N1), in the hub's now-playing card.
///
/// With `sound` (the playing app's levels, while the hub is open and the bars may follow it; N1
/// fix, 2026-12-20) they show bass to treble at the motion tier's full rate, lagged to what comes
/// out of the speakers. Without it, or until any sound has come, they animate on their own at the
/// tier's rate for a small drawing (15 fps at most). They stand still on Efficient, Reduce Motion
/// or pause.
struct VisualizerBars: View {
    var playing: Bool
    var sound: PlaybackLevels? = nil
    var color: Color = .white
    /// The album art's colours, bottom to top (N3); nil keeps the plain colour.
    var gradient: [Color]? = nil
    var barWidth: CGFloat = 2.5
    var height: CGFloat = 12
    @Environment(\.motionTier) private var motion

    var body: some View {
        if playing, let sound, let interval = motion.frameInterval() {
            TimelineView(.periodic(from: .now, by: interval)) { context in
                bars(Self.heights(sound, at: context.date.timeIntervalSinceReferenceDate))
            }
        } else if playing, let interval = motion.frameInterval(side: height) {
            TimelineView(.periodic(from: .now, by: interval)) { context in
                bars(Self.levels(at: context.date.timeIntervalSinceReferenceDate))
            }
        } else {
            bars(Self.resting(playing: playing))
        }
    }

    private func bars(_ levels: [Double]) -> some View {
        HStack(alignment: .center, spacing: barWidth * 0.8) {
            ForEach(levels.indices, id: \.self) { index in
                Capsule()
                    .fill(gradient.map { AnyShapeStyle(LinearGradient(colors: $0, startPoint: .bottom, endPoint: .top)) } ?? AnyShapeStyle(color))
                    .frame(width: barWidth, height: max(barWidth, height * levels[index]))
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }

    /// Each bar's height (0.2…1) at `time`: two sines per bar at unrelated speeds, so the four never
    /// move in step and the pattern doesn't visibly repeat.
    static func levels(at time: Double) -> [Double] {
        let speeds: [(Double, Double)] = [(5.1, 2.3), (6.7, 3.9), (4.3, 7.1), (7.9, 2.9)]
        return speeds.enumerated().map { index, speed in
            let wave = sin(time * speed.0 + Double(index)) * 0.6 + sin(time * speed.1 + Double(index) * 2.1) * 0.4
            return 0.2 + 0.8 * (wave + 1) / 2
        }
    }

    /// Following the sound: its levels once any sound has come (low while it's quiet or stops
    /// coming), and the animation until then (no permission, or the tap is still starting).
    static func heights(_ sound: PlaybackLevels, at time: Double) -> [Double] {
        guard sound.hasHeardSound else { return levels(at: time) }
        let current = sound.current() ?? [Double](repeating: 0, count: PlaybackLevels.bands)
        return current.map { 0.12 + 0.88 * min(1, max(0, $0)) }
    }

    /// Standing still: mid heights while playing (the tier keeps them still), low when paused.
    static func resting(playing: Bool) -> [Double] {
        playing ? [0.55, 0.85, 0.65, 0.4] : [0.25, 0.25, 0.25, 0.25]
    }
}
