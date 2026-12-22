import ApplicationServices
import Foundation
import MindoraCore

/// S2's "leaf walk" for Chromium contenteditables (M3.3): there, the field answers neither caret
/// method with a caret (its whole frame, or junk), but its `AXStaticText` leaves answer
/// `kAXBoundsForRange` exactly. Find the leaf the caret sits in by matching the text around the
/// caret, and ask it for the character before the caret.
extension AccessibilityContextReader {
    /// Elements visited at most.
    static let leafWalkLimit = 300
    /// Seconds a walk may take (M3.3 review fix: up to 300 elements × 2 Accessibility calls).
    static let leafWalkBudget = 0.025
    /// Characters that must match unless the leaf starts the line or its rest fits what follows.
    static let leafMinimumMatch = 8

    /// The leaf holding the caret and the caret's offset in it (UTF-16 units). A leaf whose start
    /// ends the text before the caret is a candidate; one whose rest also starts the text after it
    /// wins, then the longest match. A match counts only when it's at least `leafMinimumMatch`
    /// characters, or covers the whole last line of the text before the caret, or the leaf's rest
    /// fits the text after it (review fix: two characters let a wrong leaf win on quotes or NBSP).
    static func alignLeaf(texts: [String], before: String, after: String) -> (index: Int, offset: Int)? {
        var best: (index: Int, offset: Int, score: Int)?
        let lastLine = before.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? before
        for (index, text) in texts.enumerated() where !text.isEmpty {
            let characters = Array(text)
            // Only the overlap can match: the last `characters.count` characters of the text before.
            let tail = Array(before.suffix(characters.count))
            var k = 0
            for start in tail.indices where tail[start] == characters[0] {
                let length = tail.count - start
                if tail[start...].elementsEqual(characters[..<length]) {
                    k = length
                    break
                }
            }
            guard k > 0 else { continue }
            let head = String(characters[..<k])
            let rest = String(characters[k...])
            let fitsAfter = rest.isEmpty ? 1 : (after.hasPrefix(rest) || rest.hasPrefix(after) && !after.isEmpty ? 2 : 0)
            let startsLine = head == lastLine && !lastLine.isEmpty
            guard k >= leafMinimumMatch || startsLine || (fitsAfter == 2) || (fitsAfter == 1 && k == characters.count && k >= 3) else {
                continue
            }
            let score = fitsAfter * 10_000 + k
            if score > (best?.score ?? -1) { best = (index, head.utf16.count, score) }
        }
        return best.map { ($0.index, $0.offset) }
    }

    /// The caret from the field's text leaves, or why not.
    /// - Parameter cached: the leaf that held the caret at the last reading of this field, tried
    ///   first so a walk isn't needed on every reading (review fix). The leaf used comes back.
    static func leafCaret(
        _ element: AXUIElement, before: String, after: String, cached: AXUIElement? = nil
    ) -> (attempt: CaretProbeReport.Attempt, leaf: AXUIElement?) {
        let mark = now()
        guard !before.isEmpty else {
            return (CaretProbeReport.Attempt(method: .nativeAdjacent, milliseconds: ms(since: mark), error: "text leaf: nothing before the caret"), nil)
        }
        if let cached, let text = AccessibilityFocus.attribute(cached, kAXValueAttribute) as? String,
            let (_, offset) = alignLeaf(texts: [text], before: before, after: after)
        {
            let attempt = caretAttempt(in: cached, offset: offset, mark: mark)
            if attempt.rect != nil { return (attempt, cached) }
        }
        var leaves: [(element: AXUIElement, text: String)] = []
        var queue = [element]
        var visited = 0
        while !queue.isEmpty, visited < leafWalkLimit, now() - mark < leafWalkBudget {
            let node = queue.removeFirst()
            visited += 1
            let values = AccessibilityFocus.attributes(node, [kAXRoleAttribute, kAXChildrenAttribute])
            if values[0] as? String == kAXStaticTextRole as String,
                let text = AccessibilityFocus.attribute(node, kAXValueAttribute) as? String
            {
                leaves.append((node, text))
                continue
            }
            if let children = values[1] as? [AXUIElement] { queue.append(contentsOf: children) }
        }
        guard let (index, offset) = alignLeaf(texts: leaves.map(\.text), before: before, after: after) else {
            return (CaretProbeReport.Attempt(
                method: .nativeAdjacent, milliseconds: ms(since: mark), error: "text leaf: no match in \(leaves.count) leaves"), nil)
        }
        let leaf = leaves[index].element
        let attempt = caretAttempt(in: leaf, offset: offset, mark: mark)
        return (attempt, attempt.rect != nil ? leaf : nil)
    }

    private static func caretAttempt(in leaf: AXUIElement, offset: Int, mark: Double) -> CaretProbeReport.Attempt {
        let usePrevious = offset > 0
        let (box, error) = bounds(leaf, location: usePrevious ? offset - 1 : 0, length: 1)
        let caret = box.flatMap {
            usable($0) && CaretTrust.isCaretShaped($0, selectionLength: 0)
                ? ScreenRect(x: usePrevious ? $0.maxX : $0.minX, y: $0.y, width: 0, height: $0.height) : nil
        }
        return CaretProbeReport.Attempt(
            method: .nativeAdjacent, rect: caret, milliseconds: ms(since: mark), error: caret == nil ? (error.map(name) ?? "text leaf: no box") : nil,
            note: "text leaf")
    }
}
