import XCTest

/// The sticky section header sits over the list, so a row scrolled to the top
/// edge can end up behind it.
final class PanelKeyboardScrollUITests: XCTestCase {
    private static let rowCount = 16

    @MainActor
    func testMovingUpKeepsTheSelectedRowClearOfTheStickyHeader() throws {
        try moveDownAndBackUp(extraArguments: [], render: "Keyboard back at the first row")
    }

    /// Three rows in one date section and five in the next froze the panel's
    /// main thread mid-scroll. The default seed only falls that way on the 11th
    /// of a month (the runs of Nov 11 and Dec 11, 2026), so this pins the split.
    @MainActor
    func testMovingThroughAThreeRowSectionKeepsThePanelResponsive() throws {
        try moveDownAndBackUp(
            extraArguments: ["-seed-panel-short-section"],
            render: "Keyboard back at the first row past a three-row section")
    }

    @MainActor func testProbeBaseline() throws { try probe("baseline") }
    @MainActor func testProbeNoScrollTo() throws { try probe("noscroll") }
    @MainActor func testProbeUnpinned() throws { try probe("unpinned") }
    @MainActor func testProbeNoScroller() throws { try probe("noscroller") }
    @MainActor func testProbeNoScrollPhase() throws { try probe("nophase") }
    @MainActor func testProbeCenterAnchor() throws { try probe("center") }
    @MainActor func testProbeNoPeekMeasure() throws { try probe("nopeekmeasure") }
    @MainActor func testProbeGated() throws { try probe("gated") }
    @MainActor func testProbeGatedNil() throws { try probe("gatednil") }
    @MainActor func testProbeEdges() throws { try probe("edges") }
    @MainActor func testProbeGatedDefaultSeed() throws {
        try moveDownAndBackUp(
            extraArguments: ["-panel-scroll-probe", "gated"], render: "Probe gated default")
    }

    @MainActor
    private func probe(_ variant: String) throws {
        try moveDownAndBackUp(
            extraArguments: [
                "-seed-panel-short-section", "-panel-scroll-probe", variant
            ],
            render: "Probe \(variant)", checkHeaders: variant != "noscroll" && variant != "unpinned")
    }

    @MainActor
    private func moveDownAndBackUp(
        extraArguments: [String], render: String, checkHeaders: Bool = true
    ) throws {
        let app = GanchoUITestApplication()
        app.launchArguments =
            [
                "-open-panel-on-launch", "-use-temp-durable-store",
                "-seed-panel-sections", "-force-free-tier", "-start-capture-paused",
                "-opaque-panel-for-ui-test", "-place-panel-for-ui-test", "-AppleLanguages",
                "(en)", "-suppress-storage-notice-for-ui-test", "-telemetry-consent", "disabled",
                "-panel-content-width", "720", "-panel-content-height", "460",
                "-appearance", "light"
            ] + extraArguments
        app.launch()
        defer { app.terminate() }

        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(row(0, in: app).appears(within: 10))
        search.click()
        guard SynthesizedInput.waitForKeyboardFocus(search, timeout: 2) else {
            throw XCTSkip("the search field must own keyboard focus to send arrow keys")
        }
        try SynthesizedInput.requireForeground(app)
        // Opening selects the first unpinned row, and ↓ wraps past the last one.
        let last = row(Self.rowCount - 1, in: app)
        for _ in 0..<Self.rowCount where !(last.exists && last.isSelected) {
            app.typeKey(.downArrow, modifierFlags: [])
        }
        XCTAssertTrue(last.isSelected, "the arrows never reached the last row")

        for index in stride(from: Self.rowCount - 2, through: 0, by: -1) {
            try SynthesizedInput.requireForeground(app)
            app.typeKey(.upArrow, modifierFlags: [])
            if checkHeaders {
                assertClearOfHeaders(index, in: app)
            } else {
                XCTAssertTrue(row(index, in: app).isSelected, "row \(index)")
            }
        }
        try keepRender(of: "history-panel", in: app, named: render)
    }

    @MainActor
    private func row(_ index: Int, in app: XCUIApplication) -> XCUIElement {
        let label = String(format: "Panel clip %02d", index)
        return app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
    }

    @MainActor
    private func assertClearOfHeaders(
        _ index: Int, in app: XCUIApplication, line: UInt = #line
    ) {
        let selected = row(index, in: app)
        XCTAssertTrue(selected.appears(within: 3), "row \(index)", line: line)
        XCTAssertTrue(selected.isSelected, "row \(index)", line: line)
        let headers = app.descendants(matching: .any).matching(identifier: "panel-section-header")
        var covering: CGRect?
        for _ in 0..<10 {
            let frame = selected.frame.insetBy(dx: 0, dy: 1)
            covering = headers.allElementsBoundByIndex.map(\.frame).first { $0.intersects(frame) }
            if covering == nil { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTFail(
            "row \(index) at \(selected.frame) is under the header at \(String(describing: covering))",
            line: line)
    }
}
