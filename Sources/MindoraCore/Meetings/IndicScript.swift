import Foundation

/// Script conversions between Indic writing systems (M1.3). The live multilingual model writes
/// Gujarati speech phonetically in Devanagari (its vocabulary has no Gujarati letters); the two
/// scripts sit in parallel Unicode blocks, so it converts letter for letter.
public enum IndicScript {
    /// Devanagari letters rewritten in Gujarati script; everything else is left as it is.
    public static func gujarati(fromDevanagari text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            scalars.append(contentsOf: gujarati(scalar))
        }
        return String(scalars)
    }

    private static func gujarati(_ scalar: Unicode.Scalar) -> [Unicode.Scalar] {
        let value = scalar.value
        guard (0x0900...0x097F).contains(value) else { return [scalar] }
        // Letters Gujarati has no own form for.
        switch value {
        case 0x0964, 0x0965: return [scalar]  // The dandas are shared.
        case 0x093C: return []  // A separate nukta: Gujarati writes the plain letter (ज़ → જ).
        case 0x0929: return [Unicode.Scalar(0x0AA8)!]  // ऩ → ન
        case 0x0931: return [Unicode.Scalar(0x0AB0)!]  // ऱ → ર
        case 0x0934: return [Unicode.Scalar(0x0AB3)!]  // ऴ → ળ
        case 0x0958...0x095F:
            // क़ ख़ ग़ ज़ ड़ ढ़ फ़ य़: Gujarati writes the plain letter.
            let plain: [UInt32] = [0x0A95, 0x0A96, 0x0A97, 0x0A9C, 0x0AA1, 0x0AA2, 0x0AAB, 0x0AAF]
            return [Unicode.Scalar(plain[Int(value - 0x0958)])!]
        default:
            let target = value + 0x180
            if isAssignedGujarati(target), let mapped = Unicode.Scalar(target) { return [mapped] }
            return [scalar]
        }
    }

    private static func isAssignedGujarati(_ value: UInt32) -> Bool {
        let ranges: [ClosedRange<UInt32>] = [
            0x0A81...0x0A83, 0x0A85...0x0A8D, 0x0A8F...0x0A91, 0x0A93...0x0AA8, 0x0AAA...0x0AB0,
            0x0AB2...0x0AB3, 0x0AB5...0x0AB9, 0x0ABC...0x0AC5, 0x0AC7...0x0AC9, 0x0ACB...0x0ACD,
            0x0AD0...0x0AD0, 0x0AE0...0x0AE3, 0x0AE6...0x0AF1,
        ]
        return ranges.contains { $0.contains(value) }
    }
}
