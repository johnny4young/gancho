import AppKit
import ApplicationServices
import XCTest

/// Keyboard-first panel smoke (XCTest lives ONLY in this UI target; unit
/// tests are Swift Testing in the package). Most tests use the deterministic
/// `-open-panel-on-launch` hook; one focused signed integration test verifies
/// persisted global-hotkey restoration and Carbon registration.
final class PanelUITests: XCTestCase {
    @MainActor
    func testPanelShortcutRestoresAndRegistersOnLaunch() throws {
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-regular-activation-for-ui-tests",
            "-diagnose-global-shortcut-for-ui-test",
            "-has-seen-welcome", "YES",
            "-force-ephemeral-store", "-force-pasteboard-access-allowed",
            "-disable-screen-share-auto-pause", "-suppress-storage-notice-for-ui-test"
        ]
        app.launch()
        defer { app.terminate() }
        waitForAppToStart(app)
        app.activate()
        _ = app.wait(for: .runningForeground, timeout: 5)

        let search = app.textFields["search-field"].firstMatch
        XCTAssertFalse(
            search.exists,
            "plain launch must not bypass the global shortcut by opening the panel directly")
        let statusItem = app.statusItems.firstMatch
        XCTAssertTrue(statusItem.appears(within: 5))
        let diagnostic = try XCTUnwrap(statusItem.value as? String)
        let components = diagnostic.split(separator: ":")
        guard components.count == 3 else {
            XCTFail("unexpected global-shortcut diagnostic: \(diagnostic)")
            return
        }
        XCTAssertEqual(String(components[0]), "global-shortcut-enabled")
        guard let keyCode = Int(components[1]), keyCode >= 0 else {
            XCTFail("invalid restored shortcut key code: \(components[1])")
            return
        }
        guard let modifiers = Int(components[2]), modifiers >= 0 else {
            XCTFail("invalid restored shortcut modifiers: \(components[2])")
            return
        }
    }

    @MainActor
    func testMenuBarAgentStaysResidentOnPlainLaunch() throws {
        #if DEBUG
            let bundleID = "com.johnny4young.gancho.debug"
        #else
            let bundleID = "com.johnny4young.gancho"
        #endif
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.executableURL?.lastPathComponent == "Gancho" }
        guard existing.isEmpty else {
            throw XCTSkip("another \(bundleID) instance is already running locally")
        }

        let app = GanchoUITestApplication()
        app.launch()
        defer { app.terminate() }

        let deadline = Date().addingTimeInterval(5)
        while app.state == .notRunning && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }

        XCTAssertNotEqual(
            app.state, .notRunning, "plain Xcode Run launch must keep Gancho resident")
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { $0.executableURL?.lastPathComponent == "Gancho" }
        XCTAssertEqual(
            running?.activationPolicy, .accessory,
            "plain launch must stay an accessory menu-bar agent rather than falling back to the Dock"
        )
    }

    @MainActor
    func testMenuBarStatusItemResolvesToARealFrame() throws {
        let app = launchWithStatusItem()
        defer { app.terminate() }

        // Existence in the accessibility tree is not enough — assert the status
        // item resolves to a real, non-empty frame (a never-created or
        // collapsed-to-zero item would fail here). Which display it lands on,
        // and whether that is on-screen, the app logs in DEBUG at launch.
        let statusItem = app.statusItems.firstMatch
        guard statusItem.appears(within: 5) else {
            // Self-skip where the runner can't reach the status menu bar (some
            // headless CI displays); residence is covered by the sibling test.
            throw XCTSkip("status item not exposed to the UI runner in this environment")
        }
        XCTAssertFalse(
            statusItem.frame.isEmpty, "the status item must resolve to a non-zero on-screen frame")
    }

    @MainActor
    func testMenuBarStatusItemOpensSettingsWindow() throws {
        let app = launchWithStatusItem()
        defer { app.terminate() }

        let statusItem = app.statusItems.firstMatch
        guard statusItem.appears(within: 5), !statusItem.frame.isEmpty else {
            throw XCTSkip("status item not exposed to the UI runner in this environment")
        }

        try openStatusMenuItem("Settings…", app: app)
        // 10s waits, not 5: the first Settings-scene open runs cold on CI, and
        // hosted runners drop the first status-menu action often enough that
        // the path gets one retry before any verdict.
        if !app.windows["Settings"].firstMatch.appears(within: 10) {
            try openStatusMenuItem("Settings…", app: app)
            if !app.windows["Settings"].firstMatch.appears(within: 10) {
                // Three consecutive scheduled runs: the menu ACTION fires on
                // the hosted runner (Quit via the same menu terminates the
                // app) but the Settings window never surfaces there, while
                // the deep-link Settings tests pass. Treat it as a runner
                // limitation ONLY on CI — locally this stays a hard failure.
                if ProcessInfo.processInfo.environment["GANCHO_UI_ADHOC_SIGNING"] == "1" {
                    throw XCTSkip(
                        "status-menu Settings never surfaces a window on this hosted runner; "
                            + "deep-link Settings, the status-item frame, and the Quit action "
                            + "remain covered")
                }
                XCTFail("the status-item menu's Settings action must open the Settings window")
            }
        }
    }

    @MainActor
    func testMenuBarStatusItemCanQuitGancho() throws {
        let app = launchWithStatusItem()
        defer {
            if app.state != .notRunning { app.terminate() }
        }

        let statusItem = app.statusItems.firstMatch
        guard statusItem.appears(within: 5), !statusItem.frame.isEmpty else {
            throw XCTSkip("status item not exposed to the UI runner in this environment")
        }

        try openStatusMenuItem("Quit Gancho", app: app)
        XCTAssertEqual(app.wait(for: .notRunning, timeout: 5), true)
    }

    @MainActor
    private func openStatusMenuItem(
        _ title: String,
        app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let statusItem = app.statusItems.firstMatch
        guard statusItem.isHittable else {
            throw XCTSkip(
                // swiftlint:disable:next line_length
                "status item resolved but is not hittable on this display/Space; frame coverage still verifies the app-created item"
            )
        }

        statusItem.click()
        let menuItem = app.menuItems[title].firstMatch
        XCTAssertTrue(menuItem.appears(within: 3), file: file, line: line)
        menuItem.click()
    }

    @MainActor
    private func launchWithStatusItem() -> XCUIApplication {
        let app = GanchoUITestApplication()
        // Regular activation is a UI-test-only host requirement so XCUITest can
        // attach to the app and interact with its status item.
        app.launchArguments = ["-open-panel-on-launch"]
        app.launch()
        waitForAppToStart(app)
        _ = app.wait(for: .runningForeground, timeout: 5)
        return app
    }

    @MainActor
    private func launchWithPanel(extraArguments: [String] = []) -> XCUIApplication {
        let app = GanchoUITestApplication()
        app.launchArguments = ["-open-panel-on-launch"]
        app.launchArguments += extraArguments
        app.launch()
        waitForAppToStart(app)
        _ = app.wait(for: .runningForeground, timeout: 5)
        return app
    }

    /// An empty history adds "· waiting for your first copy" to the capturing label.
    private func captureIndicatorValue(_ value: String) -> NSPredicate {
        NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", value, value)
    }

    @MainActor
    private func waitForAppToStart(_ app: XCUIApplication) {
        let deadline = Date().addingTimeInterval(5)
        while app.state == .notRunning && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
    }

    @MainActor
    func testPanelOpensAndSearchFieldHasFocus() throws {
        let app = launchWithPanel()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(
            search.appears(within: 5), "panel search field must open on launch hook")

        // Type-to-search goes straight to the field — no click required.
        try SynthesizedInput.requireForeground(app)
        app.typeText("zzz-no-results-zzz")
        XCTAssertEqual(search.value as? String, "zzz-no-results-zzz")
    }

    @MainActor
    func testEscapeClosesPanel() throws {
        let app = launchWithPanel()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 5))

        try SynthesizedInput.requireForeground(app)
        // `requireForeground` proves the APPLICATION is frontmost, not that the
        // panel holds the keyboard — and the panel is a transient window that
        // `PanelController.windowDidResignKey` orders out the moment it stops
        // being key. So if anything steals focus between the guard and this
        // keystroke, Escape lands elsewhere and the panel simply stays open.
        // Same gap, same fix as `PanelReproUITests.selectThreeRows`.
        guard SynthesizedInput.waitForKeyboardFocus(search, timeout: 5) else {
            throw XCTSkip("the panel never took keyboard focus — skipping synthesized input")
        }
        app.typeKey(.escape, modifierFlags: [])
        // Window-geometry assertions self-skip on tiny virtual displays —
        // existence flips are stable everywhere.
        let disappeared = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: disappeared, object: search)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: 5), .completed)
    }

    @MainActor
    func testArrowNavigationDoesNotStealFocusFromSearch() throws {
        let app = launchWithPanel()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 5))

        // Arrows are handled by the panel; the search field keeps focus so
        // the user can keep typing mid-navigation.
        try SynthesizedInput.requireForeground(app)
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.upArrow, modifierFlags: [])
        app.typeText("f")
        XCTAssertEqual(search.value as? String, "f")
    }

    @MainActor
    func testCommandSlashOpensCheatSheet() throws {
        let app = launchWithPanel(
            extraArguments: [
                "-force-ephemeral-store", "-force-pasteboard-access-allowed",
                "-disable-screen-share-auto-pause", "-opaque-panel-for-ui-test",
                "-suppress-storage-notice-for-ui-test"
            ])
        defer { app.terminate() }
        XCTAssertTrue(app.textFields["search-field"].firstMatch.appears(within: 5))

        // ⌘/ surfaces the keyboard cheat-sheet without burning permanent footer space.
        try SynthesizedInput.requireForeground(app)
        app.typeKey("/", modifierFlags: .command)

        let card = app.descendants(matching: .any)["panel-shortcuts"].firstMatch
        XCTAssertTrue(
            card.appears(within: 3), "⌘/ must open the keyboard cheat-sheet")

        try keepRender(of: "history-panel", in: app, named: "panel-keyboard-shortcuts")

        let closeButton = app.buttons["panel-shortcuts-close-button"].firstMatch
        XCTAssertTrue(closeButton.appears(within: 3))
        closeButton.click()
        let disappeared = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: disappeared, object: card)
        XCTAssertEqual(
            XCTWaiter().wait(for: [expectation], timeout: 3), .completed,
            "the cheat-sheet must expose a keyboard-accessible close action")

        // Reopen with ⌘/, close with Escape, and verify focus returns to search.
        app.typeKey("/", modifierFlags: .command)
        XCTAssertTrue(card.appears(within: 3), "⌘/ must reopen the keyboard cheat-sheet")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(
            card.waitForNonexistence(timeout: 3), "Escape must close the keyboard cheat-sheet")
        app.typeText("q")
        XCTAssertEqual(app.textFields["search-field"].firstMatch.value as? String, "q")
    }

    @MainActor
    func testCaptureIndicatorResumesFromThePanelNotice() throws {
        let app = launchWithPanel(
            extraArguments: [
                "-use-temp-durable-store", "-force-capture-active",
                "-force-pasteboard-access-allowed", "-disable-screen-share-auto-pause",
                "-start-capture-paused"
            ])
        defer { app.terminate() }
        XCTAssertTrue(app.textFields["search-field"].firstMatch.appears(within: 5))

        let indicator = app.descendants(matching: .any)["capture-indicator"].firstMatch
        XCTAssertTrue(indicator.appears(within: 5), "capture status must be visible")
        let pausedIndicatorResult = XCTWaiter().wait(
            for: [
                XCTNSPredicateExpectation(
                    predicate: captureIndicatorValue("Capture paused"), object: indicator)
            ],
            timeout: 5)
        XCTAssertEqual(
            pausedIndicatorResult, .completed,
            "manual pause must update the footer status")
        XCTAssertTrue(
            app.staticTexts["Capture is paused"].firstMatch.appears(within: 3),
            "manual pause must explain the cause in the panel")
        XCTAssertTrue(
            app.staticTexts["Resume capture to save new copies."].firstMatch.appears(
                within: 3),
            "manual pause must explain how to resume capture")

        let resume = app.buttons["Resume"].firstMatch
        XCTAssertTrue(resume.appears(within: 3), "paused notice must be actionable")
        try SynthesizedInput.requireForeground(app)
        if resume.isHittable {
            resume.click()
        } else {
            // The edge-anchored panel can expose the button to accessibility
            // while XCUITest declines an element click. Once Gancho is proven
            // frontmost, a center-coordinate click remains safely in its panel.
            resume.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        }
        XCTAssertTrue(
            app.staticTexts["Capture is paused"].firstMatch.waitForNonexistence(timeout: 5),
            "the notice action must resume capture")
        XCTAssertTrue(
            app.textFields["search-field"].firstMatch.exists,
            "resuming leaves the panel open, so the notice cleared rather than the panel closed")
    }

    @MainActor
    func testEphemeralStorageShowsWarningBanner() {
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-force-ephemeral-store",
            "-force-capture-active", "-force-pasteboard-access-allowed",
            "-disable-screen-share-auto-pause"
        ]
        app.launch()
        waitForAppToStart(app)
        _ = app.wait(for: .runningForeground, timeout: 5)
        defer { app.terminate() }

        XCTAssertTrue(app.textFields["search-field"].firstMatch.appears(within: 5))
        // When the durable store can't open, the panel must warn that history
        // isn't being saved (data-loss > silent fallback).
        let notice = app.descendants(matching: .any)["capture-notice"].firstMatch
        XCTAssertTrue(
            notice.appears(within: 3),
            "ephemeral storage must surface the capture-notice warning banner")

        let indicator = app.descendants(matching: .any)["capture-indicator"].firstMatch
        XCTAssertTrue(indicator.appears(within: 3), "capture status must be visible")
        let activeIndicatorResult = XCTWaiter().wait(
            for: [
                XCTNSPredicateExpectation(
                    predicate: captureIndicatorValue("Capturing"), object: indicator)
            ],
            timeout: 3)
        XCTAssertEqual(
            activeIndicatorResult, .completed,
            "ephemeral storage still captures; it must not display as paused")
    }

    @MainActor
    func testPrivacyCenterRecentIssuesLogsEphemeralStorage() {
        // Force the in-memory fallback so AppModel records a content-free
        // "Storage" issue at launch, then open the Privacy Center directly.
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-force-ephemeral-store",
            "-open-privacy-center-on-launch"
        ]
        app.launch()
        waitForAppToStart(app)
        defer { app.terminate() }

        // Locate the Privacy Center by its stable accessibility identifier, not
        // the localized window title, so a non-English runner can't fail a
        // correct UI.
        let privacyCenter = app.descendants(matching: .any)["privacy-center"].firstMatch
        XCTAssertTrue(
            privacyCenter.appears(within: 8),
            "the -open-privacy-center-on-launch hook must open the Privacy Center")

        // The ephemeral-store launch logged an issue, so the "Recent issues"
        // section must surface it with the Copy-for-support affordance — the
        // end-to-end proof that the error log records and renders.
        let copyButton = app.buttons["copy-diagnostics"].firstMatch
        XCTAssertTrue(
            copyButton.appears(within: 5),
            "an ephemeral-store launch must log a content-free issue shown in Recent issues")
    }

    @MainActor
    func testFilterPillExposesSelectedState() throws {
        let app = launchWithPanel()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 5))

        // Activating a board tab marks it selected (the non-colour active cue +
        // VoiceOver state, WCAG 1.4.1). Use the keyboard-first rail path: ↑
        // enters the board rail, → moves to Favorites, Space activates it.
        let favorites = app.buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH 'board-' AND label CONTAINS[c] %@", "Favorites")
        ).firstMatch
        XCTAssertTrue(favorites.appears(within: 3), "the Favorites board tab must exist")

        try SynthesizedInput.requireForeground(app)
        // This keyboard path starts in the search field, not merely in the
        // foreground app. Establish and verify that first-responder precondition.
        search.click()
        guard SynthesizedInput.waitForKeyboardFocus(search, timeout: 2) else {
            XCTFail("the search field must own keyboard focus before rail navigation")
            return
        }
        app.typeKey(.upArrow, modifierFlags: [])
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey(.space, modifierFlags: [])

        let selected = NSPredicate(format: "isSelected == true OR value == %@", "Selected")
        let expectation = XCTNSPredicateExpectation(predicate: selected, object: favorites)
        XCTAssertEqual(
            XCTWaiter().wait(for: [expectation], timeout: 3), .completed,
            "the active board tab must expose the selected accessibility state")
    }

    @MainActor
    func testFilterMenuMarksTheActiveType() throws {
        let app = launchWithPanel(extraArguments: ["-use-temp-durable-store", "-seed-panel-repro"])
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))

        app.selectFilterMenuItem("filter-links", timeout: 10)
        app.descendants(matching: .any)["panel-filter-menu"].firstMatch.click()
        let popover = app.descendants(matching: .any)["panel-filter-popover"].firstMatch
        XCTAssertTrue(popover.appears(within: 5))
        let links = app.buttons["filter-links"].firstMatch
        let code = app.buttons["filter-code"].firstMatch
        XCTAssertTrue(links.appears(within: 5))
        XCTAssertTrue(code.exists)
        XCTAssertTrue(
            links.isSelected || (links.value as? String) == "Selected",
            "the active type must be selected")
        XCTAssertFalse(
            code.isSelected || (code.value as? String) == "Selected",
            "an inactive type must not be selected")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(popover.waitForNonexistence(timeout: 3))
        XCTAssertTrue(search.exists, "Escape closes the filter popover before hiding the panel")
    }
}

extension PanelUITests {
    @MainActor
    func testFilterPopoverOpensWithCommandFAndNavigatesByKeyboard() throws {
        let app = launchWithPanel(extraArguments: ["-use-temp-durable-store", "-seed-panel-repro"])
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)

        app.typeKey("f", modifierFlags: .command)
        let popover = app.descendants(matching: .any)["panel-filter-popover"].firstMatch
        XCTAssertTrue(popover.appears(within: 5))

        // → on the initial Search mode row switches Fuzzy → Exact.
        app.typeKey(.rightArrow, modifierFlags: [])
        let exact = app.buttons["search-mode-exact"].firstMatch
        let selected = NSPredicate(format: "isSelected == true OR value == %@", "Selected")
        XCTAssertEqual(
            XCTWaiter().wait(
                for: [XCTNSPredicateExpectation(predicate: selected, object: exact)],
                timeout: 3),
            .completed,
            "right arrow on Search mode must switch to Exact")

        // ↓ moves to All types, ↓ moves to Links, Return applies and closes the popover.
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(popover.waitForNonexistence(timeout: 3))

        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(popover.appears(within: 5))
        let links = app.buttons["filter-links"].firstMatch
        XCTAssertTrue(links.appears(within: 5))
        XCTAssertTrue(
            links.isSelected || (links.value as? String) == "Selected",
            "keyboard Return must apply the highlighted type filter")

        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(popover.waitForNonexistence(timeout: 3))
        XCTAssertTrue(search.exists)
    }

    @MainActor
    func testFilterPopoverTrapsShiftTabAndReturnsTheKeyboardToSearch() throws {
        let app = launchWithPanel(extraArguments: ["-use-temp-durable-store", "-seed-panel-repro"])
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)

        // Opened from the peek, which the filter is about to replace.
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey("f", modifierFlags: .command)
        let popover = app.descendants(matching: .any)["panel-filter-popover"].firstMatch
        XCTAssertTrue(popover.appears(within: 5))

        // ⇧Tab must leave the arrows with the popover: ↓↓ still reaches Links.
        app.typeKey(.tab, modifierFlags: .shift)
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(popover.waitForNonexistence(timeout: 3))
        XCTAssertEqual(
            app.descendants(matching: .any)["panel-filter-menu"].firstMatch.value as? String,
            "Links")

        // ⇧↓ focuses the field again: never its filter chip.
        app.typeKey(.downArrow, modifierFlags: .shift)
        app.typeText("example")
        XCTAssertEqual(search.value as? String, "example", "typing must reach the search field")
    }

    @MainActor
    func testTabFocusesRailAutoSwitchesBoardsAndOpensNewBoard() throws {
        let app = launchWithPanel(
            extraArguments: [
                "-use-temp-durable-store", "-seed-sample-boards", "-seed-panel-repro"
            ])
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        // With Keyboard navigation off, the peek is the only stop outside the field.
        XCTAssertTrue(
            app.descendants(matching: .any)["peek-dock"].firstMatch.appears(within: 10))
        try SynthesizedInput.requireForeground(app)

        let firstBoard = app.buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH 'board-' AND label BEGINSWITH %@", "Favorites")
        ).firstMatch
        XCTAssertTrue(firstBoard.appears(within: 5))

        let boardCount = app.buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH 'board-' AND identifier != 'board-all'"
                    + " AND identifier != 'board-new'")
        ).count
        XCTAssertGreaterThan(boardCount, 0)

        // Boards, Filters, then out of the search field.
        for _ in 0..<3 { app.typeKey(.tab, modifierFlags: []) }
        XCTAssertFalse(
            SynthesizedInput.hasKeyboardFocus(search), "Tab after Filters must leave the field")
        search.click()

        app.typeKey(.tab, modifierFlags: [])
        app.typeKey(.rightArrow, modifierFlags: [])
        let selected = NSPredicate(format: "isSelected == true OR value == %@", "Selected")
        XCTAssertEqual(
            XCTWaiter().wait(
                for: [XCTNSPredicateExpectation(predicate: selected, object: firstBoard)],
                timeout: 3),
            .completed,
            "moving right in the board rail must activate the focused board without Enter")

        // Walk past the remaining boards onto "+" (board-new) and open the prompt via Return.
        for _ in 0..<boardCount {
            app.typeKey(.rightArrow, modifierFlags: [])
        }
        app.typeKey(.return, modifierFlags: [])
        let promptField = app.sheets.textFields.firstMatch
        XCTAssertTrue(
            promptField.appears(within: 5),
            "pressing Return on '+' in the board rail must open the New Board prompt")
        app.typeKey(.escape, modifierFlags: [])
    }
}
