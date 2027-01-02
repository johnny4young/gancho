import CoreGraphics
import Testing

@testable import GanchoDesign

@Suite("PointerRest — only a real move takes the highlight")
struct PointerRestTests {
    @Test("A row that scrolls under a resting pointer is not a move")
    func resting() {
        var rest = PointerRest(at: CGPoint(x: 40, y: 80))
        let first = rest.moved(to: CGPoint(x: 40, y: 80))
        let second = rest.moved(to: CGPoint(x: 40, y: 80))
        #expect(!first)
        #expect(!second)
    }

    @Test("A move counts once, then that spot is the rest")
    func moving() {
        var rest = PointerRest(at: CGPoint(x: 40, y: 80))
        let moved = rest.moved(to: CGPoint(x: 41, y: 80))
        let stayed = rest.moved(to: CGPoint(x: 41, y: 80))
        let back = rest.moved(to: CGPoint(x: 40, y: 80))
        #expect(moved)
        #expect(!stayed)
        #expect(back)
    }
}
