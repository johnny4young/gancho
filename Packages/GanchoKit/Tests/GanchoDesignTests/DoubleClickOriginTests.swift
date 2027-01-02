import Testing

@testable import GanchoDesign

@Suite("DoubleClickOrigin — a pair counts only where it began")
struct DoubleClickOriginTests {
    @Test("Both clicks on one row are a double-click, once")
    func pairOnOneRow() {
        var origin = DoubleClickOrigin<Int>()
        let first = origin.completesDoubleClick(on: 1, clickCount: 1, at: 10, interval: 0.5)
        let second = origin.completesDoubleClick(on: 1, clickCount: 2, at: 10.6, interval: 0.5)
        let third = origin.completesDoubleClick(on: 1, clickCount: 3, at: 10.8, interval: 0.5)
        #expect(!first)
        #expect(second)
        #expect(!third)
    }

    @Test("A second click whose first landed above the row is not a double-click")
    func firstClickElsewhere() {
        var origin = DoubleClickOrigin<Int>()
        let second = origin.completesDoubleClick(on: 1, clickCount: 2, at: 10, interval: 0.5)
        #expect(!second)
    }

    @Test("A click on another row, or an earlier one on this row, does not count")
    func otherFirstClick() {
        var origin = DoubleClickOrigin<Int>()
        _ = origin.completesDoubleClick(on: 1, clickCount: 1, at: 10, interval: 0.5)
        let otherRow = origin.completesDoubleClick(on: 2, clickCount: 2, at: 10.2, interval: 0.5)
        _ = origin.completesDoubleClick(on: 1, clickCount: 1, at: 20, interval: 0.5)
        let stale = origin.completesDoubleClick(on: 1, clickCount: 2, at: 25, interval: 0.5)
        #expect(!otherRow)
        #expect(!stale)
    }
}
