import MindoraCore
import Observation
import SwiftUI

/// What the pill's suggestion island draws (M3.14).
@Observable
final class SuggestionIslandState {
    var suggestion: NotchSuggestionModel?
    /// Grown to its full size; false while it's still inside the pill or behind the camera.
    var open = false
    /// Shrinking back: it fades out on the way.
    var closing = false
    /// The pill it grows out of is showing; else it comes from behind the camera, or the top edge.
    var fromPill = false
    /// The pill's width then: wider with buttons in it.
    var pillWidth = 260.0
    /// The camera notch's size; nil on a screen without one.
    var camera: CGSize?
    var menuBarHeight = 24.0
    /// A recording keeps its dot and timer on the island.
    var recording: Activity?
    var style = NotchStyle.blackToGlass
    var reduceTransparency = false
    var liquid = false
}

/// Autocomplete's suggestion in pill placement, like the Dynamic Island (the user's asks,
/// 2026-12-23). Around a camera (a notch or a punch hole, whatever area macOS reports), the pill
/// grows with the camera in its top row, which holds no text: only the mark and a recording's timer
/// at its ends. Your line and the suggestion start on the next line. On a screen without a camera
/// it's one row under the menu bar. Its own click-through panel, from the screen's top edge down.
struct SuggestionIslandView: View {
    let state: SuggestionIslandState
    @Environment(\.accessibilityReduceTransparency) private var systemReduce

    static let panelSize = (width: 560.0, height: 190.0)
    /// From the screen's top edge, around a camera; under the menu bar, without one.
    static let edge = 4.0
    static let drop = 10.0
    private static let markSize = 18.0

    static func size(lines: Int, recording: Bool, camera: CGSize?) -> CGSize {
        let text = Double(lines) * SuggestionNotchView.lineHeight
        if let camera {
            // The camera's row down to its lower edge, the text, and room around it.
            return CGSize(width: max(SuggestionNotchView.width, camera.width + 180), height: camera.height - edge + 6 + text + 14)
        }
        return CGSize(width: SuggestionNotchView.textWidth + 32 + markSize + 10 + (recording ? 70 : 0), height: 26 + text)
    }

    static func top(camera: CGSize?, menuBarHeight: Double) -> Double { camera == nil ? menuBarHeight + drop : edge }

    private var openSize: CGSize {
        Self.size(lines: state.suggestion?.lines ?? 1, recording: state.recording != nil, camera: state.camera)
    }

    private var closed: (size: CGSize, top: Double) {
        if state.fromPill { return (CGSize(width: state.pillWidth, height: NotchController.pillSize.height), state.menuBarHeight + 6) }
        // A little inside the camera, so nothing shows until it grows.
        if let camera = state.camera { return (CGSize(width: max(10, camera.width - 12), height: max(8, camera.height - 8)), Self.edge) }
        return (CGSize(width: 140, height: 24), -30)
    }

    var body: some View {
        let size = state.open ? openSize : closed.size
        let shape = RoundedRectangle(cornerRadius: min(24, size.height / 2), style: .continuous)
        ZStack(alignment: .top) {
            if let camera = state.camera, state.open {
                // Solid behind the camera, feathered, so it never shows as a hole in the glass.
                RoundedRectangle(cornerRadius: 12).fill(.black)
                    .frame(width: camera.width + 16, height: camera.height + 4)
                    .offset(y: -Self.edge)
                    .blur(radius: 4)
            }
            content.opacity(state.open ? 1 : 0)
        }
        .frame(width: size.width, height: size.height, alignment: state.camera == nil ? .center : .top)
        .pillSurface(style: state.style, reduceTransparency: systemReduce || state.reduceTransparency, liquid: state.liquid, shape: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(state.open ? 0.15 : 0)))
        .opacity(state.closing ? 0 : 1)
        .offset(y: state.open ? Self.top(camera: state.camera, menuBarHeight: state.menuBarHeight) : closed.top)
        .animation(NotchView.morph, value: openSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .environment(\.controlActiveState, .key)
        .motionTier()
        .transparencyRoot(state.reduceTransparency)
    }

    @ViewBuilder private var content: some View {
        if let suggestion = state.suggestion {
            if let camera = state.camera {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 0) {
                        mark(suggestion)
                        Spacer(minLength: camera.width)
                        timer
                    }
                    .frame(width: SuggestionNotchView.textWidth, height: camera.height - Self.edge)
                    SuggestionNotchView(model: suggestion)
                }
                .fixedSize()
            } else {
                HStack(spacing: 10) {
                    mark(suggestion)
                    SuggestionNotchView(model: suggestion)
                    if state.recording != nil { timer.frame(width: 60, alignment: .trailing) }
                }
                .padding(.horizontal, 16)
                .fixedSize()
            }
        }
    }

    private func mark(_ suggestion: NotchSuggestionModel) -> some View {
        MindoraMark(state: suggestion.done ? .success : state.recording == nil ? .idle : state.recording?.started == nil ? .muted : .recording)
            .frame(width: Self.markSize, height: Self.markSize)
    }

    @ViewBuilder private var timer: some View {
        if let recording = state.recording {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(recording.elapsed(at: context.date) ?? "Paused")
                    .font(.system(size: 12, weight: .bold)).monospacedDigit().lineLimit(1)
            }
        }
    }
}
