import CoreGraphics
import Foundation
import SwiftUI

/// Turns SVG path data into a SwiftUI `Path`. It covers what the mark's layers use: move, line,
/// horizontal and vertical lines, circular arcs and close, absolute or relative. Elliptical arcs
/// and curves aren't needed and throw, so a changed SVG fails loudly instead of drawing wrong.
nonisolated enum SVGPath {
    enum ParseError: Error, Equatable {
        case unsupportedCommand(Character)
        case expectedNumber(at: Int)
        case ellipticalArc
    }

    static func parse(_ data: String) throws -> Path {
        var scanner = Scanner(data)
        var path = Path()
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        var command: Character?

        while scanner.skipSeparators(), !scanner.isAtEnd {
            if let letter = scanner.letter() {
                command = letter
            } else if command == nil {
                throw ParseError.expectedNumber(at: scanner.offset)
            }
            guard let op = command else { break }
            let relative = op.isLowercase
            func point(_ x: Double, _ y: Double) -> CGPoint {
                relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
            }
            switch op.uppercased().first {
            case "M":
                current = point(try scanner.number(), try scanner.number())
                subpathStart = current
                path.move(to: current)
                command = relative ? "l" : "L"  // Further pairs after a move are lines.
            case "L":
                current = point(try scanner.number(), try scanner.number())
                path.addLine(to: current)
            case "H":
                let x = try scanner.number()
                current = CGPoint(x: relative ? current.x + x : x, y: current.y)
                path.addLine(to: current)
            case "V":
                let y = try scanner.number()
                current = CGPoint(x: current.x, y: relative ? current.y + y : y)
                path.addLine(to: current)
            case "A":
                let rx = try scanner.number(), ry = try scanner.number()
                _ = try scanner.number()  // x-axis rotation: meaningless for a circle.
                let largeArc = try scanner.number() != 0, sweep = try scanner.number() != 0
                let end = point(try scanner.number(), try scanner.number())
                guard abs(rx - ry) < 0.001 else { throw ParseError.ellipticalArc }
                addArc(to: &path, from: current, to: end, radius: rx, largeArc: largeArc, sweep: sweep)
                current = end
            case "Z":
                path.closeSubpath()
                current = subpathStart
            default:
                throw ParseError.unsupportedCommand(op)
            }
        }
        return path
    }

    /// SVG's endpoint arc, as a centre and angles (SVG 1.1, appendix F.6.5, for a circle).
    static func addArc(to path: inout Path, from start: CGPoint, to end: CGPoint, radius: Double, largeArc: Bool, sweep: Bool) {
        guard radius > 0, start != end else {
            path.addLine(to: end)
            return
        }
        let x1 = (start.x - end.x) / 2, y1 = (start.y - end.y) / 2
        var r = radius
        let lambda = (x1 * x1 + y1 * y1) / (r * r)
        if lambda > 1 { r *= lambda.squareRoot() }
        let numerator = max(0, r * r * r * r - r * r * y1 * y1 - r * r * x1 * x1)
        let denominator = r * r * y1 * y1 + r * r * x1 * x1
        var coefficient = (numerator / denominator).squareRoot()
        if largeArc == sweep { coefficient = -coefficient }
        let cx1 = coefficient * y1, cy1 = -coefficient * x1
        let center = CGPoint(x: cx1 + (start.x + end.x) / 2, y: cy1 + (start.y + end.y) / 2)
        let startAngle = atan2((y1 - cy1) / r, (x1 - cx1) / r)
        let endAngle = atan2((-y1 - cy1) / r, (-x1 - cx1) / r)
        var delta = endAngle - startAngle
        if !sweep, delta > 0 { delta -= 2 * .pi }
        if sweep, delta < 0 { delta += 2 * .pi }
        // In SVG's y-down space a positive angle turns clockwise on screen, as `sweep` means.
        path.addRelativeArc(center: center, radius: r, startAngle: .radians(startAngle), delta: .radians(delta))
    }

    struct Scanner {
        let characters: [Character]
        var offset = 0

        init(_ text: String) { characters = Array(text) }

        var isAtEnd: Bool { offset >= characters.count }

        /// Skips spaces and commas; returns true so it can sit in a `while` condition.
        mutating func skipSeparators() -> Bool {
            while offset < characters.count, characters[offset] == "," || characters[offset].isWhitespace { offset += 1 }
            return true
        }

        mutating func letter() -> Character? {
            _ = skipSeparators()
            guard offset < characters.count, characters[offset].isLetter, characters[offset] != "e", characters[offset] != "E"
            else { return nil }
            defer { offset += 1 }
            return characters[offset]
        }

        mutating func number() throws -> Double {
            _ = skipSeparators()
            let begin = offset
            if offset < characters.count, characters[offset] == "-" || characters[offset] == "+" { offset += 1 }
            var seenDot = false, seenExponent = false
            while offset < characters.count {
                let c = characters[offset]
                if c.isNumber {
                    offset += 1
                } else if c == ".", !seenDot, !seenExponent {
                    seenDot = true
                    offset += 1
                } else if c == "e" || c == "E", !seenExponent {
                    seenExponent = true
                    offset += 1
                    if offset < characters.count, characters[offset] == "-" || characters[offset] == "+" { offset += 1 }
                } else {
                    break
                }
            }
            guard let value = Double(String(characters[begin..<offset])) else { throw ParseError.expectedNumber(at: begin) }
            return value
        }
    }
}
