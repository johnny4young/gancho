import XCTest

/// A fold, a rotation or a window resize swaps the compact home and the split
/// view under whatever the user is doing. A DEBUG-only hook makes landscape a
/// regular width on every simulator, so a rotation stands in for all three.
final class WidthChangeUITests: XCTestCase {
    @MainActor
    func testAnUnsavedEditSurvivesEveryWidthChange() throws {
        let app = try launch(.landscapeLeft)
        defer { finish(app) }
        row("example.com", in: app).tap()
        let draft = try editTitle(appending: "draft", in: app)

        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            try rotate(app, to: orientation)
            let field = app.textFields["detail-title-field"].firstMatch
            try field.requireAppearance(within: 5, "the clip stays open, still being edited")
            XCTAssertEqual(field.value as? String, draft)
        }
    }

    @MainActor
    func testAnOpenSheetAndItsEditSurviveAWidthChange() throws {
        let app = try launch(.portrait)
        defer { finish(app) }
        row("example.com", in: app).tap()
        let draft = try editTitle(appending: "peek", in: app)

        try rotate(app, to: .landscapeLeft)
        let fields = app.textFields.matching(identifier: "detail-title-field")
        try fields.firstMatch.requireAppearance(within: 5, "the sheet stays open")
        XCTAssertEqual(fields.count, 1, "the clip is open once")
        XCTAssertEqual(fields.firstMatch.value as? String, draft)
        XCTAssertTrue(app.buttons["Done"].firstMatch.exists)
    }

    /// The sidebar's filters have no row at a compact width, so they show there
    /// as chips, and history stays in reach without the sidebar.
    @MainActor
    func testASidebarFilterAndTheSearchCarryOverAndCanBeCleared() throws {
        let app = try launch(.landscapeLeft)
        defer { finish(app) }
        let code = app.buttons.matching(
            NSPredicate(format: "identifier == 'sidebar-type-row' AND label BEGINSWITH 'Code'")
        ).firstMatch
        // A phone in landscape starts with the sidebar closed.
        let showSidebar = app.buttons["Show Sidebar"].firstMatch
        if !code.appears(within: 2), showSidebar.exists { showSidebar.tap() }
        try code.requireHittable(within: 5, "the sidebar lists the type groups")
        code.tap()
        XCTAssertTrue(row("example.com", in: app).waitForNonexistence(timeout: 5))

        try rotate(app, to: .portrait)
        XCTAssertTrue(row("greeting", in: app).appears(within: 5), "history stays in reach")
        let chip = app.buttons["filter-chip-group"].firstMatch
        try chip.requireHittable(within: 5, "an active filter is never hidden")
        chip.tap()
        XCTAssertTrue(row("example.com", in: app).appears(within: 5))

        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("greeting")
        XCTAssertTrue(row("example.com", in: app).waitForNonexistence(timeout: 5))
        try rotate(app, to: .landscapeLeft)
        XCTAssertEqual(app.searchFields.firstMatch.value as? String, "greeting")
        XCTAssertFalse(row("example.com", in: app).exists)
    }

    @MainActor
    func testTheListStaysAtTheSameClip() throws {
        let app = try launch(.portrait, extra: ["-seed-home-many"])
        defer { finish(app) }
        for _ in 0..<2 { app.swipeUp() }
        let before = try topLine(in: app)
        XCTAssertGreaterThan(before, 5, "the list must be scrolled first")

        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            try rotate(app, to: orientation)
            let after = try topLine(in: app)
            XCTAssertLessThanOrEqual(abs(after - before), 2, "from \(before) to \(after)")
        }
    }

    /// The number of the first seeded line on screen; rows are numbered from
    /// the newest.
    @MainActor
    private func topLine(in app: XCUIApplication) throws -> Int {
        let lines = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'clip-row' AND label CONTAINS 'Synthetic line'"))
        try lines.firstMatch.requireAppearance(within: 5, "the seeded lines must show")
        let hittable = lines.allElementsBoundByIndex.filter(\.isHittable)
        let numbers = hittable.compactMap {
            $0.label.firstMatch(of: /Synthetic line (\d+)/).flatMap { Int($0.1) }
        }
        return try XCTUnwrap(numbers.min())
    }

    @MainActor
    private func editTitle(appending text: String, in app: XCUIApplication) throws -> String {
        let edit = app.buttons["detail-edit-title"].firstMatch
        try edit.requireHittable(within: 5, "the detail opens")
        edit.tap()
        let field = app.textFields["detail-title-field"].firstMatch
        try field.requireAppearance(within: 5, "the title edits in place")
        field.tap()
        field.typeText(text)
        return try XCTUnwrap(field.value as? String)
    }

    @MainActor
    private func row(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'clip-row' AND label CONTAINS %@", text)
        ).firstMatch
    }

    @MainActor
    private func rotate(_ app: XCUIApplication, to orientation: UIDeviceOrientation) throws {
        XCUIDevice.shared.orientation = orientation
        // Only the split view has a column titled History.
        let history = app.navigationBars["History"].firstMatch
        let settled =
            orientation.isLandscape
            ? history.appears(within: 8) : history.waitForNonexistence(timeout: 8)
        XCTAssertTrue(settled, "the layout must follow the width")
    }

    /// Turned back while the app still runs: once it is gone, the rotation
    /// waits minutes for the Home Screen.
    @MainActor
    private func finish(_ app: XCUIApplication) {
        XCUIDevice.shared.orientation = .portrait
        app.terminate()
    }

    @MainActor
    private func launch(
        _ orientation: UIDeviceOrientation, extra: [String] = []
    ) throws -> XCUIApplication {
        XCUIDevice.shared.orientation = orientation
        let app = XCUIApplication()
        app.launchArguments =
            [
                "-skip-welcome-on-launch", "-use-temp-durable-store", "-seed-home-v4",
                "-ui-test-pasteboard-hints", "link", "-ui-test-width-follows-orientation",
                "-AppleLanguages", "(en)"
            ] + extra
        app.launch()
        try row("greeting", in: app).requireAppearance(within: 10, "the seeded clips must load")
        return app
    }
}
