import XCTest

final class DetachedPeekUITests: XCTestCase {
    @MainActor
    func testPopOutFromTransformHeaderPreservesPipelineAndSupportsLiveActions() throws {
        let nonce = UUID().uuidString
        let app = launchPanel(nonce: nonce)

        let codeRow = app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "code,")).firstMatch
        XCTAssertTrue(codeRow.appears(within: 15))
        codeRow.click()

        let transform = app.buttons["transform-button"].firstMatch
        XCTAssertTrue(transform.appears(within: 5))
        transform.click()

        // Base64 of this clip reads as a password, so the secret gate would hide Pop out.
        let uppercase = app.buttons["transform-row-text-uppercase"].firstMatch
        XCTAssertTrue(uppercase.appears(within: 5))
        uppercase.click()

        let panel = app.dialogs["history-panel"].firstMatch
        let popOut = panel.buttons["transform-pop-out"].firstMatch
        XCTAssertTrue(popOut.appears(within: 5))
        popOut.click()

        XCTAssertTrue(panel.waitForNonexistence(timeout: 5), "popping out hides the quick panel")
        let detached = detachedWindow(in: app)
        XCTAssertTrue(detached.appears(within: 5))
        XCTAssertTrue(
            detached.descendants(matching: .any)["transform-pipeline"].firstMatch.appears(
                within: 3),
            "detached window preserves the active transform pipeline")
        XCTAssertTrue(
            detached.descendants(matching: .any)["transform-after"].firstMatch.exists)

        let copyResult = detached.buttons["transform-copy-result"].firstMatch
        XCTAssertTrue(copyResult.appears(within: 3))
        copyResult.click()
        XCTAssertTrue(detached.exists)

        let pasteButton = detached.buttons["preview-paste"].firstMatch
        XCTAssertTrue(pasteButton.appears(within: 3))
        pasteButton.click()
        XCTAssertTrue(detached.exists, "pasting from detached window keeps it open")

        try verifyPinToggleAndActionPanel(in: detached, app: app)

        // Quick panel invocations remain independent and never duplicate the window.
        GanchoUITestCommands.post("openPanel", token: nonce)
        XCTAssertTrue(panel.appears(within: 5))
        XCTAssertTrue(detached.exists)
        XCTAssertTrue(codeRow.appears(within: 5))
        codeRow.click()
        let peekPopOut = panel.buttons["peek-pop-out"].firstMatch
        XCTAssertTrue(peekPopOut.appears(within: 5))
        peekPopOut.click()
        XCTAssertTrue(panel.waitForNonexistence(timeout: 5))
        XCTAssertEqual(detachedWindows(in: app).count, 1)

        try SynthesizedInput.requireForeground(app)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(detached.waitForNonexistence(timeout: 5))
    }

    @MainActor
    private func verifyPinToggleAndActionPanel(
        in detached: XCUIElement, app: XCUIApplication
    ) throws {
        let pinToggle = detached.buttons["detached-peek-pin-toggle"].firstMatch
        XCTAssertTrue(pinToggle.appears(within: 3))
        XCTAssertEqual(pinToggle.value as? String, "On")
        pinToggle.click()
        XCTAssertTrue(waitForValue("Off", of: pinToggle))
        pinToggle.click()
        XCTAssertTrue(waitForValue("On", of: pinToggle))

        let detachedActions = detached.buttons["transform-button"].firstMatch
        XCTAssertTrue(detachedActions.appears(within: 3))
        detachedActions.click()
        XCTAssertTrue(detached.buttons["action-row-copy"].firstMatch.appears(within: 3))
        XCTAssertFalse(detached.buttons["action-row-pop-out"].firstMatch.exists)
        try SynthesizedInput.requireForeground(app)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(
            detached.descendants(matching: .any)["transform-popover"].firstMatch
                .waitForNonexistence(timeout: 3))
        XCTAssertTrue(
            detached.exists, "Escape on action popover must not close the detached window")
    }

    @MainActor
    func testDetachedWindowFollowsThePanelTextSize() throws {
        let small = try poppedOutKindLabelSize(zoomKey: "-", steps: 1, textSize: "small")
        let large = try poppedOutKindLabelSize(zoomKey: "=", steps: 2, textSize: "large")
        XCTAssertGreaterThan(
            large.height, small.height, "the detached peek reads the panel's own store")
    }

    /// Zooms the panel, which writes its launch suite, then pops out the peek.
    @MainActor
    private func poppedOutKindLabelSize(
        zoomKey: String, steps: Int, textSize: String
    ) throws -> CGSize {
        let app = launchPanel(nonce: UUID().uuidString)
        defer { app.terminate() }
        let panel = app.dialogs["history-panel"].firstMatch
        XCTAssertTrue(panel.buttons["peek-pop-out"].firstMatch.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        for _ in 0..<steps { app.typeKey(zoomKey, modifierFlags: .command) }
        XCTAssertTrue(waitForValue(textSize, of: panel))
        app.typeKey("o", modifierFlags: .command)
        let kind = detachedWindow(in: app).descendants(matching: .any)["peek-kind"].firstMatch
        XCTAssertTrue(kind.appears(within: 5))
        return kind.frame.size
    }

    @MainActor
    func testPopOutViaShortcutAndCloseWithCmdW() throws {
        let app = launchPanel(nonce: UUID().uuidString)

        let panel = app.dialogs["history-panel"].firstMatch
        XCTAssertTrue(panel.buttons["peek-pop-out"].firstMatch.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        app.typeKey("o", modifierFlags: .command)

        XCTAssertTrue(panel.waitForNonexistence(timeout: 5))
        let detached = detachedWindow(in: app)
        XCTAssertTrue(detached.appears(within: 5))
        XCTAssertTrue(detached.buttons["preview-copy"].firstMatch.appears(within: 3))
        detached.buttons["preview-copy"].firstMatch.click()
        XCTAssertTrue(detached.exists)

        try SynthesizedInput.requireForeground(app)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(detached.waitForNonexistence(timeout: 5))
    }

    @MainActor
    func testCmdWKeepsDetachedWindowWhileEditingInline() throws {
        let (app, detached) = try popOutFromPeekHeader(nonce: UUID().uuidString)
        let edit = detached.buttons["preview-edit-content"].firstMatch
        XCTAssertTrue(edit.appears(within: 5))
        edit.click()
        XCTAssertTrue(detached.textViews["preview-content-field"].firstMatch.appears(within: 3))

        try SynthesizedInput.requireForeground(app)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertFalse(detached.waitForNonexistence(timeout: 2), "⌘W must not drop an open edit")

        detached.buttons["preview-cancel-content"].firstMatch.click()
        try SynthesizedInput.requireForeground(app)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(detached.waitForNonexistence(timeout: 5))
    }

    @MainActor
    func testRecipeSheetStaysInDetachedWindowUntilPreviewsHide() throws {
        let nonce = UUID().uuidString
        let (app, detached) = try popOutFromPeekHeader(nonce: nonce)
        let actions = detached.buttons["transform-button"].firstMatch
        XCTAssertTrue(actions.appears(within: 3))
        actions.click()
        let recipes = detached.buttons["transform-row-recipes"].firstMatch
        XCTAssertTrue(recipes.appears(within: 3))
        recipes.click()

        let sheet = app.descendants(matching: .any)["text-recipe-review"].firstMatch
        XCTAssertTrue(sheet.appears(within: 5))
        XCTAssertFalse(
            sheet.waitForNonexistence(timeout: 2), "the hidden quick panel must not dismiss it")

        GanchoUITestCommands.post("togglePrivateMode", token: nonce)
        XCTAssertTrue(sheet.waitForNonexistence(timeout: 5))
    }

    @MainActor
    private func popOutFromPeekHeader(
        nonce: String
    ) throws -> (XCUIApplication, XCUIElement) {
        let app = launchPanel(nonce: nonce)
        let popOut = app.dialogs["history-panel"].firstMatch.buttons["peek-pop-out"].firstMatch
        XCTAssertTrue(popOut.appears(within: 15))
        popOut.click()
        let detached = detachedWindow(in: app)
        XCTAssertTrue(detached.appears(within: 5))
        return (app, detached)
    }

    @MainActor
    func testPrivateModeMasksDetachedWindowAndRestoresAfter() throws {
        let nonce = UUID().uuidString
        let app = launchPanel(nonce: nonce)

        let panel = app.dialogs["history-panel"].firstMatch
        let popOut = panel.buttons["peek-pop-out"].firstMatch
        XCTAssertTrue(popOut.appears(within: 15))
        popOut.click()

        let detached = detachedWindow(in: app)
        XCTAssertTrue(detached.appears(within: 5))
        XCTAssertFalse(
            detached.descendants(matching: .any)["peek-private-mode"].firstMatch.exists)

        GanchoUITestCommands.post("togglePrivateMode", token: nonce)
        XCTAssertTrue(
            detached.descendants(matching: .any)["peek-private-mode"].firstMatch
                .appears(within: 5))
        XCTAssertFalse(detached.title.contains("let greeting"))
        XCTAssertFalse(detached.descendants(matching: .any)["preview-content"].firstMatch.exists)
        XCTAssertFalse(detached.descendants(matching: .any)["transform-after"].firstMatch.exists)

        GanchoUITestCommands.post("togglePrivateMode", token: nonce)
        XCTAssertTrue(
            detached.descendants(matching: .any)["peek-private-mode"].firstMatch
                .waitForNonexistence(timeout: 5))
    }

    @MainActor
    private func waitForValue(_ value: String, of element: XCUIElement) -> Bool {
        if element.exists, (element.value as? String) == value { return true }
        let predicate = NSPredicate(format: "exists == true AND value == %@", value)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [expectation], timeout: 5) == .completed
    }

    @MainActor
    private func detachedWindows(in app: XCUIApplication) -> XCUIElementQuery {
        app.children(matching: .any).matching(
            NSPredicate(
                format: "(elementType == %lu OR elementType == %lu) AND identifier == %@",
                XCUIElement.ElementType.window.rawValue,
                XCUIElement.ElementType.dialog.rawValue,
                "detached-peek-window"))
    }

    @MainActor
    private func detachedWindow(in app: XCUIApplication) -> XCUIElement {
        detachedWindows(in: app).firstMatch
    }

    @MainActor
    private func launchPanel(nonce: String) -> XCUIApplication {
        continueAfterFailure = false
        let suite = "com.johnny4young.gancho.uitests.detached.\(UUID().uuidString)"
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-use-temp-durable-store",
            "-seed-visual-library", "-seed-peek-link", "-seed-sample-boards", "-force-free-tier",
            "-start-capture-paused", "-command-nonce", nonce,
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-ui-test-paste-sink", "pasted",
            "-suppress-storage-notice-for-ui-test", "-telemetry-consent", "disabled",
            "-AppleLanguages", "(en)",
            "-panel-content-width", "720", "-panel-content-height", "460",
            "-ui-test-defaults-suite", suite
        ]
        app.launch()
        addTeardownBlock {
            app.terminate()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        return app
    }
}
