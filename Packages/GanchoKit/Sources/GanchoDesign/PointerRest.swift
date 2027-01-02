import CoreGraphics

/// Tells a pointer that moved from a row that scrolled under it. Scrolling
/// reports a hover for every row that passes under a resting pointer, and only
/// a real move may take the highlight from the keyboard.
public struct PointerRest: Sendable, Equatable {
    private var location: CGPoint

    public init(at location: CGPoint) {
        self.location = location
    }

    /// True when the pointer left where it last rested, which becomes its rest.
    public mutating func moved(to location: CGPoint) -> Bool {
        guard location != self.location else { return false }
        self.location = location
        return true
    }
}
