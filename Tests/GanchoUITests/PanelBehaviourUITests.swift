import XCTest

/// The v4 panel's behaviour: the paste target the dock and footer name, the
/// footer's capture chip, and the timed Private Mode.
final class PanelBehaviourUITests: XCTestCase {
    @MainActor
    private func launch(capturing: Bool, extra: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = GanchoUITestApplication()
        app.launchArguments =
            [
                "-open-panel-on-launch", "-use-temp-durable-store",
                "-seed-visual-library", "-force-free-tier", "-opaque-panel-for-ui-test",
                "-place-panel-for-ui-test", "-suppress-storage-notice-for-ui-test",
                "-force-pasteboard-access-allowed", "-disable-screen-share-auto-pause",
                "-isolate-ui-test-system-clipboard", "-AppleLanguages", "(en)",
                "-ui-test-defaults-suite",
                "com.johnny4young.gancho.uitests.behaviour.\(UUID().uuidString)"
            ] + (capturing ? ["-force-capture-active"] : ["-start-capture-paused"]) + extra
        app.launch()
        return app
    }

    @MainActor
    private func waitFor(_ element: XCUIElement, label: String) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", label), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: 10) == .completed
    }

    /// macOS static text reports its string as the value, not the label.
    @MainActor
    private func text(beginningWith prefix: String, in root: XCUIElement) -> XCUIElement {
        root.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH[c] %@ OR value BEGINSWITH[c] %@", prefix, prefix)
        ).firstMatch
    }

    @MainActor
    func testDockNamesTheAppInFrontAndHealthyFooterStaysHidden() throws {
        let app = launch(
            capturing: true,
            extra: ["-ui-test-paste-target", "Figma", "-ui-test-paste-sink", "pasted"])
        defer { app.terminate() }
        let paste = app.buttons["preview-paste"].firstMatch
        XCTAssertTrue(paste.appears(within: 15))
        XCTAssertTrue(waitFor(paste, label: "Paste into Figma"), paste.label)

        let chip = app.descendants(matching: .any)["capture-indicator"].firstMatch
        XCTAssertFalse(chip.exists, "healthy capturing hides the status footer")
    }

    @MainActor
    func testDockSaysCopyWithoutAccessibility() throws {
        let app = launch(
            capturing: false,
            extra: ["-ui-test-paste-target", "Figma", "-ui-test-paste-sink", "copy-only"])
        defer { app.terminate() }
        let paste = app.buttons["preview-paste"].firstMatch
        XCTAssertTrue(paste.appears(within: 15))
        XCTAssertTrue(waitFor(paste, label: "Copy"), paste.label)

        let chip = app.descendants(matching: .any)["capture-indicator"].firstMatch
        XCTAssertTrue(waitFor(chip, label: "Capture paused"), chip.label)
    }

    @MainActor
    func testPrivateModeIsTimedAndTurnsOff() throws {
        let nonce = UUID().uuidString
        let app = launch(capturing: true, extra: ["-command-nonce", nonce])
        defer { app.terminate() }
        let chip = app.descendants(matching: .any)["capture-indicator"].firstMatch
        XCTAssertTrue(app.buttons["preview-paste"].firstMatch.appears(within: 15))
        XCTAssertFalse(chip.exists, "healthy capturing hides the status footer")
        GanchoUITestCommands.post("togglePrivateMode", token: nonce)

        XCTAssertTrue(waitFor(chip, label: "Private mode · 60 min left"), chip.label)
        let notice = app.descendants(matching: .any)["capture-notice"].firstMatch
        XCTAssertTrue(notice.appears(within: 5))
        XCTAssertTrue(notice.staticTexts["Private Mode is on"].firstMatch.exists)
        XCTAssertTrue(notice.staticTexts["0 copies skipped, none read."].firstMatch.exists)
        XCTAssertTrue(text(beginningWith: "On since ", in: notice).exists)
        XCTAssertTrue(text(beginningWith: "Before private mode", in: app).exists)

        let turnOff = app.buttons["private-mode-turn-off"].firstMatch
        XCTAssertTrue(turnOff.exists)
        try SynthesizedInput.requireForeground(app)
        turnOff.click()
        XCTAssertTrue(chip.waitForNonexistence(timeout: 5), "resuming collapses the footer")
        XCTAssertFalse(notice.exists)
        XCTAssertTrue(
            app.buttons["preview-paste"].firstMatch.exists,
            "resuming leaves the panel open, so the footer collapsed rather than the panel closed")
    }

    @MainActor
    func testDeleteKeyInThePeekDeletesWithUndo() throws {
        let app = launch(capturing: false, extra: ["-seed-peek-link"])
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        search.click()
        search.typeText("Synthetic link")
        let link = app.staticTexts["peek-link-url"].firstMatch
        XCTAssertTrue(link.appears(within: 5))
        try SynthesizedInput.requireForeground(app)
        app.typeKey(.rightArrow, modifierFlags: [])

        app.typeKey(.delete, modifierFlags: [])
        let undo = app.buttons["toast-undo"].firstMatch
        XCTAssertTrue(undo.appears(within: 5), "⌫ in the actions deletes, with Undo")
        XCTAssertTrue(link.waitForNonexistence(timeout: 5))
        undo.click()
        XCTAssertTrue(link.appears(within: 5))
    }
}
