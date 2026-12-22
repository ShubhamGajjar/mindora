import AppKit
import CoreGraphics
import Foundation
import SwiftUI

/// What the mark is showing (B1, BMarkStates). States change how the echoes move; only a problem
/// (amber) and recording (a red dot) add colour, so colour always means something. Every animated
/// state ends on its own: thinking rests after three runs, done and a problem play once. Only
/// listening and speaking follow live audio.
public enum MindoraMarkState: String, CaseIterable, Sendable, Hashable {
    /// Still. A mark at rest means nothing is happening, so it never breathes.
    case idle
    /// The inner echo follows your voice level; silence holds it still.
    case listening
    /// One light runs along the echoes, 1.4 s, three times at most, then rests.
    case thinking
    /// The echoes follow the envelope of Mindora's voice.
    case speaking
    /// The mark stays still; a red dot on its trailing shoulder pulses at 0.5 Hz while it's seen.
    case recording
    /// Done: the echoes draw on once in 450 ms, then the mark is idle.
    case success
    /// A problem: two 3 pt shakes, then the amber fades back over 1.2 s.
    case error
    /// 40%, with a slash. Nothing moves.
    case muted

    var accessibilityDescription: String {
        switch self {
        case .idle: "Mindora"
        case .listening: "Mindora, listening"
        case .thinking: "Mindora, thinking"
        case .speaking: "Mindora, speaking"
        case .recording: "Mindora, recording"
        case .success: "Mindora, done"
        case .error: "Mindora, something went wrong"
        case .muted: "Mindora, muted"
        }
    }
}

/// The mark's size on each surface it owns (BMarkPlacement): one size per surface, never in between.
public enum MarkSize {
    public static let menuBar: CGFloat = 16
    public static let notchEar: CGFloat = 18
    /// In a 28 pt chip, at the leading edge of a pill or toolbar.
    public static let pill: CGFloat = 18
    public static let pillChip: CGFloat = 28
    public static let answer: CGFloat = 20
    public static let statusWell: CGFloat = 24
    public static let hubHeader: CGFloat = 24
    public static let emptyState: CGFloat = 48
    public static let welcome: CGFloat = 64
}

/// The Mindora mark: the m with its two echoes, drawn from the icon's SVG layers, animated by state.
///
///     MindoraMark(state: .recording).frame(width: 18, height: 18)
///     MindoraMark(state: .listening, level: $audioLevel)
///     MindoraMark(state: .thinking, pulse: steps.count)   // a new step runs the light once more
///
/// It stays legible from 16 pt up (thin echoes keep a minimum weight), redraws at the motion tier's
/// rate (30 fps on power, 15 at 24 pt and under or on battery), and shows still frames when saving
/// power or with Reduce Motion. At rest it costs nothing: no timer runs.
public struct MindoraMark: View {
    private let state: MindoraMarkState
    @Binding private var level: Double
    private let pulse: Int
    @Environment(\.motionTier) private var motion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var phase: MarkPhase
    @State private var settled = false

    /// - Parameters:
    ///   - state: what the mark shows.
    ///   - level: the audio level, 0 to 1: the inner echo follows it while `listening`, the echoes
    ///     while `speaking`.
    ///   - pulse: while `thinking`, a change runs the light once more (a new step of work).
    public init(state: MindoraMarkState = .idle, level: Binding<Double> = .constant(0), pulse: Int = 0) {
        self.state = state
        _level = level
        self.pulse = pulse
        _phase = State(initialValue: MarkPhase(state: state, previous: nil, runs: MarkLook.thinkingRuns, since: .now))
    }

    public var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let interval = frameInterval(side: side)
            TimelineView(.animation(minimumInterval: interval ?? 1, paused: paused || interval == nil)) { context in
                let look = MarkLook(
                    state: phase.state, time: settled ? .infinity : context.date.timeIntervalSince(phase.since), level: shownLevel,
                    reduceMotion: motion.isStill, previous: phase.previous, runs: phase.runs)
                MarkDrawing(look: look, side: side, increasedContrast: contrast == .increased)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .aspectRatio(1, contentMode: .fit)
        // Only on power does the level ease between readings; otherwise each step is one redraw.
        .animation(motion == .full ? .easeOut(duration: 0.08) : nil, value: shownLevel)
        .onChange(of: state) { old, new in
            settled = false
            phase = MarkPhase(state: new, previous: old, runs: MarkLook.thinkingRuns, since: .now)
        }
        .onChange(of: pulse) {
            guard state == .thinking else { return }
            settled = false
            phase = MarkPhase(state: state, previous: phase.previous, runs: 1, since: .now)
        }
        .task(id: phase) {
            guard let duration = MarkLook.settlesAfter(phase.state, previous: phase.previous, runs: phase.runs) else { return }
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            settled = true
        }
        .accessibilityElement()
        .accessibilityLabel(state.accessibilityDescription)
        .accessibilityAddTraits(.isImage)
    }

    /// The level shown. Off power it moves in eighths, so a stream of audio readings redraws the
    /// mark only when the step changes (D1 review).
    private var shownLevel: Double {
        motion == .full ? level : (level * 8).rounded() / 8
    }

    /// The tier's rate; the recording dot's slow pulse never needs more than 15 fps.
    private func frameInterval(side: CGFloat) -> Double? {
        guard let interval = motion.frameInterval(side: side) else { return nil }
        return phase.state == .recording ? max(interval, 1.0 / 15) : interval
    }

    /// No timer runs at rest (B's idle budget): a still state, a one-shot that has played, still
    /// frames, or listening (each new level reading redraws it instead).
    private var paused: Bool {
        if settled || motion.isStill { return true }
        switch phase.state {
        case .thinking, .speaking, .recording, .success, .error: return false
        // A dot shrinking back after a recording still needs its 240 ms of frames.
        case .idle, .muted, .listening: return phase.previous != .recording
        }
    }
}

/// When the mark's state last changed, and from what.
struct MarkPhase: Equatable {
    var state: MindoraMarkState
    var previous: MindoraMarkState?
    /// How many times thinking's light runs before it rests: three, or one after a new step.
    var runs: Int
    var since: Date
}

/// One frame of the mark, worked out from the state and the time since it began. Kept apart from
/// the drawing so the tests can check every state's look. Timings are the canvas's (BMarkStates).
struct MarkLook: Equatable {
    enum EchoColor: Equatable { case brand, gray, success, attention }

    struct Echo: Equatable {
        var opacity: Double = 1
        var scale: Double = 1
    }

    /// The recording dot on the trailing shoulder.
    struct Dot: Equatable {
        var scale: Double = 1
        var opacity: Double = 1
    }

    /// One run of thinking's light.
    static let thinkingRun = 1.4
    static let thinkingRuns = 3
    /// The light's length along the echoes, and where it rests.
    static let lightLength = 0.22
    static let lightRest: ClosedRange<Double> = 0.38...0.60
    /// Done's line draws on in 450 ms; the echoes fill in by 550 ms.
    static let drawOn = 0.45
    static let doneLength = 0.55
    /// A problem: shakes for 280 ms, then the amber fades over 1.2 s.
    static let shakeLength = 0.28
    static let amberFade = 1.2
    static var problemLength: Double { shakeLength + amberFade }
    /// The recording dot buds out, and shrinks back, over 240 ms.
    static let dotGrowth = Beat.panel
    /// The dot's pulse: 0.5 Hz, 1 → 0.4 → 1.
    static let dotPeriod = 2.0

    var showsEchoes = true
    var echoColor = EchoColor.brand
    /// While a problem's amber fades back: 1 is amber, 0 the brand blue.
    var amber = 0.0
    var outer = Echo()
    var inner = Echo()
    /// A fading copy of the echoes moving outward (speaking).
    var ripple: Echo?
    /// The travelling light, as a trim range over the echoes' centrelines (thinking).
    var highlight: ClosedRange<Double>?
    /// Done's line along the echoes: how far it has drawn, and its opacity.
    var drawn: Double?
    var drawnOpacity = 1.0
    var dot: Dot?
    var slash = false
    var mOpacity = 1.0
    /// The whole mark's opacity (muted).
    var opacity = 1.0
    /// The problem's shake, -1…1 of its 3 pt.
    var shake = 0.0

    /// How long a state animates before it rests (nil: it doesn't rest on its own, or never moves).
    static func settlesAfter(_ state: MindoraMarkState, previous: MindoraMarkState?, runs: Int) -> Double? {
        let own: Double? =
            switch state {
            case .thinking: thinkingRun * Double(runs)
            case .success: doneLength
            case .error: problemLength
            case .idle, .listening, .speaking, .recording, .muted: nil
            }
        guard previous == .recording, state != .recording else { return own }
        return max(own ?? 0, dotGrowth)
    }

    /// - Parameters:
    ///   - time: since the state began; `.infinity` for its rest frame.
    ///   - reduceMotion: still frames (saving power or Reduce Motion): no travel, shake or pulse.
    ///   - previous: the state before, so a recording's dot can shrink back.
    init(
        state: MindoraMarkState, time: TimeInterval, level: Double, reduceMotion: Bool, previous: MindoraMarkState? = nil,
        runs: Int = MarkLook.thinkingRuns
    ) {
        let t = time.isNaN ? 0 : max(0, time)
        let level = min(max(level, 0), 1)
        func easeOut(_ x: Double) -> Double { 1 - pow(1 - min(max(x, 0), 1), 3) }

        switch state {
        case .idle:
            break
        case .listening:
            // Silence holds it still; the voice swells it a little.
            if !reduceMotion { inner.scale = 0.95 + 0.15 * level }
        case .thinking:
            echoColor = .gray
            let length = Self.thinkingRun * Double(max(1, runs))
            if reduceMotion || t >= length {
                highlight = Self.lightRest
            } else {
                // The light enters before the start and leaves past the end of the echoes.
                let p = t.truncatingRemainder(dividingBy: Self.thinkingRun) / Self.thinkingRun * (1 + Self.lightLength)
                let range = max(0, p - Self.lightLength)...min(1, p)
                highlight = range.lowerBound < range.upperBound ? range : nil
            }
        case .speaking:
            if !reduceMotion && t.isFinite {
                if level > 0.01 {
                    // The voice's envelope, when there is one.
                    inner.scale = 1 + 0.05 * level
                    outer.scale = 1 + 0.04 * level
                    ripple = Echo(opacity: 0.6 * level, scale: 1 + 0.18 * level)
                } else {
                    let f = (t / 1.2).truncatingRemainder(dividingBy: 1)
                    ripple = Echo(opacity: 0.6 * (1 - f), scale: 1 + 0.18 * f)
                }
            }
        case .recording:
            if reduceMotion || !t.isFinite {
                dot = Dot()
            } else {
                dot = Dot(
                    scale: easeOut(t / Self.dotGrowth),
                    opacity: 0.7 + 0.3 * cos(2 * .pi * t / Self.dotPeriod))
            }
        case .success:
            if t < Self.doneLength {
                echoColor = .success
                if reduceMotion {
                    break
                }
                drawn = easeOut(t / Self.drawOn)
                drawnOpacity = t < 0.88 * Self.drawOn ? 1 : max(0, 1 - (t - 0.88 * Self.drawOn) / (0.12 * Self.drawOn))
                let fill = max(0, (t - 0.75 * Self.doneLength) / (0.25 * Self.doneLength))
                outer.opacity = min(1, fill)
                inner.opacity = min(1, fill)
            }
        case .error:
            if t < Self.problemLength {
                echoColor = .attention
                if reduceMotion {
                    amber = 1
                } else if t < Self.shakeLength {
                    amber = 1
                    // Two shakes: 0, +3, -3, +3, -3, +1, 0 pt at sixths of 280 ms.
                    let keys: [Double] = [0, 1, -1, 1, -1, 1.0 / 3, 0]
                    let x = t / Self.shakeLength * 6
                    let i = min(5, Int(x))
                    shake = keys[i] + (keys[i + 1] - keys[i]) * (x - Double(i))
                } else {
                    amber = 1 - easeOut((t - Self.shakeLength) / Self.amberFade)
                }
            }
        case .muted:
            showsEchoes = false
            slash = true
            opacity = 0.4
        }

        // A recording's dot shrinks back into the mark when it stops.
        if previous == .recording, state != .recording, !reduceMotion, t < Self.dotGrowth {
            dot = Dot(scale: 1 - easeOut(t / Self.dotGrowth), opacity: 1)
        }
    }
}

private struct MarkDrawing: View {
    let look: MarkLook
    let side: CGFloat
    let increasedContrast: Bool

    var body: some View {
        let scale = side / MarkGeometry.viewBox.width
        // Below about 30 pt the echoes would be thinner than a point; give them a minimum weight.
        let echoExtra = max(0, (increasedContrast ? 1.1 : 0.9) - MarkGeometry.echoBand * scale)
        let mExtra = max(0, 1.2 - MarkGeometry.mStroke * scale)
        ZStack {
            if look.showsEchoes {
                if let ripple = look.ripple {
                    echoes(extra: echoExtra)
                        .scaleEffect(ripple.scale, anchor: MarkGeometry.echoAnchor)
                        .opacity(ripple.opacity)
                }
                layer(.echoOuter, color: echoColor, extra: echoExtra)
                    .scaleEffect(look.outer.scale, anchor: MarkGeometry.echoAnchor)
                    .opacity(look.outer.opacity)
                layer(.echoInner, color: echoColor, extra: echoExtra)
                    .scaleEffect(look.inner.scale, anchor: MarkGeometry.echoAnchor)
                    .opacity(look.inner.opacity)
                if let highlight = look.highlight {
                    centrelines(trim: highlight, width: max(1, MarkGeometry.lightStroke * scale), color: Brand.blue)
                }
                if let drawn = look.drawn, drawn > 0 {
                    centrelines(trim: 0...drawn, width: max(1, MarkGeometry.drawStroke * scale), color: Brand.success)
                        .opacity(look.drawnOpacity)
                }
            }
            layer(.m, color: Brand.markInk, extra: mExtra)
                .opacity(look.mOpacity)
            if look.slash {
                MindoraMarkLayer(.slash)
                    .stroke(Brand.markInk, style: StrokeStyle(lineWidth: max(1.2, MarkGeometry.slashStroke * scale), lineCap: .round))
            }
            if let dot = look.dot, dot.scale > 0 {
                MindoraMarkLayer(.recordingDot)
                    .fill(Brand.recording)
                    .scaleEffect(dot.scale, anchor: MarkGeometry.dotAnchor)
                    .opacity(dot.opacity)
            }
        }
        .opacity(look.opacity)
        .offset(x: look.shake * min(3, side * 0.1))
        .frame(width: side, height: side)
    }

    private var echoColor: Color {
        switch look.echoColor {
        case .brand: Brand.blue
        case .gray: Brand.echoGray
        case .success: Brand.success
        case .attention: look.amber >= 1 ? Brand.needsApproval : Brand.blue.mix(with: Brand.needsApproval, by: look.amber)
        }
    }

    private func centrelines(trim: ClosedRange<Double>, width: CGFloat, color: Color) -> some View {
        ZStack {
            ForEach([MindoraMarkLayer.Layer.echoOuterCentreline, .echoInnerCentreline], id: \.self) { line in
                MindoraMarkLayer(line)
                    .trim(from: trim.lowerBound, to: trim.upperBound)
                    .stroke(color, style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
        }
    }

    private func echoes(extra: CGFloat) -> some View {
        ZStack {
            layer(.echoOuter, color: echoColor, extra: extra)
            layer(.echoInner, color: echoColor, extra: extra)
        }
    }

    @ViewBuilder
    private func layer(_ layer: MindoraMarkLayer.Layer, color: Color, extra: CGFloat) -> some View {
        let shape = MindoraMarkLayer(layer)
        if extra > 0 {
            shape.fill(color).overlay(shape.stroke(color, style: StrokeStyle(lineWidth: extra, lineJoin: .round)))
        } else {
            shape.fill(color)
        }
    }
}

/// One layer of the mark as a `Shape`, fitted into its rect the way the mark draws it.
public struct MindoraMarkLayer: Shape {
    public enum Layer: Hashable, Sendable {
        case m, echoOuter, echoInner
        /// The middle of each echo's band, for strokes that travel along it.
        case echoOuterCentreline, echoInnerCentreline
        /// The middle of the m's stroke, in writing order (up, over both humps, down; then the
        /// middle stem), for drawing the m on as one line (the intro). Stroked `mStroke` wide.
        case mCentreline
        /// Muted's slash, from bottom left to top right; stroked `slashStroke` wide.
        case slash
        /// Recording's dot on the trailing shoulder.
        case recordingDot
    }

    public var layer: Layer

    public init(_ layer: Layer) { self.layer = layer }

    nonisolated public func path(in rect: CGRect) -> Path {
        MarkGeometry.path(layer).applying(MarkGeometry.transform(into: rect))
    }
}

/// The icon's layers on their 1024-point canvas: `Icon/MindoraIcon.icon/Assets/m 2.svg`,
/// `echo-outer.svg` and `echo-inner.svg`. The m's humps and the echoes share centres at
/// (389.6, 468) and (634.4, 468).
nonisolated enum MarkGeometry {
    static let mData =
        "M237.2 740L237.2 468A152.4 152.4 0 0 1 542 468L542 740L482 740L482 468A92.4 92.4 0 0 0 297.2 468L297.2 740Z"
        + "M482 740L482 468A152.4 152.4 0 0 1 786.8 468L786.8 740L726.8 740L726.8 468A92.4 92.4 0 0 0 542 468L542 740Z"
    static let echoOuterData =
        "M189.6 740L189.6 468A200 200 0 0 1 512 309.83A200 200 0 0 1 834.4 468L834.4 740L808.4 740L808.4 468"
        + "A174 174 0 0 0 512 344.33A174 174 0 0 0 215.6 468L215.6 740Z"
    static let echoInnerData =
        "M318.8 740L318.8 468A70.8 70.8 0 0 1 460.4 468L460.4 740L434.4 740L434.4 468A44.8 44.8 0 0 0 344.8 468L344.8 740Z"
        + "M563.6 740L563.6 468A70.8 70.8 0 0 1 705.2 468L705.2 740L679.2 740L679.2 468A44.8 44.8 0 0 0 589.6 468L589.6 740Z"

    /// The square of the canvas the mark is drawn from: the artwork (x 189.6–834.4, y 268–740)
    /// centred with a little room for ripples, without the icon's padding.
    static let viewBox = CGRect(x: 176, y: 168, width: 672, height: 672)
    static let echoBand: CGFloat = 26
    static let mStroke: CGFloat = 60
    /// Thinking's light, done's line and muted's slash, in canvas points (BMarkStates).
    static let lightStroke: CGFloat = 32
    static let drawStroke: CGFloat = 28
    static let slashStroke: CGFloat = 44
    /// Recording's dot: centre (806, 232), radius 48, on the trailing shoulder.
    static let dotCenter = CGPoint(x: 806, y: 232)
    static let dotRadius: CGFloat = 48
    static let dotAnchor = UnitPoint(x: (806 - viewBox.minX) / viewBox.width, y: (232 - viewBox.minY) / viewBox.height)
    static let slash: Path = {
        var path = Path()
        path.move(to: CGPoint(x: 236, y: 776))
        path.addLine(to: CGPoint(x: 788, y: 300))
        return path
    }()
    static let recordingDot = Path(ellipseIn: CGRect(x: 806 - 48, y: 232 - 48, width: 96, height: 96))
    /// Where echoes grow from: between the humps, just under their centres.
    static let echoAnchor = UnitPoint(x: (512 - viewBox.minX) / viewBox.width, y: (520 - viewBox.minY) / viewBox.height)

    static let m = (try? SVGPath.parse(mData)) ?? Path()
    static let echoOuter = (try? SVGPath.parse(echoOuterData)) ?? Path()
    static let echoInner = (try? SVGPath.parse(echoInnerData)) ?? Path()
    static let echoOuterCentreline = archway(centers: [389.6, 634.4], radius: 187, joined: true)
    static let echoInnerCentreline = archway(centers: [389.6, 634.4], radius: 57.8, joined: false)
    static let mCentreline: Path = {
        // The humps' stroke centres: radius (152.4 + 92.4) / 2 = 122.4; stems at 267.2, 512, 756.8.
        let radius: CGFloat = 122.4, base: CGFloat = 740, springLine: CGFloat = 468
        var path = Path()
        path.move(to: CGPoint(x: 389.6 - radius, y: base))
        path.addLine(to: CGPoint(x: 389.6 - radius, y: springLine))
        path.addRelativeArc(center: CGPoint(x: 389.6, y: springLine), radius: radius, startAngle: .radians(.pi), delta: .radians(.pi))
        path.addRelativeArc(center: CGPoint(x: 634.4, y: springLine), radius: radius, startAngle: .radians(.pi), delta: .radians(.pi))
        path.addLine(to: CGPoint(x: 634.4 + radius, y: base))
        path.move(to: CGPoint(x: 512, y: springLine))
        path.addLine(to: CGPoint(x: 512, y: base))
        return path
    }()

    static func path(_ layer: MindoraMarkLayer.Layer) -> Path {
        switch layer {
        case .m: m
        case .echoOuter: echoOuter
        case .echoInner: echoInner
        case .echoOuterCentreline: echoOuterCentreline
        case .echoInnerCentreline: echoInnerCentreline
        case .mCentreline: mCentreline
        case .slash: slash
        case .recordingDot: recordingDot
        }
    }

    /// Maps the view box onto the largest centred square in `rect`.
    static func transform(into rect: CGRect) -> CGAffineTransform {
        let side = min(rect.width, rect.height)
        let scale = side / viewBox.width
        let origin = CGPoint(x: rect.midX - side / 2, y: rect.midY - side / 2)
        return CGAffineTransform(translationX: origin.x, y: origin.y)
            .scaledBy(x: scale, y: scale)
            .translatedBy(x: -viewBox.minX, y: -viewBox.minY)
    }

    /// The centreline of an echo: up a pillar, over the arch (or arches), down the other pillar.
    /// `joined` arches meet over the middle, like the outer echo; otherwise each is its own subpath.
    static func archway(centers: [CGFloat], radius: CGFloat, joined: Bool) -> Path {
        let base: CGFloat = 740, springLine: CGFloat = 468
        var path = Path()
        if joined, let left = centers.first, let right = centers.last {
            let meetX = (left + right) / 2
            let meetY = springLine - (radius * radius - (meetX - left) * (meetX - left)).squareRoot()
            path.move(to: CGPoint(x: left - radius, y: base))
            path.addLine(to: CGPoint(x: left - radius, y: springLine))
            let leftEnd = atan2(meetY - springLine, meetX - left)
            path.addRelativeArc(
                center: CGPoint(x: left, y: springLine), radius: radius, startAngle: .radians(.pi),
                delta: .radians(Double(leftEnd + 2 * .pi) - .pi))
            let rightStart = atan2(meetY - springLine, meetX - right)
            path.addRelativeArc(
                center: CGPoint(x: right, y: springLine), radius: radius, startAngle: .radians(Double(rightStart)),
                delta: .radians(2 * .pi - Double(rightStart + 2 * .pi)))
            path.addLine(to: CGPoint(x: right + radius, y: base))
        } else {
            for center in centers {
                path.move(to: CGPoint(x: center - radius, y: base))
                path.addLine(to: CGPoint(x: center - radius, y: springLine))
                path.addRelativeArc(
                    center: CGPoint(x: center, y: springLine), radius: radius, startAngle: .radians(.pi), delta: .radians(.pi))
                path.addLine(to: CGPoint(x: center + radius, y: base))
            }
        }
        return path
    }
}

// MARK: - Previews

private struct MarkGallery: View {
    @State private var level = 0.4
    private let sizes: [CGFloat] = [16, 18, 32, 96]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(MindoraMarkState.allCases, id: \.self) { state in
                HStack(spacing: 18) {
                    Text(state.rawValue.capitalized)
                        .frame(width: 90, alignment: .leading)
                    ForEach(sizes, id: \.self) { size in
                        MindoraMark(state: state, level: $level).frame(width: size, height: size)
                    }
                }
            }
            Slider(value: $level, in: 0...1) { Text("Audio level") }
                .frame(width: 240)
        }
        .padding(20)
        .background(.background)
    }
}

#Preview("Mark states") {
    MarkGallery()
}

#Preview("Mark states, dark") {
    MarkGallery().preferredColorScheme(.dark)
}

#Preview("Mark states, large text") {
    MarkGallery().dynamicTypeSize(.accessibility2)
}

extension Gallery {
    /// The mark in `state`, drawn at exact moments for `seconds` (D10's GIFs): no window or display
    /// needed, so every frame is there. `listening` follows a voice-like level.
    public static func markFrames(
        _ state: MindoraMarkState, seconds: Double, fps: Double = 30, side: CGFloat = 120, dark: Bool = true
    ) -> [CGImage] {
        let count = Int(seconds * fps)
        return (0..<count).compactMap { frame in
            let time = Double(frame) / fps
            let level = 0.35 + 0.5 * abs(sin(time * 2.3)) * abs(sin(time * 0.7 + 1))
            let look = MarkLook(state: state, time: time, level: level, reduceMotion: false)
            let renderer = ImageRenderer(
                content: MarkDrawing(look: look, side: side, increasedContrast: false)
                    .frame(width: side * 1.5, height: side * 1.5)
                    .background(dark ? Color(white: 0.11) : Color(white: 0.97))
                    .environment(\.colorScheme, dark ? .dark : .light))
            renderer.scale = 2
            return renderer.cgImage
        }
    }
}

/// The mark as a dialog's icon (B16): still, on a rounded tile like an app icon so it reads in
/// light and dark. `.idle` for questions, `.error` (amber) for problems.
public enum MarkIcon {
    /// Drawn once per state, appearance and size: a body that shows an alert asks on every update.
    @MainActor private static var cache: [String: NSImage] = [:]

    @MainActor
    public static func nsImage(_ state: MindoraMarkState, side: CGFloat = 64) -> NSImage {
        let dark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let key = "\(state.rawValue)-\(dark)-\(side)"
        if let image = cache[key] { return image }
        let image = draw(state, side: side, dark: dark)
        cache[key] = image
        return image
    }

    @MainActor
    private static func draw(_ state: MindoraMarkState, side: CGFloat, dark: Bool) -> NSImage {
        // Still frames: amber held for a problem, no shake or light.
        let look = MarkLook(state: state, time: 0, level: 0, reduceMotion: true)
        let renderer = ImageRenderer(
            content: MarkDrawing(look: look, side: side * 0.72, increasedContrast: false)
                .frame(width: side, height: side)
                .background(
                    RoundedRectangle(cornerRadius: side * 0.225, style: .continuous)
                        .fill(dark ? Color(white: 0.17) : Color.white)
                        .shadow(color: .black.opacity(0.18), radius: side * 0.02, y: side * 0.01))
                .padding(side * 0.04)
                .environment(\.colorScheme, dark ? .dark : .light))
        renderer.scale = 2
        return renderer.nsImage ?? NSImage(named: NSImage.applicationIconName) ?? NSImage()
    }

    @MainActor
    public static func image(_ state: MindoraMarkState) -> Image { Image(nsImage: nsImage(state)) }
}

extension View {
    /// An error alert (B16): the amber mark first, then the title (what happened) and the message
    /// (the error, then what's safe and what to do). Kept off the view's other dialogs, which show
    /// the idle mark.
    public func problemAlert<A: View>(
        _ title: String, isPresented: Binding<Bool>, message: String, @ViewBuilder actions: () -> A
    ) -> some View {
        background(
            Color.clear
                .alert(title, isPresented: isPresented, actions: actions, message: { Text(message) })
                .dialogIcon(MarkIcon.image(.error)))
    }
}
