import MindoraCore
import SwiftUI

/// One moment of the first-launch intro (REL1), drawn from the time alone (`IntroTimeline`), so a
/// TimelineView plays it and the gallery renders any frame. The main screen tells the story; other
/// screens only go black and clear with it.
struct IntroView: View {
    /// Seconds since the intro began.
    let time: Double
    let size: CGSize
    /// The notch, or where a drawn one would be, in this view's coordinates (top left origin).
    let notch: CGRect
    var isMain = true
    var reduceMotion = false
    var skip: () -> Void = {}

    private typealias T = IntroTimeline

    var body: some View {
        ZStack(alignment: .topLeading) {
            curtain
            if isMain {
                spark
                mark
                wordmark
                chapters
                promise
                skipButton
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
    }

    // MARK: Layout

    /// The mark's resting centre and side, before the chapters lift it.
    private var markCentre: CGPoint { CGPoint(x: size.width / 2, y: size.height * 0.4) }
    private var markSide: CGFloat { min(200, size.height * 0.2) }
    /// The chapters' pictures grow with the screen (drawn for about a 700 pt tall one).
    private var vignetteScale: CGFloat { min(max(size.height / 720, 1), 1.6) }

    /// Where the mark is and how big, all the way through: centre; lifted and smaller during the
    /// chapters; back for the promise; then into the notch.
    private var markPlacement: (centre: CGPoint, side: CGFloat, opacity: Double) {
        let settle = T.ease(T.progress(.settle, at: time))
        let back = T.ease(min(max((time - 12.6) / 0.5, 0), 1))
        let lift = settle * (1 - back)
        var centre = CGPoint(x: markCentre.x, y: markCentre.y - lift * (markCentre.y - size.height * 0.2))
        var side = markSide * (1 - 0.5 * lift)
        var opacity = 1.0
        let handoff = T.ease(min(T.progress(.handoff, at: time) / 0.8, 1))
        if handoff > 0 {
            if reduceMotion {
                opacity = 1 - handoff
            } else {
                centre = CGPoint(x: centre.x + (notch.midX - centre.x) * handoff, y: centre.y + (notch.midY - centre.y) * handoff)
                side += (notch.height * 0.7 - side) * handoff
                opacity = 1 - max(0, handoff - 0.85) / 0.15
            }
        }
        return (centre, side, opacity)
    }

    // MARK: The curtain

    /// Black over everything, fading in; at the end it drains into the notch (or, with Reduce
    /// Motion and on other screens, fades away).
    @ViewBuilder private var curtain: some View {
        let fadeIn = T.ease(T.progress(.blackout, at: time))
        let handoff = T.ease(T.progress(.handoff, at: time))
        if isMain && !reduceMotion {
            let full = CGRect(origin: .zero, size: size)
            let rect = CGRect(
                x: full.minX + (notch.minX - full.minX) * handoff, y: full.minY + (notch.minY - full.minY) * handoff,
                width: full.width + (notch.width - full.width) * handoff, height: full.height + (notch.height - full.height) * handoff)
            // Rounded as it pulls in, like a drop drawn into the notch, ending on the notch's corners.
            let radius = notch.height * 0.42 * handoff + sin(handoff * .pi) * min(size.width, size.height) * 0.12
            UnevenRoundedRectangle(bottomLeadingRadius: radius, bottomTrailingRadius: radius, style: .continuous)
                .fill(.black)
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
                .opacity(fadeIn * (handoff > 0.97 ? (1 - handoff) / 0.03 : 1))
        } else {
            Rectangle().fill(.black).opacity(fadeIn * (1 - handoff))
        }
    }

    // MARK: The point of light

    /// Drops out of the notch to where the m will be written, with a short fading trail.
    @ViewBuilder private var spark: some View {
        let span = T.window(.spark)
        let draw = T.progress(.drawM, at: time)
        if !reduceMotion, time >= span.lowerBound, draw < 1 {
            let start = CGPoint(x: notch.midX, y: notch.maxY - 2)
            // Where the m's first stroke begins: its left stem's foot.
            let end = CGPoint(x: markCentre.x - markSide * 0.36, y: markCentre.y + markSide * 0.42)
            ForEach(0..<5, id: \.self) { step in
                let t = T.easeOut(T.progress(.spark, at: time - Double(step) * 0.035))
                let point = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t - sin(t * .pi) * 30)
                Circle()
                    .fill(.white)
                    .frame(width: 9 - CGFloat(step), height: 9 - CGFloat(step))
                    .shadow(color: Brand.blue.opacity(0.9), radius: 10)
                    .opacity((step == 0 ? 1 : 0.45 - Double(step) * 0.08) * (1 - draw))
                    .position(point)
            }
        }
    }

    // MARK: The mark

    @ViewBuilder private var mark: some View {
        let draw = T.progress(.drawM, at: time)
        if time >= T.window(.drawM).lowerBound {
            let place = markPlacement
            let scale = place.side / 672  // MarkGeometry.viewBox
            let echoes = T.progress(.echoes, at: time)
            let solid = min(max((time - T.window(.drawM).upperBound) / 0.25, 0), 1)
            ZStack {
                // The echoes, drawn on along their centrelines, then filled.
                if echoes > 0 {
                    ForEach([MindoraMarkLayer.Layer.echoOuterCentreline, .echoInnerCentreline], id: \.self) { line in
                        MindoraMarkLayer(line)
                            .trim(from: 0, to: reduceMotion ? 1 : T.ease(echoes))
                            .stroke(Brand.blue, style: StrokeStyle(lineWidth: max(26 * scale, 1), lineCap: .round, lineJoin: .round))
                            .opacity(1 - solid * T.progress(.wordmark, at: time))
                    }
                    MindoraMarkLayer(.echoOuter).fill(Brand.blue).opacity(T.progress(.wordmark, at: time))
                    MindoraMarkLayer(.echoInner).fill(Brand.blue).opacity(T.progress(.wordmark, at: time))
                }
                // The m: written as one glowing line, then the crisp glyph.
                MindoraMarkLayer(.mCentreline)
                    .trim(from: 0, to: reduceMotion ? 1 : T.ease(draw))
                    .stroke(.white, style: StrokeStyle(lineWidth: 60 * scale, lineCap: .round, lineJoin: .round))
                    .shadow(color: Brand.blue.opacity(0.8 * (1 - solid)), radius: 18 * scale + 4)
                    .opacity(reduceMotion ? draw : 1 - solid)
                MindoraMarkLayer(.m).fill(.white).opacity(solid)
            }
            .frame(width: place.side, height: place.side)
            .position(place.centre)
            .opacity(place.opacity)
            .accessibilityLabel("Mindora")
        }
    }

    // MARK: The name

    @ViewBuilder private var wordmark: some View {
        let show = T.easeOut(T.progress(.wordmark, at: time))
        let hide = T.ease(min(max((time - 5.2) / 0.4, 0), 1))
        if show > 0, hide < 1 {
            VStack(spacing: 14) {
                Wordmark(size: min(56, size.height * 0.06))
                Text(T.tagline)
                    .font(.system(size: min(22, size.height * 0.024), weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))
                    .opacity(T.easeOut(min(max((time - 3.7) / 0.6, 0), 1)))
            }
            .blur(radius: reduceMotion ? 0 : (1 - show) * 8)
            .offset(y: reduceMotion ? 0 : (1 - show) * 10)
            .opacity(show * (1 - hide))
            .position(x: size.width / 2, y: markCentre.y + markSide * 0.62 + 50)
        }
    }

    // MARK: The chapters

    @ViewBuilder private var chapters: some View {
        if let (chapter, progress) = T.chapter(at: time) {
            let visible = T.inOut(progress)
            VStack(spacing: 34) {
                Text(chapter.line)
                    .font(.system(size: min(40, size.height * 0.042), weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                IntroVignette(chapter: chapter, progress: progress)
                    .frame(width: 560, height: 190)
                    .scaleEffect(vignetteScale)
                    .frame(width: 560 * vignetteScale, height: 190 * vignetteScale)
            }
            .offset(y: reduceMotion ? 0 : (1 - visible) * 12)
            .opacity(visible)
            .position(x: size.width / 2, y: size.height * 0.55)
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: The promise

    @ViewBuilder private var promise: some View {
        let show = T.easeOut(min(max((time - 12.75) / 0.5, 0), 1))
        let hide = T.ease(min(T.progress(.handoff, at: time) / 0.3, 1))
        if show > 0, hide < 1 {
            VStack(spacing: 12) {
                Text(T.promise)
                    .font(.system(size: min(38, size.height * 0.04), weight: .semibold))
                    .foregroundStyle(.white)
                Text(T.promiseDetail)
                    .font(.system(size: min(21, size.height * 0.023), weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .multilineTextAlignment(.center)
            .opacity(show * (1 - hide))
            .position(x: size.width / 2, y: markCentre.y + markSide * 0.62 + 64)
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: Skip

    @ViewBuilder private var skipButton: some View {
        let show = min(max((time - 1.2) / 0.6, 0), 1) * (1 - T.progress(.handoff, at: time) * 4)
        if show > 0 {
            Button(action: skip) {
                Text("Skip").font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.55))
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(Capsule().strokeBorder(.white.opacity(0.22)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("Skip the introduction (Esc)")
            .opacity(min(show, 1))
            .position(x: size.width - 70, y: size.height - 48)
        }
    }
}

/// A chapter's small moving picture: drawn in white and Mindora blue on black, from its progress.
struct IntroVignette: View {
    let chapter: IntroTimeline.Chapter
    let progress: Double

    private typealias T = IntroTimeline

    var body: some View {
        switch chapter {
        case .meetings: meetings
        case .dictation: dictation
        case .autocomplete: autocomplete
        case .assistant: assistant
        case .notch: notch
        }
    }

    /// A voice's waveform settling into three written lines and a done check.
    private var meetings: some View {
        let write = T.ease(min(max((progress - 0.25) / 0.45, 0), 1))
        return HStack(spacing: 28) {
            HStack(spacing: 4) {
                ForEach(0..<22, id: \.self) { index in
                    let wave = abs(sin(Double(index) * 0.75 + progress * 9)) * (1 - write * 0.85)
                    Capsule().fill(Brand.blue).frame(width: 4, height: 8 + 64 * wave)
                }
            }
            .frame(width: 180)
            VStack(alignment: .leading, spacing: 12) {
                ForEach(0..<3, id: \.self) { line in
                    let reach = T.easeOut(min(max(write * 3 - Double(line) * 0.6, 0), 1))
                    HStack(spacing: 10) {
                        Circle().fill(line == 2 ? Brand.success : .white.opacity(0.5)).frame(width: 8, height: 8)
                        Capsule().fill(.white.opacity(line == 2 ? 0.9 : 0.6)).frame(width: [190, 150, 120][line] * reach, height: 9)
                    }
                    .opacity(reach)
                }
            }
            .frame(width: 240, alignment: .leading)
        }
    }

    /// A microphone listening, and a sentence in Hinglish typing out as it's said.
    private var dictation: some View {
        let sentence = "Kal ki meeting 4 baje hai"
        let typed = Int((Double(sentence.count) * T.ease(min(max((progress - 0.12) / 0.6, 0), 1))).rounded())
        return VStack(spacing: 18) {
            ZStack {
                ForEach(0..<3, id: \.self) { ring in
                    let phase = (progress * 2.4 + Double(ring) / 3).truncatingRemainder(dividingBy: 1)
                    Circle().strokeBorder(Brand.blue.opacity(0.6 * (1 - phase)), lineWidth: 2).frame(width: 44 + 50 * phase, height: 44 + 50 * phase)
                }
                Circle().fill(Brand.blue).frame(width: 44, height: 44)
                Image(systemName: "mic.fill").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
            }
            .frame(height: 96)
            HStack(spacing: 0) {
                Text(String(sentence.prefix(typed))).foregroundStyle(.white)
                Rectangle().fill(Brand.blue).frame(width: 2, height: 24)
                    .opacity(Int(progress * 8) % 2 == 0 ? 1 : 0.2)
                Text(String(sentence.dropFirst(typed))).foregroundStyle(.clear)
            }
            .font(.system(size: 24, weight: .medium))
            Text("Hinglish · Gujlish · English").font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.45))
        }
    }

    /// A line being typed, Mindora's grey suggestion after it, then Tab taking it.
    private var autocomplete: some View {
        let taken = progress > 0.66
        let press = max(0, 1 - abs(progress - 0.66) / 0.08)
        return VStack(spacing: 22) {
            HStack(spacing: 0) {
                Text("Can we move the review to ").foregroundStyle(.white)
                Text("Thursday afternoon?")
                    .foregroundStyle(taken ? .white : .white.opacity(0.38))
                    .opacity(T.easeOut(min(max((progress - 0.18) / 0.2, 0), 1)))
            }
            .font(.system(size: 26, weight: .medium))
            Text("Tab")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7).fill(.white.opacity(0.12 + 0.25 * press)))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.4)))
                .scaleEffect(1 - 0.08 * press)
                .opacity(T.easeOut(min(max((progress - 0.45) / 0.15, 0), 1)))
        }
    }

    /// A question, the step it takes, the answer, and a question back before it acts.
    private var assistant: some View {
        func appear(_ at: Double) -> Double { T.easeOut(min(max((progress - at) / 0.12, 0), 1)) }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Spacer()
                Text("Find Monday's slides and open them")
                    .font(.system(size: 16, weight: .medium)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(Capsule().fill(Brand.blue))
            }
            .opacity(appear(0.02))
            HStack(spacing: 8) {
                Image(systemName: progress > 0.55 ? "checkmark.circle.fill" : "magnifyingglass")
                    .foregroundStyle(progress > 0.55 ? Brand.success : .white.opacity(0.7))
                Text(progress > 0.55 ? "Found 3 slides in Monday's call" : "Searching your meetings…")
                    .foregroundStyle(.white.opacity(0.85))
            }
            .font(.system(size: 15, weight: .medium))
            .opacity(appear(0.25))
            HStack(spacing: 10) {
                Text("Open them in Keynote?").font(.system(size: 15, weight: .medium)).foregroundStyle(.white)
                Text("Allow").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(Capsule().fill(.white.opacity(0.16)))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.35)))
            }
            .opacity(appear(0.62))
        }
        .frame(width: 440)
    }

    /// The notch opening into the hub, and the glass bubble moving across its tabs.
    private var notch: some View {
        let open = T.easeOut(min(max((progress - 0.08) / 0.32, 0), 1))
        let move = min(max((progress - 0.5) / 0.3, 0), 1)
        // A small overshoot, as the hub's jelly bubble.
        let jelly = move == 0 ? 0 : 1 + sin(move * .pi * 1.6) * (1 - move) * 0.18
        let width = 150 + 300 * open, height = 30 + 120 * open
        return ZStack(alignment: .top) {
            UnevenRoundedRectangle(bottomLeadingRadius: 14 + 14 * open, bottomTrailingRadius: 14 + 14 * open, style: .continuous)
                .fill(Color(white: 0.09))
                .overlay(
                    UnevenRoundedRectangle(bottomLeadingRadius: 14 + 14 * open, bottomTrailingRadius: 14 + 14 * open, style: .continuous)
                        .strokeBorder(.white.opacity(0.18)))
                .frame(width: width, height: height)
            if open > 0.6 {
                HStack(spacing: 0) {
                    ForEach(Array(["Meeting", "Home", "Shelf"].enumerated()), id: \.offset) { index, title in
                        Text(title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(index == (move > 0.5 ? 1 : 0) ? 1 : 0.7))
                            .frame(width: 76, height: 24)
                    }
                }
                .background(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.22))
                        .frame(width: 76 * (1 + (jelly - 1) * 0.6), height: 24 * (1 - (jelly - 1) * 0.3))
                        .offset(x: 76 * move * jelly)
                }
                .padding(3)
                .background(Capsule().fill(.white.opacity(0.08)))
                .padding(.top, 12)
                .opacity((open - 0.6) / 0.4)
            }
        }
        .frame(height: 170, alignment: .top)
    }
}
