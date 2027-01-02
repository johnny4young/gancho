import Foundation

/// Tells a double-click on a row from one that began on something above it.
/// The click that dismisses an overlay counts as the first of a pair, so the
/// second reaches the row below already reported as a double-click.
public struct DoubleClickOrigin<ID: Equatable & Sendable>: Sendable {
    private var first: (id: ID, time: TimeInterval)?

    public init() {}

    /// Records a click on `id` and returns whether it completes a pair that began
    /// there. Times are mouse-up times, so a slow second press gets a second `interval`.
    public mutating func completesDoubleClick(
        on id: ID, clickCount: Int, at time: TimeInterval, interval: TimeInterval
    ) -> Bool {
        defer { first = clickCount == 1 ? (id, time) : nil }
        guard clickCount == 2, let first, first.id == id else { return false }
        return time - first.time <= interval * 2
    }
}
