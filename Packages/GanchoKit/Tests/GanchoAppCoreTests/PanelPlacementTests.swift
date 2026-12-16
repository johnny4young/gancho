import CoreGraphics
import Testing

@testable import GanchoAppCore

@Suite("PanelPlacement — atCursor screen clamping")
struct PanelPlacementTests {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let panelSize = CGSize(width: 864, height: 540)

    private func assertInside(_ origin: CGPoint, size: CGSize, visible: CGRect) {
        #expect(origin.x >= visible.minX)
        #expect(origin.x + size.width <= visible.maxX)
        #expect(origin.y >= visible.minY)
        #expect(origin.y + size.height <= visible.maxY)
    }

    @Test("Clamps atCursor panel inside visibleFrame at all four corners")
    func clampsAtAllFourCorners() {
        let topLeft = PanelPlacement.clampedAtCursorOrigin(
            cursor: CGPoint(x: 10, y: 890), panelSize: panelSize, visibleFrame: screen)
        #expect(topLeft == CGPoint(x: 0, y: 350))
        assertInside(topLeft, size: panelSize, visible: screen)

        let topRight = PanelPlacement.clampedAtCursorOrigin(
            cursor: CGPoint(x: 1430, y: 890), panelSize: panelSize, visibleFrame: screen)
        #expect(topRight == CGPoint(x: 576, y: 350))
        assertInside(topRight, size: panelSize, visible: screen)

        let bottomLeft = PanelPlacement.clampedAtCursorOrigin(
            cursor: CGPoint(x: 10, y: 20), panelSize: panelSize, visibleFrame: screen)
        #expect(bottomLeft == CGPoint(x: 0, y: 20))
        assertInside(bottomLeft, size: panelSize, visible: screen)

        let bottomRight = PanelPlacement.clampedAtCursorOrigin(
            cursor: CGPoint(x: 1430, y: 20), panelSize: panelSize, visibleFrame: screen)
        #expect(bottomRight == CGPoint(x: 576, y: 20))
        assertInside(bottomRight, size: panelSize, visible: screen)
    }

    @Test("Flips above cursor near bottom and clamps cleanly on negative multi-display frames")
    func negativeMultiDisplayCoordinates() {
        let negativeDisplay = CGRect(x: -1920, y: -1080, width: 1920, height: 1080)

        let bottomLeft = PanelPlacement.clampedAtCursorOrigin(
            cursor: CGPoint(x: -1900, y: -1050), panelSize: panelSize,
            visibleFrame: negativeDisplay)
        #expect(bottomLeft == CGPoint(x: -1920, y: -1050))
        assertInside(bottomLeft, size: panelSize, visible: negativeDisplay)

        let topRight = PanelPlacement.clampedAtCursorOrigin(
            cursor: CGPoint(x: -10, y: -20), panelSize: panelSize, visibleFrame: negativeDisplay)
        #expect(topRight == CGPoint(x: -864, y: -560))
        assertInside(topRight, size: panelSize, visible: negativeDisplay)

        let midLow = PanelPlacement.clampedAtCursorOrigin(
            cursor: CGPoint(x: -960, y: -700), panelSize: panelSize, visibleFrame: negativeDisplay)
        assertInside(midLow, size: panelSize, visible: negativeDisplay)
    }
}
