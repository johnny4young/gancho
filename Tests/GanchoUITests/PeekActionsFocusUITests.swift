import XCTest

/// Actions closes when the person takes the keyboard elsewhere, not before.
final class PeekActionsFocusUITests: XCTestCase {
    @MainActor
    func testActionsCloseOnceTheKeyboardGoesElsewhere() throws {
        let app = launchPanel()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        let rows = app.descendants(matching: .any).matching(identifier: "clip-row")
        XCTAssertTrue(rows.element(boundBy: 1).appears(within: 5))
        // Actions is modal, so what is behind it can only be clicked by position.
        let searchPoint = point(of: search, in: app)
        let rowPoint = point(of: rows.element(boundBy: 1), in: app)

        let actions = try openActions(in: app)
        searchPoint.click()
        XCTAssertTrue(actions.waitForNonexistence(timeout: 5), "a click in search closes Actions")
        XCTAssertTrue(SynthesizedInput.waitForKeyboardFocus(search, timeout: 5))

        // With text, Tab would reach the filter's own clear button.
        _ = try openActions(in: app)
        app.typeText("p")
        app.typeKey(.tab, modifierFlags: [])
        XCTAssertTrue(actions.waitForNonexistence(timeout: 5), "Tab out of the filter closes it")

        _ = try openActions(in: app)
        rowPoint.click()
        XCTAssertTrue(actions.waitForNonexistence(timeout: 5), "another clip closes Actions")
        XCTAssertTrue(app.dialogs["history-panel"].firstMatch.exists, "the panel stays open")
    }

    @MainActor
    func testActionsCloseOnAClickThatMovesNoFocusAndOnEscape() throws {
        let app = launchPanel()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        let panel = app.dialogs["history-panel"].firstMatch
        let footer = panel.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: panel.frame.width / 2, dy: panel.frame.height - 14))

        let actions = try openActions(in: app)
        footer.click()
        XCTAssertTrue(actions.waitForNonexistence(timeout: 5), "a click in the footer closes it")
        XCTAssertTrue(SynthesizedInput.waitForKeyboardFocus(search, timeout: 5))

        _ = try openActions(in: app)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(actions.waitForNonexistence(timeout: 5), "Escape closes Actions")
        XCTAssertTrue(panel.exists, "Escape keeps the panel")
    }

    @MainActor
    func testClickOutsideActionsOpenedFromThePeekSendsTypingToSearch() throws {
        let app = launchPanel()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        let rows = app.descendants(matching: .any).matching(identifier: "clip-row")
        XCTAssertTrue(rows.element(boundBy: 1).appears(within: 5))
        let count = rows.count

        for target in [point(of: search, in: app), point(of: rows.element(boundBy: 1), in: app)] {
            // The peek has the keyboard, so Actions would hand it back there.
            app.typeKey(.rightArrow, modifierFlags: [])
            let actions = try openActions(in: app)
            target.click()
            XCTAssertTrue(actions.waitForNonexistence(timeout: 5))
            app.typeText("zq")
            XCTAssertEqual(search.value as? String, "zq", "typing reaches search")
            app.typeKey(.escape, modifierFlags: [])
            XCTAssertTrue(rows.element(boundBy: count - 1).appears(within: 5), "no clip is gone")
        }
    }

    @MainActor
    func testReturnInActionsPastesTheClip() throws {
        let app = launchPanel()
        defer { app.terminate() }
        XCTAssertTrue(app.textFields["search-field"].firstMatch.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        _ = try openActions(in: app)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.dialogs["history-panel"].firstMatch.waitForNonexistence(timeout: 5))
    }

    /// The card takes the keyboard from the peek, whose Delete removes the clip.
    @MainActor
    func testShortcutsCardOpenedFromThePeekNeverDeletesTheClip() throws {
        let app = launchPanel()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey("/", modifierFlags: .command)
        let card = app.descendants(matching: .any)["panel-shortcuts"].firstMatch
        XCTAssertTrue(card.appears(within: 3))
        app.typeKey(.tab, modifierFlags: [])
        app.typeKey(.delete, modifierFlags: [])
        XCTAssertFalse(
            app.descendants(matching: .any)["gancho-toast"].firstMatch.appears(within: 2),
            "Delete must not reach the clip behind the card")
        let lastRow = card.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Show this list'")).firstMatch
        XCTAssertGreaterThan(lastRow.frame.maxY, card.frame.maxY, "the list starts at its top")
        app.typeKey(.end, modifierFlags: [])
        XCTAssertTrue(lastRow.waitForHittable(timeout: 5))
        XCTAssertLessThanOrEqual(lastRow.frame.maxY, card.frame.maxY, "End shows the last row")

        // No wait in between: a card reopened while it fades out must start over too.
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey("/", modifierFlags: .command)
        XCTAssertTrue(card.appears(within: 3))
        let firstRow = card.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Open Gancho panel'")).firstMatch
        XCTAssertTrue(firstRow.waitForHittable(timeout: 5), "the card reopens at its top")
        XCTAssertGreaterThanOrEqual(firstRow.frame.minY, card.frame.minY)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(card.waitForNonexistence(timeout: 3))
        app.typeText("q")
        XCTAssertEqual(search.value as? String, "q")
    }

    @MainActor
    private func launchPanel() -> XCUIApplication {
        continueAfterFailure = false
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-force-ephemeral-store", "-seed-sample-clips",
            "-force-free-tier", "-start-capture-paused", "-AppleLanguages", "(en)",
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-suppress-storage-notice-for-ui-test", "-ui-test-paste-sink", "pasted"
        ]
        app.launch()
        app.activate()
        return app
    }

    @MainActor
    private func openActions(in app: XCUIApplication) throws -> XCUIElement {
        app.typeKey("k", modifierFlags: .command)
        let actions = app.descendants(matching: .any)["transform-popover"].firstMatch
        XCTAssertTrue(actions.appears(within: 5))
        XCTAssertTrue(
            SynthesizedInput.waitForKeyboardFocus(
                app.textFields["transform-filter"].firstMatch, timeout: 5),
            "the filter takes the keyboard")
        return actions
    }

    @MainActor
    private func point(of element: XCUIElement, in app: XCUIApplication) -> XCUICoordinate {
        let panel = app.dialogs["history-panel"].firstMatch
        return panel.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(
                dx: element.frame.midX - panel.frame.minX,
                dy: element.frame.midY - panel.frame.minY))
    }
}
