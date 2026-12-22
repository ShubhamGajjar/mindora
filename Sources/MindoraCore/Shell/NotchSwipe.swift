import Foundation

/// Two-finger swipes on the notch (N1): a stream of scroll deltas becomes one direction, once per
/// gesture. Directions are the fingers' own, whatever the Natural scrolling setting.
public struct NotchSwipe: Sendable, Equatable {
    public enum Direction: Sendable, Equatable {
        case down, up, left, right
    }

    /// Points the fingers travel before a swipe counts.
    public static let threshold = 36.0

    private var x = 0.0
    private var y = 0.0
    private var fired = false

    public init() {}

    /// Adds one scroll event. `inverted` is the event's `isDirectionInvertedFromDevice` (Natural
    /// scrolling); `began` starts a new gesture. Returns a direction the first time the fingers
    /// pass the threshold, mostly along one axis; nil otherwise and for the rest of the gesture.
    public mutating func add(deltaX: Double, deltaY: Double, inverted: Bool, began: Bool) -> Direction? {
        if began { self = NotchSwipe() }
        guard !fired else { return nil }
        // With Natural scrolling the deltas follow the fingers; without it they're reversed.
        x += inverted ? deltaX : -deltaX
        y += inverted ? deltaY : -deltaY
        let (ax, ay) = (abs(x), abs(y))
        guard max(ax, ay) >= Self.threshold else { return nil }
        // Diagonal: wait until one axis clearly leads.
        guard max(ax, ay) >= 1.5 * min(ax, ay) else { return nil }
        fired = true
        if ay > ax { return y > 0 ? .down : .up }
        return x > 0 ? .right : .left
    }
}
