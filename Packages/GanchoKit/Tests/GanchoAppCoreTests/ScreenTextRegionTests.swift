import CoreGraphics
import Testing

@testable import GanchoAppCore

@Suite("Screen OCR region geometry")
struct ScreenTextRegionTests {
    @Test("Region uses logical points, never Retina pixel multiplication")
    func points() {
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let result = ScreenTextRegion.selection(
            from: CGPoint(x: 100, y: 800), to: CGPoint(x: 400, y: 600), display: display,
            primaryDisplayTop: 900)
        #expect(result == CGRect(x: 100, y: 100, width: 300, height: 200))
    }

    @Test("Negative display coordinates and reversed drag are preserved")
    func secondaryDisplay() {
        let display = CGRect(x: -1920, y: -100, width: 1920, height: 1080)
        let result = ScreenTextRegion.selection(
            from: CGPoint(x: -100, y: 400), to: CGPoint(x: -500, y: 100), display: display,
            primaryDisplayTop: 900)
        #expect(result == CGRect(x: -500, y: 500, width: 400, height: 300))
    }

    @Test("Drag cannot leave its starting display; clicks and tiny regions cancel")
    func confinementAndCancel() {
        let display = CGRect(x: 0, y: 0, width: 100, height: 100)
        #expect(
            ScreenTextRegion.selection(
                from: CGPoint(x: 90, y: 90), to: CGPoint(x: 200, y: 200), display: display,
                primaryDisplayTop: 100) == CGRect(x: 90, y: 0, width: 10, height: 10))
        #expect(
            ScreenTextRegion.selection(
                from: .zero, to: CGPoint(x: 1, y: 1), display: display, primaryDisplayTop: 100)
                == nil)
        #expect(
            ScreenTextRegion.selection(
                from: .zero, to: .zero, display: display, primaryDisplayTop: 100) == nil)
    }

    @Test("Display-local fallback translates global coordinates and scales to pixels")
    func displayLocalCapture() throws {
        let primary = try #require(
            ScreenTextRegion.displayLocalCapture(
                for: CGRect(x: 100, y: 100, width: 300, height: 200),
                displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                scale: 2))
        #expect(primary.sourceRect == CGRect(x: 100, y: 100, width: 300, height: 200))
        #expect(primary.pixelWidth == 600)
        #expect(primary.pixelHeight == 400)

        let secondary = try #require(
            ScreenTextRegion.displayLocalCapture(
                for: CGRect(x: -500, y: 200, width: 400, height: 300),
                displayFrame: CGRect(x: -1920, y: -300, width: 1920, height: 1080),
                scale: 1))
        #expect(secondary.sourceRect == CGRect(x: 1420, y: 500, width: 400, height: 300))
        #expect(secondary.pixelWidth == 400)
        #expect(secondary.pixelHeight == 300)

        let clamped = try #require(
            ScreenTextRegion.displayLocalCapture(
                for: CGRect(x: -100, y: 50, width: 300, height: 200),
                displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                scale: 2))
        #expect(clamped.sourceRect == CGRect(x: 0, y: 50, width: 200, height: 200))
        #expect(clamped.pixelWidth == 400)
        #expect(clamped.pixelHeight == 400)

        #expect(
            ScreenTextRegion.displayLocalCapture(
                for: CGRect(x: 100, y: 100, width: 50, height: 50),
                displayFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
                scale: 2) == nil)
    }
}
