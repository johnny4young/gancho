import XCTest

final class PanelFreshOpenEscapeUITests: XCTestCase {
    private var selectedPredicate: NSPredicate {
        NSPredicate(format: "isSelected == true OR value == %@", "Selected")
    }

    @MainActor
    func testProgressiveEscapeClearsLayersBeforeHidingPanel() throws {
        let app = launchSeededPanel(suitePrefix: "esc")
        defer { app.terminate() }

        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)

        let filterMenu = app.descendants(matching: .any)["panel-filter-menu"].firstMatch
        XCTAssertTrue(filterMenu.appears(within: 5))
        app.selectFilterMenuItem("filter-links", timeout: 5)
        app.selectFilterMenuItem("search-mode-exact", timeout: 5)

        let modeChip = app.buttons["search-mode-chip"].firstMatch
        XCTAssertTrue(modeChip.appears(within: 5))

        search.click()
        guard SynthesizedInput.waitForKeyboardFocus(search, timeout: 5) else {
            throw XCTSkip("the search field never took keyboard focus")
        }
        app.typeText("gancho")
        XCTAssertEqual(search.value as? String, "gancho")

        app.typeKey("/", modifierFlags: .command)
        let shortcuts = app.descendants(matching: .any)["panel-shortcuts"].firstMatch
        XCTAssertTrue(shortcuts.appears(within: 3))

        // 1. Cheat-sheet → 2. Search mode → 3. Query → 4. Filters → 5. Hide panel
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(shortcuts.waitForNonexistence(timeout: 3))
        XCTAssertTrue(search.exists)

        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(
            modeChip.waitForNonexistence(timeout: 3), "Escape must reset search mode to Fuzzy")
        XCTAssertEqual(search.value as? String, "gancho")

        app.typeKey(.escape, modifierFlags: [])
        let clearedQuery = NSPredicate(format: "value == '' OR value == nil")
        XCTAssertEqual(
            XCTWaiter().wait(
                for: [XCTNSPredicateExpectation(predicate: clearedQuery, object: search)],
                timeout: 3),
            .completed, "Escape must clear the typed query before clearing filters")
        XCTAssertTrue(search.exists)

        app.typeKey(.escape, modifierFlags: [])
        let resetMenu = NSPredicate(format: "value == %@", "All types")
        XCTAssertEqual(
            XCTWaiter().wait(
                for: [XCTNSPredicateExpectation(predicate: resetMenu, object: filterMenu)],
                timeout: 3),
            .completed, "Escape must clear active filters")
        XCTAssertTrue(search.exists)

        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(search.waitForNonexistence(timeout: 5))
    }

    @MainActor
    func testReopeningAfterBoardPasteResetsToAll() throws {
        let commandToken = UUID().uuidString
        let app = launchSeededPanel(
            suitePrefix: "reopen", extraArguments: ["-command-nonce", commandToken])
        defer { app.terminate() }

        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))

        let boardAll = app.buttons["board-all"].firstMatch
        let favoritesBoard = app.buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH 'board-' AND label CONTAINS[c] %@", "Favorites")
        ).firstMatch
        let favoriteButton = app.buttons["preview-favorite"].firstMatch
        XCTAssertTrue(boardAll.appears(within: 5))
        XCTAssertTrue(favoritesBoard.appears(within: 5))
        XCTAssertTrue(favoriteButton.appears(within: 5))

        favoriteButton.click()
        assertSelected(favoriteButton, timeout: 5)

        favoritesBoard.click()
        assertSelected(favoritesBoard, timeout: 5)

        let pasteButton = app.buttons["preview-paste"].firstMatch
        XCTAssertTrue(pasteButton.appears(within: 5))
        pasteButton.click()
        XCTAssertTrue(search.waitForNonexistence(timeout: 5), "pasting must hide the panel")

        GanchoUITestCommands.post("openPanel", token: commandToken)
        XCTAssertTrue(search.appears(within: 10))
        assertSelected(
            boardAll, timeout: 5,
            message: "reopening after pasting from a board must return to All clips")
    }

    @MainActor
    func testMenuEntryOpensTheHiddenPanelWithTheShortcutsCard() throws {
        let commandToken = UUID().uuidString
        let app = launchSeededPanel(
            suitePrefix: "shortcuts-menu", extraArguments: ["-command-nonce", commandToken])
        defer { app.terminate() }

        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(search.waitForNonexistence(timeout: 5))

        GanchoUITestCommands.post("keyboardShortcuts", token: commandToken)
        let shortcuts = app.descendants(matching: .any)["panel-shortcuts"].firstMatch
        XCTAssertTrue(shortcuts.appears(within: 10))
        GanchoUITestCommands.post("keyboardShortcuts", token: commandToken)
        XCTAssertFalse(
            shortcuts.waitForNonexistence(timeout: 2), "the entry shows the card, never closes it")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(shortcuts.waitForNonexistence(timeout: 3))
        XCTAssertTrue(search.exists, "Escape closes only the card")
    }

    /// The card's Escape would cancel the edit, so the entry explains itself instead.
    @MainActor
    func testMenuEntryKeepsAnOpenEditAndSaysWhyTheCardIsMissing() throws {
        let commandToken = UUID().uuidString
        let app = launchSeededPanel(
            suitePrefix: "shortcuts-edit", extraArguments: ["-command-nonce", commandToken])
        defer { app.terminate() }

        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        app.typeText("greeting")
        let edit = app.buttons["preview-edit-content"].firstMatch
        XCTAssertTrue(edit.waitForHittable(timeout: 5))
        edit.click()
        let field = app.textViews["preview-content-field"].firstMatch
        XCTAssertTrue(SynthesizedInput.waitForKeyboardFocus(field, timeout: 5))
        app.typeText("draft")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(field.waitForNonexistence(timeout: 5))

        GanchoUITestCommands.post("keyboardShortcuts", token: commandToken)
        XCTAssertTrue(field.appears(within: 10))
        XCTAssertTrue(
            app.descendants(matching: .any)["gancho-toast"].firstMatch.appears(within: 5))
        XCTAssertFalse(app.descendants(matching: .any)["panel-shortcuts"].firstMatch.exists)
        XCTAssertTrue((field.value as? String)?.contains("draft") == true)
    }

    @MainActor
    func testHidingAndReopeningPanelDismissesTransientOverlays() throws {
        let commandToken = UUID().uuidString
        let app = launchSeededPanel(
            suitePrefix: "overlays", extraArguments: ["-command-nonce", commandToken])
        defer { app.terminate() }

        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)

        let shortcutsButton = app.buttons["panel-shortcuts-button"].firstMatch
        XCTAssertTrue(shortcutsButton.appears(within: 5))
        shortcutsButton.click()
        let shortcuts = app.descendants(matching: .any)["panel-shortcuts"].firstMatch
        XCTAssertTrue(shortcuts.appears(within: 5))

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(shortcuts.waitForNonexistence(timeout: 5))

        GanchoUITestCommands.post("openPanel", token: commandToken)
        XCTAssertTrue(search.appears(within: 10))
        XCTAssertFalse(
            shortcuts.exists, "reopening the panel must not keep the shortcuts overlay open")

        app.typeKey("b", modifierFlags: .command)
        let picker = app.descendants(matching: .any)["board-picker"].firstMatch
        XCTAssertTrue(picker.appears(within: 5))

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(picker.waitForNonexistence(timeout: 5))

        GanchoUITestCommands.post("openPanel", token: commandToken)
        XCTAssertTrue(search.appears(within: 10))
        XCTAssertFalse(
            picker.exists, "reopening the panel must not keep the board picker mounted")
    }

    @MainActor
    private func launchSeededPanel(
        suitePrefix: String, extraArguments: [String] = []
    ) -> XCUIApplication {
        continueAfterFailure = false
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-use-temp-durable-store",
            "-seed-visual-library", "-seed-sample-boards", "-force-free-tier",
            "-start-capture-paused", "-opaque-panel-for-ui-test",
            "-place-panel-for-ui-test", "-ui-test-paste-sink", "pasted",
            "-suppress-storage-notice-for-ui-test", "-AppleLanguages", "(en)",
            "-ui-test-defaults-suite",
            "com.johnny4young.gancho.uitests.\(suitePrefix).\(UUID().uuidString)"
        ]
        app.launchArguments += extraArguments
        app.launch()
        app.activate()
        _ = app.wait(for: .runningForeground, timeout: 5)
        return app
    }

    @MainActor
    private func assertSelected(
        _ element: XCUIElement, timeout: TimeInterval, message: String = ""
    ) {
        XCTAssertEqual(
            XCTWaiter().wait(
                for: [
                    XCTNSPredicateExpectation(
                        predicate: selectedPredicate, object: element)
                ],
                timeout: timeout),
            .completed, message)
    }
}
