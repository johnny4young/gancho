import XCTest

final class PeekDockUITests: XCTestCase {
    @MainActor
    func testLinkKeepsExactURLAndDockInsideCompactPanel() throws {
        let app = launchPanel()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        search.click()
        search.typeText("Synthetic link")
        let url = app.staticTexts["peek-link-url"].firstMatch
        XCTAssertTrue(url.appears(within: 5))
        let expected = "https://www.example.com:8443/a%2Fb?q=a%26b#section-2"
        XCTAssertTrue(url.label == expected || url.value as? String == expected)
        let panel = app.dialogs["history-panel"].firstMatch
        let dock = app.descendants(matching: .any)["peek-dock"].firstMatch
        XCTAssertTrue(panel.frame.contains(dock.frame))
        XCTAssertTrue(
            dock.buttons["preview-paste"].firstMatch.isHittable, "Paste must be a native button")
        let edit = app.buttons["preview-edit-content"].firstMatch
        XCTAssertTrue(edit.appears(within: 5))
        // A short peek can leave Edit under the dock; scroll it clear first.
        let hero = app.descendants(matching: .any)["peek-hero"].firstMatch
        for _ in 0..<3 where edit.frame.maxY > dock.frame.minY {
            hero.scroll(byDeltaX: 0, deltaY: -200)
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }
        XCTAssertLessThanOrEqual(edit.frame.maxY, dock.frame.minY)
        edit.click()
        let editor = app.textViews["preview-content-field"].firstMatch
        XCTAssertTrue(editor.appears(within: 5))
        XCTAssertEqual(editor.value as? String, expected)
        XCTAssertTrue(app.buttons["preview-cancel-content"].firstMatch.isHittable)
        XCTAssertTrue(panel.frame.contains(dock.frame), "Editing must not push the dock offscreen")
        app.buttons["preview-cancel-content"].firstMatch.click()
        try keepRender(of: "history-panel", in: app, named: "Compact peek — complete URL and dock")
        verifyDockVerbs(["preview-paste-plain", "preview-pin", "preview-board"], in: app)
    }

    /// Every verb is in the action panel, whether or not a narrow dock folded
    /// it. Opens Actions, so it runs last.
    @MainActor
    private func verifyDockVerbs(_ ids: [String], in app: XCUIApplication) {
        let dock = app.descendants(matching: .any)["peek-dock"].firstMatch
        XCTAssertTrue(dock.buttons["preview-paste"].firstMatch.isHittable)
        let actions = dock.buttons["transform-button"].firstMatch
        XCTAssertTrue(actions.isHittable, "the dock always offers Actions")
        XCTAssertEqual(actions.value as? String, "⌘K")
        actions.click()
        XCTAssertTrue(app.buttons["action-row-paste"].firstMatch.appears(within: 5))
        for id in ids {
            let row = Self.actionRow(for: id)
            XCTAssertTrue(app.buttons[row].firstMatch.exists, "\(row) must be in Actions")
        }
        XCTAssertTrue(app.buttons["action-row-delete"].firstMatch.exists)
        XCTAssertTrue(
            app.descendants(matching: .any)["action-panel-footer"].firstMatch.exists)
    }

    /// The action panel's row for a dock verb.
    private static func actionRow(for dockID: String) -> String {
        "action-row-" + (dockID.hasPrefix("preview-") ? String(dockID.dropFirst(8)) : dockID)
    }

    /// The Pin verb, from the row or from Actions. Opens Actions, so it runs last.
    @MainActor
    private func pinVerb(in app: XCUIApplication) -> XCUIElement {
        let pin = app.buttons["preview-pin"].firstMatch
        guard !pin.exists else { return pin }
        app.buttons["transform-button"].firstMatch.click()
        return app.buttons["action-row-pin"].firstMatch
    }

    @MainActor
    func testDevActionsLiveInTheTransformList() throws {
        let app = launchPanel()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        search.click()
        search.typeText("Synthetic link")
        XCTAssertTrue(app.staticTexts["peek-link-url"].firstMatch.appears(within: 5))
        XCTAssertFalse(app.buttons["peek-more-actions"].firstMatch.exists)
        let transform = app.buttons["transform-button"].firstMatch
        XCTAssertTrue(transform.appears(within: 5))
        transform.click()
        let filter = app.textFields["transform-filter"].firstMatch
        XCTAssertTrue(filter.appears(within: 5))
        filter.typeText("parse")
        let parse = app.buttons["transform-row-dev-parseURL"].firstMatch
        XCTAssertTrue(parse.appears(within: 5), "the link's own actions are in the list")
        XCTAssertFalse(
            app.buttons["transform-row-text-uppercase"].firstMatch.exists, "filtered out")
        parse.click()
        XCTAssertTrue(
            app.descendants(matching: .any)["transform-pipeline"].firstMatch
                .appears(within: 5), "a row opens the before / after")
        XCTAssertTrue(app.buttons["preview-paste"].firstMatch.isHittable, "Paste stays first")
    }

    /// The pointer takes the highlight when it moves onto a row. At rest it leaves
    /// the keyboard's highlight alone, even while the list scrolls under it.
    @MainActor
    func testActionPanelHighlightFollowsThePointer() throws {
        continueAfterFailure = false
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-use-temp-durable-store",
            "-seed-clip-editing", "-force-free-tier", "-start-capture-paused",
            "-AppleLanguages", "(en)", "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-suppress-storage-notice-for-ui-test",
            "-ui-test-defaults-suite", "com.johnny4young.gancho.uitests.peek.\(UUID().uuidString)",
            "-ui-test-paste-sink", "copy-only"
        ]
        app.launch()
        defer { app.terminate() }
        app.activate()
        let row = app.descendants(matching: .any).matching(identifier: "clip-row").firstMatch
        XCTAssertTrue(row.appears(within: 10))
        try SynthesizedInput.requireForeground(app)
        row.click()
        app.typeKey("k", modifierFlags: .command)
        let pin = app.buttons["action-row-pin"].firstMatch
        XCTAssertTrue(pin.appears(within: 5))
        XCTAssertFalse(pin.isSelected, "the highlight starts on the first row")
        let filter = app.textFields["transform-filter"].firstMatch
        XCTAssertTrue(SynthesizedInput.waitForKeyboardFocus(filter, timeout: 3))

        pin.hover()
        let selected = NSPredicate(format: "isSelected == true")
        let followed = XCTNSPredicateExpectation(predicate: selected, object: pin)
        XCTAssertEqual(XCTWaiter.wait(for: [followed], timeout: 5), .completed)

        try SynthesizedInput.requireForeground(app)
        XCTAssertTrue(SynthesizedInput.waitForKeyboardFocus(filter, timeout: 3))
        app.typeKey(.downArrow, modifierFlags: [])
        let left = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isSelected == false"), object: pin)
        XCTAssertEqual(
            XCTWaiter.wait(for: [left], timeout: 5), .completed,
            "a resting pointer leaves the keyboard's highlight alone")

        // Scrolling reports a hover for each row that passes under the pointer.
        let board = app.buttons["action-row-board"].firstMatch
        XCTAssertTrue(board.isSelected)
        let top = pin.frame.minY
        pin.scroll(byDeltaX: 0, deltaY: -90)
        let scrolled = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in pin.frame.minY < top - 31 }, object: pin)
        XCTAssertEqual(XCTWaiter.wait(for: [scrolled], timeout: 5), .completed)
        XCTAssertTrue(board.isSelected, "a row scrolled under the pointer does not take it")
    }

    /// ⌘K and ⌘T open the action panel over the peek while a transform runs:
    /// clip verbs still run, new transforms wait, esc closes it.
    @MainActor
    func testActionPanelOpensWhileATransformRuns() throws {
        continueAfterFailure = false
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-use-temp-durable-store",
            "-seed-clip-editing", "-force-free-tier", "-start-capture-paused",
            "-AppleLanguages", "(en)", "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-suppress-storage-notice-for-ui-test",
            "-ui-test-defaults-suite", "com.johnny4young.gancho.uitests.peek.\(UUID().uuidString)",
            "-ui-test-installed-translation", "-ui-test-stalled-translation",
            "-ui-test-paste-sink", "copy-only"
        ]
        app.launch()
        defer { app.terminate() }
        app.activate()
        let row = app.descendants(matching: .any).matching(identifier: "clip-row").firstMatch
        XCTAssertTrue(row.appears(within: 10))
        try SynthesizedInput.requireForeground(app)
        row.click()
        let panel = app.descendants(matching: .any)["transform-popover"].firstMatch
        let transform = app.buttons["transform-button"].firstMatch
        XCTAssertTrue(transform.appears(within: 5))
        transform.click()
        XCTAssertTrue(panel.appears(within: 5))
        // The row starts below the fold, where a click could miss it.
        let filter = app.textFields["transform-filter"].firstMatch
        filter.typeText("Spanish")
        let spanish = app.buttons["transform-row-translate-es"].firstMatch
        XCTAssertTrue(spanish.appears(within: 5))
        spanish.click()
        XCTAssertTrue(panel.waitForNonexistence(timeout: 5), "running a row closes the panel")
        XCTAssertTrue(
            app.descendants(matching: .any)["peek-thinking"].firstMatch.appears(within: 5))

        app.typeKey("k", modifierFlags: .command)
        XCTAssertTrue(panel.appears(within: 5), "⌘K opens the panel while a transform runs")
        XCTAssertTrue(
            SynthesizedInput.waitForKeyboardFocus(filter, timeout: 3),
            "typing filters the panel at once")
        let pin = app.buttons["action-row-pin"].firstMatch
        XCTAssertTrue(pin.isEnabled, "clip verbs stay runnable")
        XCTAssertFalse(spanish.isEnabled, "a new transform waits for the running one")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(panel.waitForNonexistence(timeout: 5), "esc closes the panel")
        XCTAssertTrue(
            app.staticTexts["panel-hint-pick"].firstMatch.waitForNonexistence(timeout: 3),
            "action-panel footer hints clear when it closes")
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.waitForHittable(timeout: 3), "esc closes only the action panel")
        XCTAssertTrue(
            SynthesizedInput.waitForKeyboardFocus(search, timeout: 3),
            "the keyboard goes back to the search field")
        // The panel is modal, so the peek behind it reads only once it closes.
        XCTAssertTrue(
            app.descendants(matching: .any)["peek-thinking"].firstMatch.exists,
            "opening the panel leaves the transform running")

        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(panel.appears(within: 5), "⌘T stays an alias")
        XCTAssertEqual(pin.label, "Pin")
        pin.click()
        XCTAssertTrue(panel.waitForNonexistence(timeout: 5))
        app.typeKey("k", modifierFlags: .command)
        XCTAssertTrue(panel.appears(within: 5))
        XCTAssertTrue(waitForLabel("Unpin", pin), "the verb ran while the transform was thinking")
    }

    /// The Actions list is where a pointer user finds the ⌘/ cheat-sheet.
    @MainActor
    func testActionsListOpensTheShortcutsCard() throws {
        let app = launchPanel()
        defer { app.terminate() }
        XCTAssertTrue(app.textFields["search-field"].firstMatch.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        app.typeKey("k", modifierFlags: .command)
        let shortcuts = app.buttons["action-row-shortcuts"].firstMatch
        XCTAssertTrue(shortcuts.appears(within: 5), "Actions lists Keyboard shortcuts")
        // The row starts below the fold of a compact panel, where a click would miss it.
        app.typeText("Keyboard")
        XCTAssertTrue(app.buttons["action-row-paste"].waitForNonexistence(timeout: 3))
        shortcuts.click()
        XCTAssertTrue(
            app.descendants(matching: .any)["panel-shortcuts"].firstMatch.appears(within: 3),
            "the row opens the cheat-sheet")
        XCTAssertTrue(
            app.descendants(matching: .any)["transform-popover"].firstMatch
                .waitForNonexistence(timeout: 3), "the action panel closes behind it")
    }

    /// The pin commits off the main actor and the label follows the reloaded clip,
    /// so a slow runner needs a wait, not a single read.
    @MainActor
    private func waitForLabel(_ label: String, _ element: XCUIElement) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", label), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: 30) == .completed
    }

    @MainActor
    func testPeekShortcutsRefreshBoardMembershipWithoutChangingSelection() throws {
        let app = launchPanel()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        search.click()
        search.typeText("Synthetic link")
        XCTAssertTrue(app.staticTexts["peek-link-url"].firstMatch.appears(within: 5))
        try SynthesizedInput.requireForeground(app)
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey("p", modifierFlags: .command)
        app.typeKey("b", modifierFlags: .command)
        let picker = app.textFields["board-picker-filter"].firstMatch
        XCTAssertTrue(picker.appears(within: 5))
        XCTAssertTrue(SynthesizedInput.waitForKeyboardFocus(picker, timeout: 5))
        picker.typeText("Seed board 1")
        let board = app.descendants(matching: .any)["board-picker-board-row"].firstMatch
        XCTAssertTrue(board.appears(within: 5))
        board.click()
        let selected = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == 'Selected'"), object: board)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed)
        picker.click()
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(picker.waitForNonexistence(timeout: 5))
        let chip = app.descendants(matching: .any).matching(
            NSPredicate(
                format:
                    "identifier BEGINSWITH 'peek-board-' AND (label CONTAINS[c] %@ OR value CONTAINS[c] %@)",
                "Seed board 1", "Seed board 1"
            )
        ).firstMatch
        XCTAssertTrue(
            chip.appears(within: 5), "The selected clip must refresh its boards")
        try keepRender(of: "history-panel", in: app, named: "Peek — live board membership")
        let unpin = pinVerb(in: app)
        XCTAssertTrue(unpin.appears(within: 5))
        XCTAssertTrue(unpin.wait(for: \.label, toEqual: "Unpin", timeout: 5))
    }

    @MainActor
    func testPeekShortcutsIgnoreCapsLock() throws {
        let app = launchPanel()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        search.click()
        search.typeText("Synthetic link")
        XCTAssertTrue(app.staticTexts["peek-link-url"].firstMatch.appears(within: 5))
        try SynthesizedInput.requireForeground(app)
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey("p", modifierFlags: [.command, .capsLock])
        let unpin = pinVerb(in: app)
        XCTAssertTrue(unpin.appears(within: 5))
        XCTAssertTrue(unpin.wait(for: \.label, toEqual: "Unpin", timeout: 5))
    }

    @MainActor
    func testReturnPastesFromPeekWithoutWritingTheClipboard() throws {
        let app = launchPanel()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        search.click()
        search.typeText("Synthetic link")
        XCTAssertTrue(app.staticTexts["peek-link-url"].firstMatch.appears(within: 5))
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.dialogs["history-panel"].firstMatch.waitForNonexistence(timeout: 5))
    }

    @MainActor
    func testCodePreviewRetainsReadableHeight() throws {
        let app = launchPanel()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        search.click()
        search.typeText("Example")
        let preview = app.staticTexts["preview-content"].firstMatch
        XCTAssertTrue(preview.appears(within: 5))
        XCTAssertTrue(preview.isHittable, "The nested preview must remain readable")
        XCTAssertGreaterThan(preview.frame.height, 10)
        let panel = app.dialogs["history-panel"].firstMatch
        XCTAssertTrue(
            panel.frame.contains(app.descendants(matching: .any)["peek-dock"].firstMatch.frame))
        try keepRender(of: "history-panel", in: app, named: "Compact peek — code preview and dock")
    }

    @MainActor
    func testPrivateModeMasksTheSelectedHeroAndTitle() throws {
        let nonce = UUID().uuidString
        let app = launchPanel(extraArguments: ["-command-nonce", nonce])
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        search.click()
        search.typeText("Synthetic link")
        let url = app.staticTexts["peek-link-url"].firstMatch
        XCTAssertTrue(url.appears(within: 5))
        GanchoUITestCommands.post("togglePrivateMode", token: nonce)
        let hero = app.descendants(matching: .any)["peek-private-mode"].firstMatch
        XCTAssertTrue(hero.appears(within: 5))
        XCTAssertTrue(
            app.staticTexts["Pasting still works; only new copies are skipped."].firstMatch.exists)
        XCTAssertFalse(url.exists)
        let title = app.staticTexts["preview-title"].firstMatch
        XCTAssertFalse(title.label.contains("Synthetic link"))
        XCTAssertFalse((title.value as? String ?? "").contains("Synthetic link"))
        XCTAssertFalse(app.buttons["preview-edit-content"].firstMatch.exists)
        GanchoUITestCommands.post("togglePrivateMode", token: nonce)
        XCTAssertTrue(url.appears(within: 5))
    }

    @MainActor
    func testImageDockRemainsReachableInDarkCompactPanel() throws {
        let app = launchPanel(extraArguments: ["-appearance", "dark"])
        defer { app.terminate() }
        app.selectFilterMenuItem("filter-images", timeout: 15)
        let landscape = app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(
                NSPredicate(format: "label BEGINSWITH 'image,' AND NOT (label CONTAINS %@)", "•••")
            ).firstMatch
        XCTAssertTrue(landscape.appears(within: 5))
        landscape.click()
        let title = app.staticTexts["preview-title"].firstMatch
        let named = XCTNSPredicateExpectation(
            predicate: NSPredicate(
                format: "label == %@ OR value == %@", "Synthetic landscape", "Synthetic landscape"),
            object: title)
        XCTAssertEqual(XCTWaiter.wait(for: [named], timeout: 5), .completed)
        let dock = app.descendants(matching: .any)["peek-dock"].firstMatch
        let panel = app.dialogs["history-panel"].firstMatch
        XCTAssertTrue(dock.appears(within: 5))
        XCTAssertTrue(panel.frame.contains(dock.frame))
        try keepRender(
            of: "history-panel", in: app, named: "Compact dark peek — image and its dock")
        verifyDockVerbs(
            ["preview-paste-plain", "image-copy-text", "preview-pin", "preview-board"], in: app)
    }

    @MainActor
    func testSensitiveImageDoesNotRevealItsTitleInPeek() throws {
        let app = launchPanel()
        defer { app.terminate() }
        app.selectFilterMenuItem("filter-images", timeout: 15)
        let masked = app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(NSPredicate(format: "label CONTAINS %@", "•••")).firstMatch
        XCTAssertTrue(masked.appears(within: 5))
        masked.click()
        XCTAssertTrue(app.staticTexts["peek-masked"].firstMatch.appears(within: 5))
        let title = app.staticTexts["preview-title"].firstMatch
        XCTAssertFalse(title.label.contains("Hidden fixture title"))
        XCTAssertFalse((title.value as? String ?? "").contains("Hidden fixture title"))
        XCTAssertFalse(app.buttons["preview-edit-title"].firstMatch.exists)
        XCTAssertFalse(app.buttons["image-copy-text"].firstMatch.exists)
    }

    @MainActor
    private func launchPanel(extraArguments: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-use-temp-durable-store",
            "-seed-visual-library", "-seed-peek-link", "-seed-sample-boards", "-force-free-tier",
            "-start-capture-paused",
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-ui-test-paste-sink", "pasted",
            "-suppress-storage-notice-for-ui-test", "-AppleLanguages", "(en)",
            "-panel-content-width", "720", "-panel-content-height", "460", "-panel-text-size",
            "large",
            "-ui-test-defaults-suite", "com.johnny4young.gancho.uitests.peek.\(UUID().uuidString)"
        ]
        app.launchArguments += extraArguments
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        return app
    }
}
