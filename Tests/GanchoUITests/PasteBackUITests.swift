import XCTest

/// The shared paste sequence, driven from the real panel. The app runs with a
/// paste sink (`-ui-test-paste-sink`), so these tests never replace the
/// developer's clipboard or post ⌘V into another app, and they choose the
/// Accessibility answer instead of inheriting whatever this Mac has granted.
final class PasteBackUITests: XCTestCase {
    /// Names the host's Privacy & Security entry; this bundle cannot import the package.
    static var copyOnlyNotice: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let entry =
            switch (version.majorVersion, version.minorVersion) {
            case (..<27, _): "Accessibility"
            case (27, ..<3): "Device Control and Data Access"
            default: "System & App Protection Override"
            }
        return "Copied — enable \(entry) to paste directly"
    }

    @MainActor
    private func launchSeededPanel(pasteSink answer: String) -> XCUIApplication {
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch",
            "-force-ephemeral-store", "-seed-sample-clips",
            "-ui-test-paste-sink", answer,
            "-AppleLanguages", "(en)"
        ]
        app.launch()
        return app
    }

    @MainActor
    func testPanelOpensOnlyAfterAllSampleCapturesAreReady() {
        let app = launchSeededPanel(pasteSink: "copied-only")
        defer { app.terminate() }
        XCTAssertTrue(app.textFields["search-field"].appears(within: 10))
        let rows = app.descendants(matching: .any).matching(identifier: "clip-row")
        XCTAssertEqual(rows.count, 3, "opening the panel must await the complete sample fixture")
        for expected in ["seed alpha", "seed.example", "seed beta"] {
            XCTAssertTrue(
                rows.matching(NSPredicate(format: "label CONTAINS %@", expected)).firstMatch.exists)
        }
    }

    @MainActor
    func testSingleClickSelectsAnotherRowWithoutPasting() throws {
        let app = launchSeededPanel(pasteSink: "copied-only")
        defer { app.terminate() }
        let row = app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(NSPredicate(format: "label CONTAINS %@", "seed alpha")).firstMatch
        XCTAssertTrue(row.appears(within: 10))
        try SynthesizedInput.requireForeground(app)
        guard row.isHittable else { throw XCTSkip("seeded row is not reachable on this runner") }
        XCTAssertFalse(row.isSelected)
        row.click()
        XCTAssertTrue(row.isSelected)
        // A wrong paste shows its notice and closes the panel asynchronously.
        let toast = app.descendants(matching: .any)["gancho-toast"].firstMatch
        XCTAssertFalse(toast.appears(within: 2), "a single click must not paste")
        XCTAssertTrue(app.descendants(matching: .any)["history-panel"].firstMatch.exists)
    }

    /// Double-clicks the first seeded row, a plain paste, and returns the panel.
    /// The panel is asserted on screen first: without that, its disappearance
    /// afterwards would prove nothing.
    @MainActor
    private func pasteFirstRow(in app: XCUIApplication) throws -> XCUIElement {
        try SynthesizedInput.requireForeground(app)
        let row = app.descendants(matching: .any).matching(identifier: "clip-row").firstMatch
        guard row.waitForHittable(timeout: 10) else {
            throw XCTSkip("seeded panel row is not reachable on this runner")
        }
        // NSPanel is exposed as a Dialog rather than a Window on macOS 26.
        let panel = app.descendants(matching: .any)["history-panel"].firstMatch
        XCTAssertTrue(panel.exists, "the panel must be on screen before the paste")
        row.doubleClick()
        return panel
    }

    @MainActor
    func testCopyOnlyPasteHidesThePanelAndOffersAccessibility() throws {
        let app = launchSeededPanel(pasteSink: "copied-only")
        defer { app.terminate() }
        let panel = try pasteFirstRow(in: app)

        XCTAssertTrue(
            panel.waitForNonexistence(timeout: 5),
            "pasting must hide the panel so focus can return to the target app")
        let toast = app.descendants(matching: .any)["gancho-toast"].firstMatch
        XCTAssertTrue(toast.appears(within: 5))
        XCTAssertTrue(app.staticTexts[Self.copyOnlyNotice].exists)
        // The Enable action is offered but deliberately NOT clicked: it opens
        // System Settings.
        XCTAssertTrue(app.buttons["toast-action"].firstMatch.exists)

        let toastPanel = app.descendants(matching: .any)["gancho-toast-panel"].firstMatch
        XCTAssertTrue(toastPanel.exists)
        try keepRender(of: "gancho-toast-panel", in: app, named: "macOS copy-only paste notice")
    }

    @MainActor
    func testPostedPasteHidesThePanelWithoutTheAccessibilityNotice() throws {
        let app = launchSeededPanel(pasteSink: "pasted")
        defer { app.terminate() }
        let panel = try pasteFirstRow(in: app)

        XCTAssertTrue(panel.waitForNonexistence(timeout: 5))
        XCTAssertFalse(
            app.staticTexts[Self.copyOnlyNotice].appears(within: 2),
            "a posted paste has nothing to warn about")
    }
}
