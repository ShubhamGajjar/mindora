import Foundation

/// A small grayscale picture of one frame of the call window (M1.5): enough to tell what changed.
public struct ScreenThumb: Sendable, Equatable {
    public var width: Int
    public var height: Int
    /// Row-major luma, 0–255.
    public var luma: [UInt8]
    /// Seconds on the host clock.
    public var time: Double

    public init(width: Int, height: Int, luma: [UInt8], time: Double) {
        precondition(luma.count == width * height, "luma doesn't match the size")
        self.width = width
        self.height = height
        self.luma = luma
        self.time = time
    }

    /// Thumbnails are this size: wide like most call windows.
    public static let size = (width: 160, height: 100)
}

/// A rectangle as fractions of the frame (0–1), so it maps onto the full-size image.
public struct SlideRect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public static let full = SlideRect(x: 0, y: 0, width: 1, height: 1)
    public var area: Double { width * height }
}

/// dHash: 64 bits from how brightness changes left to right on a 9 × 8 shrink. Pictures that look
/// the same are a few bits apart; different slides are far apart.
public enum DHash {
    public static func hash(_ thumb: ScreenThumb, in rect: SlideRect = .full) -> UInt64 {
        let x0 = Int((rect.x * Double(thumb.width)).rounded(.down)), y0 = Int((rect.y * Double(thumb.height)).rounded(.down))
        let w = max(9, Int((rect.width * Double(thumb.width)).rounded())), h = max(8, Int((rect.height * Double(thumb.height)).rounded()))
        var cells = [Double](repeating: 0, count: 72)
        for cy in 0..<8 {
            for cx in 0..<9 {
                let sx0 = x0 + cx * w / 9, sx1 = max(sx0 + 1, x0 + (cx + 1) * w / 9)
                let sy0 = y0 + cy * h / 8, sy1 = max(sy0 + 1, y0 + (cy + 1) * h / 8)
                var sum = 0, count = 0
                for y in sy0..<min(sy1, thumb.height) {
                    for x in sx0..<min(sx1, thumb.width) {
                        sum += Int(thumb.luma[y * thumb.width + x])
                        count += 1
                    }
                }
                cells[cy * 9 + cx] = count > 0 ? Double(sum) / Double(count) : 0
            }
        }
        var bits: UInt64 = 0
        for cy in 0..<8 {
            for cx in 0..<8 where cells[cy * 9 + cx] < cells[cy * 9 + cx + 1] {
                bits |= 1 << UInt64(cy * 8 + cx)
            }
        }
        return bits
    }

    public static func distance(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }
}

/// A frame worth keeping, as the detector sees it.
public struct SlideCandidate: Sendable, Equatable {
    public enum Reason: String, Sendable, Equatable {
        /// The picture changed and then held still.
        case settled
        /// It keeps changing (a demo, a scrolling page): a sample every so often.
        case sampled
        /// You asked for it.
        case manual
    }

    public var time: Double
    public var reason: Reason
    /// The still, detailed area where shared content sits.
    public var crop: SlideRect
    /// How much of the window that area covers.
    public var stageShare: Double
    public var hash: UInt64
    /// The meeting's first keyframe: taken without a change before it, so it needs more proof.
    public var first = false
}

/// Finds slides in a stream of thumbnails (M1.5): ignores the parts that keep moving (video
/// tiles), and takes a frame when the still part changed and then held for a moment.
public struct SlideDetector: Sendable {
    public struct Settings: Sendable {
        public var columns = 20
        public var rows = 10
        /// Mean brightness change that counts as a block changing.
        public var blockChange: Float = 10
        /// Share of still blocks that must differ from the last keyframe.
        public var changedShare = 0.12
        /// How long a change must hold before it's taken.
        public var settle = 1.5
        /// How often content that never settles is sampled.
        public var sampleEvery = 25.0
        /// A block that changed in this many of its last 8 frames is video, not content…
        public var videoChanges = 4
        /// …until it's down to this many (so video doesn't flicker back to "still").
        public var stillChanges = 1
        /// Brightness spread above which a block has detail (text, lines) rather than flat colour.
        public var textured: Float = 6
        /// Still blocks that must move in one frame to count as the picture changing.
        public var minimumMoved = 3
        /// Seconds at the start while video is still being told apart from content.
        public var warmUp = 10.0
        /// Blocks apart that still count as one stage (the blank band between a title and its bullets).
        public var stageGap = 3

        public init() {}
    }

    public let settings: Settings
    private var previous: [Float]?
    /// Per block, which of its last 8 frames changed (bit 0 the newest), and whether it's video.
    private var history: [UInt8]
    private var video: [Bool]
    private var lastKey: [Float]?
    private var lastKeyTime: Double?
    private var stillSince: Double?
    private var startTime: Double?
    /// Something changed after the warm-up: a keyframe is then no longer "the first picture".
    private var sawChange = false

    public init(settings: Settings = Settings()) {
        self.settings = settings
        history = [UInt8](repeating: 0, count: settings.columns * settings.rows)
        video = [Bool](repeating: false, count: settings.columns * settings.rows)
    }

    /// Adds a frame; returns a candidate when one should be kept.
    public mutating func add(_ thumb: ScreenThumb) -> SlideCandidate? {
        let (means, spreads) = blocks(thumb)
        defer { previous = means }
        guard let previous else {
            stillSince = thumb.time
            startTime = thumb.time
            return nil
        }
        // Video changes most frames (by small amounts too); a slide changes now and then, even when
        // clicked through every few seconds. So a block is video by how often it changed lately.
        var moved = 0
        for i in means.indices {
            let delta = abs(means[i] - previous[i])
            history[i] = history[i] << 1 | (delta > settings.blockChange / 2 ? 1 : 0)
            let recent = history[i].nonzeroBitCount
            if video[i] {
                if recent <= settings.stillChanges { video[i] = false }
            } else if recent >= settings.videoChanges {
                video[i] = true
            }
            if delta > settings.blockChange && !video[i] { moved += 1 }
        }
        let still = means.indices.filter { !video[$0] }
        // One block passing for still a moment (video) mustn't restart the wait; a slide moves many.
        let movedStill = moved >= settings.minimumMoved
        if movedStill {
            stillSince = thumb.time
            let real = !still.isEmpty && Double(moved) / Double(still.count) >= settings.changedShare
            if real, thumb.time - (startTime ?? thumb.time) >= settings.warmUp { sawChange = true }
        }

        // A change in the still part that has held: the new picture is taken.
        if !still.isEmpty, differs(means, over: still), thumb.time - (stillSince ?? thumb.time) >= settings.settle {
            return keep(thumb, means, spreads, .settled)
        }
        // Content that keeps changing (a demo, a scrolling page) looks like video: a sample now
        // and then, compared over everything detailed. Whether it's shared content is for OCR to say.
        if thumb.time - (lastKeyTime ?? startTime ?? thumb.time) >= settings.sampleEvery {
            let detailed = spreads.indices.filter { spreads[$0] > settings.textured }
            if !detailed.isEmpty, differs(means, over: detailed) { return keep(thumb, means, spreads, .sampled) }
        }
        return nil
    }

    /// Whether these blocks differ enough from the last keyframe (always, before the first).
    private func differs(_ means: [Float], over blocks: [Int]) -> Bool {
        guard let lastKey else { return true }
        let changed = blocks.filter { abs(means[$0] - lastKey[$0]) > settings.blockChange }.count
        return Double(changed) / Double(blocks.count) >= settings.changedShare
    }

    /// The current frame, whatever it shows ("Capture now").
    public mutating func capture(_ thumb: ScreenThumb) -> SlideCandidate {
        let (means, spreads) = blocks(thumb)
        previous = means
        return keep(thumb, means, spreads, .manual)
    }

    private mutating func keep(_ thumb: ScreenThumb, _ means: [Float], _ spreads: [Float], _ reason: SlideCandidate.Reason) -> SlideCandidate {
        let first = lastKey == nil && !sawChange && reason != .manual
        lastKey = means
        lastKeyTime = thumb.time
        let (crop, share) = stage(spreads)
        return SlideCandidate(time: thumb.time, reason: reason, crop: crop, stageShare: share, hash: DHash.hash(thumb, in: crop), first: first)
    }

    /// Each block's mean brightness and spread.
    func blocks(_ thumb: ScreenThumb) -> (means: [Float], spreads: [Float]) {
        let columns = settings.columns, rows = settings.rows
        var means = [Float](repeating: 0, count: columns * rows), spreads = means
        for by in 0..<rows {
            for bx in 0..<columns {
                let x0 = bx * thumb.width / columns, x1 = (bx + 1) * thumb.width / columns
                let y0 = by * thumb.height / rows, y1 = (by + 1) * thumb.height / rows
                var sum: Float = 0, squares: Float = 0, count: Float = 0
                for y in y0..<y1 {
                    for x in x0..<x1 {
                        let value = Float(thumb.luma[y * thumb.width + x])
                        sum += value
                        squares += value * value
                        count += 1
                    }
                }
                let mean = count > 0 ? sum / count : 0
                means[by * columns + bx] = mean
                spreads[by * columns + bx] = count > 0 ? max(0, squares / count - mean * mean).squareRoot() : 0
            }
        }
        return (means, spreads)
    }

    /// The stage: the largest connected area of still, detailed blocks, and its share of the window.
    func stage(_ spreads: [Float]) -> (SlideRect, Double) {
        let columns = settings.columns, rows = settings.rows
        let content = spreads.indices.map { !video[$0] && spreads[$0] > settings.textured }
        var seen = [Bool](repeating: false, count: content.count)
        var best: [Int] = []
        for start in content.indices where content[start] && !seen[start] {
            var component: [Int] = [], queue = [start]
            seen[start] = true
            while let index = queue.popLast() {
                component.append(index)
                let (x, y) = (index % columns, index / columns)
                let gap = settings.stageGap
                for ny in max(0, y - gap)...min(rows - 1, y + gap) {
                    for nx in max(0, x - gap)...min(columns - 1, x + gap) {
                        let next = ny * columns + nx
                        if content[next] && !seen[next] {
                            seen[next] = true
                            queue.append(next)
                        }
                    }
                }
            }
            if component.count > best.count { best = component }
        }
        guard !best.isEmpty else { return (.full, 0) }
        let xs = best.map { $0 % columns }, ys = best.map { $0 / columns }
        let rect = SlideRect(
            x: Double(xs.min()!) / Double(columns), y: Double(ys.min()!) / Double(rows),
            width: Double(xs.max()! - xs.min()! + 1) / Double(columns), height: Double(ys.max()! - ys.min()! + 1) / Double(rows))
        return (rect, rect.area)
    }
}

/// Whether the call window shows someone presenting, from its words (M1.5). Only content someone
/// else shares counts: while you present, your own call window shows a placeholder, not your slides.
public enum ShareState: Sendable, Equatable {
    case othersSharing
    case selfSharing
    case none

    /// What the call apps say while someone else presents: Meet ("Priya is presenting",
    /// "Priya (Presenting)"), Teams ("Priya is sharing", "Priya's screen"), Zoom ("You are viewing
    /// Priya's screen"), in English and German.
    static let others = [
        #"\bis presenting\b"#, #"\(presenting\)"#, #"\bis sharing\b"#, #"\bare presenting\b"#, #"\bpresenting now\b"#,
        #"viewing .{1,60}['’]s? (?:screen|window|content|presentation)"#, #"['’]s? (?:screen|presentation)\b"#,
        #"\bpräsentiert\b"#, #"\bteilt (?:den|seinen|ihren) bildschirm\b"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    /// What they say while you present.
    static let mine = [
        #"\byou['’]re presenting\b"#, #"\byou are presenting\b"#, #"\byou['’]re sharing\b"#, #"\byou are sharing\b"#,
        #"\bstop (?:presenting|sharing)\b"#, #"\bsie präsentieren\b"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    /// From the text read off the whole call window. A line about you ("You're sharing…",
    /// "Alex is sharing their screen" next to it) doesn't make it someone else's share.
    public static func of(windowText text: String) -> ShareState {
        let lines = text.components(separatedBy: .newlines)
        let test = { (patterns: [NSRegularExpression], line: String) in
            patterns.contains { $0.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil }
        }
        let selfSharing = lines.contains { test(mine, $0) }
        let othersLines = lines.filter { test(others, $0) && !test(mine, $0) }
        // While you present, the app also announces your name ("Alex is sharing their screen"):
        // only a share line with no sign of yours on screen is someone else's.
        if !othersLines.isEmpty && !selfSharing { return .othersSharing }
        return selfSharing ? .selfSharing : .none
    }
}

/// The slides of one meeting in order, telling new ones from ones shown again.
public struct SlideTimeline: Sendable {
    public struct Slide: Sendable, Equatable {
        /// 1-based, in order of first appearance; a slide shown again keeps its number.
        public var number: Int
        public var start: Double
        public var hash: UInt64
        /// Set when this showing repeats an earlier slide.
        public var repeats: Int?
    }

    /// dHash distance at or under which two slides are the same.
    public static let sameSlide = 6
    /// Text needed to call a frame shared content rather than a grid of faces.
    public static let minimumText = 40
    /// A sampled frame (content that kept changing) needs more: it may well be video with name labels.
    public static let minimumSampledText = 100

    public private(set) var showings: [Slide] = []
    /// Each slide's first picture, to compare a new one against over the same area.
    private var distinct: [(number: Int, thumb: ScreenThumb, crop: SlideRect)] = []
    /// What's on screen now, until the share ends.
    private var current: (thumb: ScreenThumb, crop: SlideRect)?

    public init() {}

    /// Whether two pictures show the same slide: their dHashes over the area both crops cover
    /// (crops vary with what's moving around the slide) are close.
    public static func same(_ a: ScreenThumb, _ aCrop: SlideRect, _ b: ScreenThumb, _ bCrop: SlideRect) -> Bool {
        let x0 = max(aCrop.x, bCrop.x), y0 = max(aCrop.y, bCrop.y)
        let x1 = min(aCrop.x + aCrop.width, bCrop.x + bCrop.width), y1 = min(aCrop.y + aCrop.height, bCrop.y + bCrop.height)
        guard x1 > x0, y1 > y0 else { return false }
        let shared = SlideRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        // Too little overlap to judge: not the same.
        guard shared.area >= 0.5 * min(aCrop.area, bCrop.area) else { return false }
        return DHash.distance(DHash.hash(a, in: shared), DHash.hash(b, in: shared)) <= sameSlide
    }

    /// The share ended (the call went back to faces): the next showing of any slide is new.
    public mutating func endShowing() {
        current = nil
    }

    /// Whether a kept frame is a slide: the call window must say someone else is presenting (a
    /// camera, a gallery or your own share never counts), and the content must have some text.
    /// You asking for it is enough.
    public static func isShare(_ candidate: SlideCandidate, textLength: Int, share: ShareState) -> Bool {
        if candidate.reason == .manual { return true }
        return share == .othersSharing && textLength >= (candidate.reason == .sampled ? minimumSampledText : 1)
    }

    /// Adds a picture taken at `time` (seconds from the meeting's start). Nil when it's the slide
    /// already showing.
    public mutating func add(_ thumb: ScreenThumb, crop: SlideRect, at time: Double) -> Slide? {
        if let current, Self.same(current.thumb, current.crop, thumb, crop) { return nil }
        current = (thumb, crop)
        let hash = DHash.hash(thumb, in: crop)
        let slide: Slide
        if let earlier = distinct.first(where: { Self.same($0.thumb, $0.crop, thumb, crop) }) {
            slide = Slide(number: earlier.number, start: time, hash: hash, repeats: earlier.number)
        } else {
            slide = Slide(number: distinct.count + 1, start: time, hash: hash, repeats: nil)
            distinct.append((slide.number, thumb, crop))
        }
        showings.append(slide)
        return slide
    }
}
