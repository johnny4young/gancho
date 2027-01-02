import XCTest

/// Clicking outside a card that covers the panel only closes the card.
final class OverlayDismissUITests: XCTestCase {
    /// The first click of a pair dismisses the overlay; the second lands on a row.
    @MainActor
    func testDoubleClickOutsideAnOverlayDoesNotPaste() throws {
        continueAfterFailure = false
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-use-temp-durable-store", "-seed-visual-library",
            "-force-free-tier", "-start-capture-paused",
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-ui-test-paste-sink", "pasted", "-suppress-storage-notice-for-ui-test",
            "-AppleLanguages", "(en)", "-panel-content-width", "720",
            "-panel-content-height", "460", "-ui-test-defaults-suite",
            "com.johnny4young.gancho.uitests.overlay.\(UUID().uuidString)"
        ]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.textFields["search-field"].firstMatch.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        let panel = app.dialogs["history-panel"].firstMatch
        let row = app.descendants(matching: .any).matching(identifier: "clip-row")
            .element(boundBy: 1)
        XCTAssertTrue(row.appears(within: 5))
        // The row's leading end, clear of every centered card.
        let point = panel.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(
                dx: row.frame.minX - panel.frame.minX + 24,
                dy: row.frame.midY - panel.frame.minY))
        for (key, overlay) in [
            ("/", "panel-shortcuts"), ("b", "board-picker"), ("f", "panel-filter-popover")
        ] {
            app.typeKey(key, modifierFlags: .command)
            let card = app.descendants(matching: .any)[overlay].firstMatch
            XCTAssertTrue(card.appears(within: 5), "\(overlay) opens")
            point.doubleClick()
            XCTAssertTrue(card.waitForNonexistence(timeout: 5), "a click outside closes \(overlay)")
            XCTAssertFalse(
                panel.waitForNonexistence(timeout: 2), "dismissing \(overlay) must not paste")
        }
        point.doubleClick()
        XCTAssertTrue(panel.waitForNonexistence(timeout: 5), "a double-click on the row pastes")
    }
}
