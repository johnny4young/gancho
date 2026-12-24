import XCTest

/// Verifies conditional visibility of "Open in browser" (⇧⌘O) and
/// "Reveal in Finder" (⇧⌘R) in ⌘K Actions and ensures Detached Peek never
/// dismisses the main history panel when invoking a quick-open action.
final class QuickOpenActionsUITests: XCTestCase {
    @MainActor
    func testActionPanelShowsQuickOpenConditionallyByClipKind() throws {
        let app = launchSeededPanel(suitePrefix: "quick-open-conditional")
        defer { app.terminate() }

        let panel = historyPanel(in: app)
        XCTAssertTrue(panel.appears(within: 10))

        // 1. URL clip → Open in browser only.
        try assertQuickOpenRows(in: app, openURL: true, revealInFinder: false)

        // 2. File reference → Reveal in Finder only.
        try selectNextAndAssert(in: app, openURL: false, revealInFinder: true)

        // 3. Single-line local path text → Reveal in Finder only.
        try selectNextAndAssert(in: app, openURL: false, revealInFinder: true)

        // 4. Plain prose → neither.
        try selectNextAndAssert(in: app, openURL: false, revealInFinder: false)

        // 5. Masked sensitive URL → neither.
        try selectNextAndAssert(in: app, openURL: false, revealInFinder: false)
    }

    @MainActor
    func testDetachedPeekQuickOpenDoesNotDismissMainPanel() throws {
        let commandToken = UUID().uuidString
        let app = launchSeededPanel(
            suitePrefix: "quick-open-detached",
            extraArguments: ["-command-nonce", commandToken])
        defer { app.terminate() }

        let panel = historyPanel(in: app)
        XCTAssertTrue(panel.appears(within: 10))
        let urlRow = app.descendants(matching: .any).matching(identifier: "clip-row").firstMatch
        XCTAssertTrue(urlRow.appears(within: 10))

        // Pop out the URL clip into a Detached Peek window.
        try activateForInput(app)
        app.typeKey("o", modifierFlags: .command)
        let detached = app.descendants(matching: .any)["detached-peek-window"].firstMatch
        XCTAssertTrue(detached.appears(within: 5))

        // Reopen the main history panel alongside the detached window.
        GanchoUITestCommands.post("openPanel", token: commandToken)
        XCTAssertTrue(panel.appears(within: 5))

        // Focus Detached Peek and run "Open in browser" from its ⌘K Actions menu.
        let topBar = detached.descendants(matching: .any)["detached-peek-topbar"].firstMatch
        XCTAssertTrue(topBar.appears(within: 5))
        topBar.click()
        try activateForInput(app)
        app.typeKey("k", modifierFlags: .command)
        let openRow = detached.descendants(matching: .any)["action-row-open-url"].firstMatch
        XCTAssertTrue(openRow.appears(within: 5))
        openRow.click()

        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        XCTAssertTrue(
            panel.exists,
            "running Open in browser from a Detached Peek must not hide the main history panel")
    }

    @MainActor
    private func selectNextAndAssert(
        in app: XCUIApplication, openURL: Bool, revealInFinder: Bool
    ) throws {
        try activateForInput(app)
        app.typeKey(.downArrow, modifierFlags: [])
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        try assertQuickOpenRows(in: app, openURL: openURL, revealInFinder: revealInFinder)
    }

    @MainActor
    private func assertQuickOpenRows(
        in app: XCUIApplication, openURL: Bool, revealInFinder: Bool
    ) throws {
        try activateForInput(app)
        app.typeKey("k", modifierFlags: .command)
        let popover = app.descendants(matching: .any)["transform-popover"].firstMatch
        XCTAssertTrue(popover.appears(within: 5))

        let openRow = app.descendants(matching: .any)["action-row-open-url"].firstMatch
        let revealRow = app.descendants(matching: .any)["action-row-reveal-in-finder"].firstMatch
        if openURL {
            XCTAssertTrue(openRow.appears(within: 3), "expected Open in browser row in ⌘K")
        } else {
            XCTAssertFalse(openRow.exists, "unexpected Open in browser row in ⌘K")
        }
        if revealInFinder {
            XCTAssertTrue(revealRow.appears(within: 3), "expected Reveal in Finder row in ⌘K")
        } else {
            XCTAssertFalse(revealRow.exists, "unexpected Reveal in Finder row in ⌘K")
        }

        app.typeKey(.escape, modifierFlags: [])
        let closed = waitUntil(timeout: 3) { !popover.exists }
        XCTAssertTrue(closed, "Escape must dismiss the ⌘K actions panel")
    }

    @MainActor
    private func launchSeededPanel(
        suitePrefix: String, extraArguments: [String] = []
    ) -> XCUIApplication {
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-use-temp-durable-store",
            "-seed-quick-open-clips", "-start-capture-paused",
            "-ui-test-paste-sink", "pasted", "-telemetry-consent", "disabled",
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-suppress-storage-notice-for-ui-test", "-AppleLanguages", "(en)",
            "-ui-test-defaults-suite",
            "com.johnny4young.gancho.uitests.\(suitePrefix).\(UUID().uuidString)"
        ]
        app.launchArguments += extraArguments
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 5)
        return app
    }

    @MainActor
    private func activateForInput(_ app: XCUIApplication) throws {
        app.activate()
        _ = app.wait(for: .runningForeground, timeout: 5)
        try SynthesizedInput.requireForeground(app)
    }

    @MainActor
    private func historyPanel(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["history-panel"].firstMatch
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return condition()
    }
}
