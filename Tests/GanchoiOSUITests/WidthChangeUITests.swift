import XCTest

/// A fold or a window resize swaps the compact home and the split view under
/// whatever the user is doing. A DEBUG-only hook makes landscape a regular size
/// on every simulator, so a rotation stands in for both.
final class WidthChangeUITests: XCTestCase {
    @MainActor
    func testAnUnsavedEditSurvivesEveryWidthChange() throws {
        let app = try launch(.landscapeLeft)
        defer { finish(app) }
        row("greeting", in: app).tap()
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
        let link = row("example.com", in: app)
        try link.requireAppearance(within: 10, "the link must load")
        link.tap()
        let draft = try editTitle(appending: "peek", in: app)

        try rotate(app, to: .landscapeLeft)
        let fields = app.textFields.matching(identifier: "detail-title-field")
        try fields.firstMatch.requireAppearance(within: 5, "the sheet stays open")
        XCTAssertEqual(fields.count, 1, "the clip is open once")
        XCTAssertEqual(fields.firstMatch.value as? String, draft)
        XCTAssertTrue(app.buttons["Done"].firstMatch.exists)
    }

    @MainActor
    func testAPhoneInLandscapeKeepsTheStack() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "iPhone only")
        let app = try launch(
            .portrait, extra: ["-ui-test-wide-landscape"], widthFollowsOrientation: false)
        defer { finish(app) }
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertFalse(app.buttons["Show Sidebar"].firstMatch.appears(within: 3))
        try row("greeting", in: app).requireAppearance(within: 5, "the stack keeps its list")
    }

    @MainActor
    func testAFullScreenImageAndItsTextSurviveAWidthChange() throws {
        let app = try launch(.landscapeLeft, extra: ["-seed-image-text"])
        defer { finish(app) }
        // An image row reads its format, not its title.
        let image = row("PNG", in: app)
        try image.requireAppearance(within: 10, "the seeded image must load")
        image.tap()
        let region = app.descendants(matching: .any)["detail-ocr-region-1"].firstMatch
        try region.requireAppearance(within: 60, "the image's text is read")

        // Beside the text, where no line takes the tap.
        region.coordinate(withNormalizedOffset: CGVector(dx: 2.2, dy: 0.5)).tap()
        let done = app.buttons["Done"].firstMatch
        try done.requireAppearance(within: 5, "the image opens full screen")
        XCUIDevice.shared.orientation = .portrait
        try done.requireHittable(within: 5, "the image stays full screen")
        done.tap()
        XCTAssertTrue(region.appears(within: 30), "the clip is still open behind it")

        try rotate(app, to: .landscapeLeft)
        XCTAssertTrue(region.appears(within: 30), "its text stays")
    }

    @MainActor
    func testAClipThatLeavesTheListStaysOpen() throws {
        let app = try launch(.landscapeLeft)
        defer { finish(app) }
        let search = app.searchFields.firstMatch
        try search.requireHittable(within: 5, "the history can be searched")
        search.tap()
        search.typeText("greeting\n")
        let greeting = row("greeting", in: app)
        XCTAssertTrue(row("example.com", in: app).waitForNonexistence(timeout: 5))
        try greeting.requireHittable(within: 5, "the search finds the clip")
        greeting.tap()

        try rotate(app, to: .portrait)
        let edit = app.buttons["detail-edit-content"].firstMatch
        try edit.requireHittable(within: 5, "the clip stays open")
        edit.tap()
        let field = app.textViews["detail-content-field"].firstMatch
        try field.requireAppearance(within: 5, "its text can be edited")
        field.tap()
        field.typeKey("a", modifierFlags: .command)
        field.typeText("salute")
        app.buttons["detail-save-content"].firstMatch.tap()
        try app.staticTexts["salute"].firstMatch.requireAppearance(
            within: 5, "the clip stays open once the search no longer finds it")

        try rotate(app, to: .landscapeLeft)
        try app.staticTexts["salute"].firstMatch.requireAppearance(
            within: 5, "and across the next change")
    }

    /// The sidebar lists type groups, not single kinds.
    @MainActor
    func testAKindPickedInTheStackCanBeClearedInTheSplitView() throws {
        let app = try launch(.portrait)
        defer { finish(app) }
        app.descendants(matching: .any)["history-filter-menu"].firstMatch.tap()
        let code = app.buttons.matching(NSPredicate(format: "label ==[c] 'code'")).firstMatch
        try code.requireAppearance(within: 5, "the menu lists the kinds")
        code.tap()
        XCTAssertTrue(row("onboarding", in: app).waitForNonexistence(timeout: 5))

        try rotate(app, to: .landscapeLeft)
        let chip = app.buttons["filter-chip-kind"].firstMatch
        try chip.requireHittable(within: 5, "an active filter is never hidden")
        chip.tap()
        XCTAssertTrue(row("onboarding", in: app).appears(within: 5))
    }

    /// The sidebar's filters have no row at a compact width, so they show there
    /// as chips, and history stays in reach without the sidebar.
    @MainActor
    func testASidebarFilterAndTheSearchCarryOverAndCanBeCleared() throws {
        let app = try launch(.portrait)
        defer { finish(app) }
        try rotate(app, to: .landscapeLeft)
        let code = app.buttons.matching(
            NSPredicate(format: "identifier == 'sidebar-type-row' AND label BEGINSWITH 'Code'")
        ).firstMatch
        // A phone in landscape starts with the sidebar closed. The detail under
        // the history has the same button, out of reach.
        let showSidebar = app.navigationBars["History"].buttons["Show Sidebar"].firstMatch
        if !code.appears(within: 2) {
            try showSidebar.requireHittable(within: 8, "the sidebar can be opened")
            showSidebar.tap()
        }
        let sidebarList = app.collectionViews["Sidebar"].firstMatch
        try sidebarList.requireAppearance(within: 5, "the sidebar opens")
        // The smallest phones load only the boards and the first type.
        for _ in 0..<3 where !(code.exists && code.isHittable) {
            sidebarList.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.65)).press(
                forDuration: 0.05,
                thenDragTo: sidebarList.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.6, dy: 0.25)))
        }
        try code.requireHittable(within: 5, "the sidebar lists the type groups")
        code.tap()
        XCTAssertTrue(row("onboarding", in: app).waitForNonexistence(timeout: 5))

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

    // The hinge is in the SDK from Xcode 27 on.
    #if compiler(>=6.4)
        @MainActor
        func testUnfoldingKeepsHistoryAndTheOpenClipInReach() throws {
            guard let hinge = XCUIDevice.shared.hinge else {
                throw XCTSkip("needs a device that folds")
            }
            hinge.angle = 0
            let app = try launch(.portrait, widthFollowsOrientation: false)
            defer {
                finish(app)
                hinge.angle = 0
            }
            let greeting = row("greeting", in: app)
            hinge.angle = .pi
            let sidebar = app.buttons["Show Sidebar"].firstMatch
            try sidebar.requireAppearance(within: 8, "the open display gets the split view")
            try greeting.requireHittable(within: 5, "history shows while no clip is open")

            // Landscape for the closed phone is upright for the open one.
            XCUIDevice.shared.orientation = .landscapeLeft
            try greeting.requireHittable(within: 5, "history shows in the narrow orientation too")
            greeting.tap()
            let edit = app.buttons["detail-edit-title"].firstMatch
            try edit.requireHittable(within: 5, "the clip is not under the history")
            try sidebar.requireHittable(within: 5, "history can be brought back")
            sidebar.tap()
            let link = row("example.com", in: app)
            try link.requireHittable(within: 5, "history opens over the clip")
            link.tap()
            XCTAssertTrue(link.waitForNonexistence(timeout: 5), "history gives way to the new clip")
            try edit.requireHittable(within: 5, "the new clip is not under the history")
            sidebar.tap()
            try link.requireHittable(within: 5, "history opens again")
            link.tap()
            XCTAssertTrue(link.waitForNonexistence(timeout: 5), "the open clip counts as a pick")

            XCUIDevice.shared.orientation = .portrait
            try greeting.requireHittable(within: 5, "history is back beside the clip")
            XCTAssertTrue(edit.isHittable)
            greeting.tap()
            let title = app.staticTexts.matching(
                NSPredicate(format: "identifier == 'detail-title' AND label CONTAINS 'Swift'")
            ).firstMatch
            try title.requireAppearance(within: 5, "the picked clip shows")
            XCTAssertTrue(greeting.isHittable, "the wide screen keeps the history beside it")

            hinge.angle = 0
            XCTAssertTrue(
                sidebar.waitForNonexistence(timeout: 8), "the closed phone has one column")
            try edit.requireHittable(within: 5, "the clip stays open")
        }
    #endif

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
        // The field can report its value before the last letters arrive.
        let typed = app.textFields.matching(
            NSPredicate(format: "identifier == 'detail-title-field' AND value CONTAINS %@", text)
        ).firstMatch
        try typed.requireAppearance(within: 5, "the title takes the whole text")
        return try XCTUnwrap(typed.value as? String)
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
        // Only the split view has a sidebar.
        let sidebar = app.buttons.matching(
            NSPredicate(format: "label IN {'Show Sidebar', 'Hide Sidebar'}")
        ).firstMatch
        let settled =
            orientation.isLandscape
            ? sidebar.appears(within: 8) : sidebar.waitForNonexistence(timeout: 8)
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
        _ orientation: UIDeviceOrientation, extra: [String] = [],
        widthFollowsOrientation: Bool = true
    ) throws -> XCUIApplication {
        XCUIDevice.shared.orientation = orientation
        let app = XCUIApplication()
        app.launchArguments =
            [
                "-skip-welcome-on-launch", "-use-temp-durable-store", "-seed-home-v4",
                "-ui-test-pasteboard-hints", "link", "-AppleLanguages", "(en)"
            ] + extra
        if widthFollowsOrientation {
            app.launchArguments.append("-ui-test-width-follows-orientation")
        }
        app.launch()
        try row("greeting", in: app).requireAppearance(within: 10, "the seeded clips must load")
        return app
    }
}
