import AppKit
import SwiftUI

/// The album art's colours for the hub's player (N3): its strongest hue and a second, different
/// one, lifted so they read on the black notch. Greys, near-black and near-white don't count; art
/// with no real colour gives nil, and the player stays white.
nonisolated struct ArtPalette: Equatable, Sendable {
    /// Hue 0…1, saturation and brightness after lifting.
    struct Tone: Equatable, Sendable {
        var hue: Double
        var saturation: Double
        var brightness: Double
        var color: Color { Color(hue: hue, saturation: saturation, brightness: brightness) }
    }

    var primary: Tone
    var secondary: Tone

    /// From an image: 24×24 samples, weighted by how colourful and how bright each is, bucketed by hue.
    static func from(_ image: CGImage) -> ArtPalette? {
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        var samples: [(h: Double, s: Double, v: Double)] = []
        samples.reserveCapacity(side * side)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let (r, g, b) = (Double(pixels[index]) / 255, Double(pixels[index + 1]) / 255, Double(pixels[index + 2]) / 255)
            samples.append(hsv(r, g, b))
        }
        return from(samples: samples)
    }

    /// The choice itself, on hue/saturation/brightness samples (tested without images).
    static func from(samples: [(h: Double, s: Double, v: Double)]) -> ArtPalette? {
        let buckets = 12
        var weight = [Double](repeating: 0, count: buckets)
        var sums = [(x: Double, y: Double, s: Double, v: Double)](repeating: (0, 0, 0, 0), count: buckets)
        for sample in samples where sample.s > 0.22 && sample.v > 0.18 && !(sample.s < 0.3 && sample.v > 0.92) {
            let w = sample.s * sample.v
            let bucket = min(buckets - 1, Int(sample.h * Double(buckets)))
            weight[bucket] += w
            // Hue averaged as an angle, so reds either side of 0 don't average to cyan.
            sums[bucket].x += cos(sample.h * 2 * .pi) * w
            sums[bucket].y += sin(sample.h * 2 * .pi) * w
            sums[bucket].s += sample.s * w
            sums[bucket].v += sample.v * w
        }
        let total = weight.reduce(0, +)
        // Too little colour to call it colourful: a few tinted pixels in a grey cover.
        guard total > Double(samples.count) * 0.02 else { return nil }
        let ranked = weight.indices.sorted { weight[$0] > weight[$1] }
        let first = ranked[0]
        func tone(_ bucket: Int) -> Tone {
            let w = weight[bucket]
            var hue = atan2(sums[bucket].y, sums[bucket].x) / (2 * .pi)
            if hue < 0 { hue += 1 }
            // Lifted for the black notch: colourful enough to see, bright enough to read.
            return Tone(hue: hue, saturation: min(0.85, max(0.45, sums[bucket].s / w)), brightness: max(0.78, sums[bucket].v / w))
        }
        let primary = tone(first)
        // A second hue at least two buckets away with a fair share of the colour; else a lighter primary.
        let second = ranked.dropFirst().first { bucket in
            let gap = min(abs(bucket - first), buckets - abs(bucket - first))
            return gap >= 2 && weight[bucket] > weight[first] * 0.15
        }
        let secondary = second.map(tone) ?? Tone(hue: primary.hue, saturation: primary.saturation * 0.55, brightness: 1)
        return ArtPalette(primary: primary, secondary: secondary)
    }

    static func hsv(_ r: Double, _ g: Double, _ b: Double) -> (h: Double, s: Double, v: Double) {
        let high = max(r, g, b), low = min(r, g, b), range = high - low
        guard range > 0 else { return (0, 0, high) }
        var h: Double
        switch high {
        case r: h = (g - b) / range
        case g: h = (b - r) / range + 2
        default: h = (r - g) / range + 4
        }
        h /= 6
        if h < 0 { h += 1 }
        return (h, high > 0 ? range / high : 0, high)
    }
}

extension Color {
    /// "#RRGGBB" (a calendar's colour, N3); nil for anything else.
    nonisolated init?(hex: String) {
        var text = hex.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        self.init(
            .sRGB, red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255, opacity: 1)
    }
}
