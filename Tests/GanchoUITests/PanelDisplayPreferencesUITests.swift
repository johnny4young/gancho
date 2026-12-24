import AppKit
import XCTest

/// Focused persistence and visual evidence for user-controlled panel display
/// preferences. Kept separate from the keyboard/navigation smoke suite so each
/// UI test class stays small and owns one stable workflow.
final class PanelDisplayPreferencesUITests: XCTestCase {
    /// The preference must change what is drawn, not only what is stored:
    /// a row is measurably taller at Large than at Small.
    @MainActor
    func testTextSizeChangesRowHeight() throws {
        let small = try firstRowHeight(textSize: "small")
        let standard = try firstRowHeight(textSize: "standard")
        let comfortable = try firstRowHeight(textSize: "comfortable")
        let large = try firstRowHeight(textSize: "large")
        XCTAssertGreaterThan(standard, small + 1, "Standard rows must be taller than Small")
        XCTAssertGreaterThan(
            comfortable, standard + 1, "Comfortable rows must be taller than Standard")
        XCTAssertGreaterThan(large, comfortable + 1, "Large rows must be taller than Comfortable")
    }

    @MainActor
    private func firstRowHeight(textSize: String) throws -> CGFloat {
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-use-temp-durable-store",
            "-seed-visual-library", "-force-free-tier", "-start-capture-paused",
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-suppress-storage-notice-for-ui-test", "-AppleLanguages", "(en)",
            "-panel-text-size", textSize,
            "-ui-test-defaults-suite",
            "com.johnny4young.gancho.uitests.text-scale.\(UUID().uuidString)"
        ]
        app.launch()
        defer { app.terminate() }
        // The same clip at every level: row order follows capture timing.
        let row = app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(NSPredicate(format: "label CONTAINS %@", "let greeting")).firstMatch
        XCTAssertTrue(row.appears(within: 15))
        let panel = app.dialogs["history-panel"].firstMatch
        if panel.exists {
            try keepRender(of: "history-panel", in: app, named: "panel-text-size-\(textSize)")
        }
        return row.frame.height
    }

    @MainActor
    func testPanelSizeAndTextSizePersistAcrossRelaunch() throws {
        let suite = "com.johnny4young.gancho.uitests.panel-display-\(UUID().uuidString)"
        let settingsURL = try XCTUnwrap(URL(string: "gancho://settings"))
        let commandToken = UUID().uuidString
        let persistenceArguments = [
            "-ui-test-defaults-suite", suite,
            "-force-ephemeral-store", "-seed-sample-clips", "-opaque-panel-for-ui-test",
            "-suppress-storage-notice-for-ui-test"
        ]
        let settingsArguments = [
            "-regular-activation-for-ui-tests",
            "-command-nonce", commandToken,
            "-open-deep-link-on-launch", settingsURL.absoluteString
        ]

        var app: XCUIApplication = GanchoUITestApplication()
        defer { app.terminate() }
        app.launchArguments = settingsArguments + persistenceArguments
        app.launch()
        waitForAppToStart(app)
        XCTAssertTrue(app.windows["Settings"].firstMatch.appears(within: 5))

        GanchoUITestCommands.post("openPanel", token: commandToken)
        let panel = historyPanel(in: app)
        XCTAssertTrue(panel.appears(within: 5))
        XCTAssertEqual(panel.value as? String, "standard")
        let standardWidth = panel.frame.width

        try activateForInput(app)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(
            waitUntil { !panel.exists }, "Escape must hide the panel before editing Settings")
        app.windows["Settings"].firstMatch.click()

        choosePanelSize("Large", afterVerifying: "Standard", in: app)

        // SwiftUI's segmented Picker is exposed as a RadioGroup on macOS.
        let textSize = app.radioGroups["panel-text-size"].firstMatch
        XCTAssertTrue(textSize.appears(within: 3))
        textSize.radioButtons["Large"].click()

        GanchoUITestCommands.post("openPanel", token: commandToken)
        XCTAssertTrue(panel.appears(within: 5))
        XCTAssertTrue(
            waitForPanelWidth(in: app) { $0 >= standardWidth + 100 },
            "the Large preset must resize the live panel")
        let largeWidth = historyPanel(in: app).frame.width
        XCTAssertEqual(
            panel.value as? String, "large",
            "Large text must update the panel's semantic text scale live")
        XCTAssertFalse(
            app.descendants(matching: .any)["capture-notice"].firstMatch.exists,
            "the synthetic screenshot flow must not render an expected storage warning")

        try keepRender(of: "history-panel", in: app, named: "panel-large-text")

        app.terminate()
        app = launchWithPanel(
            extraArguments: persistenceArguments + ["-preserve-ui-test-defaults"])
        let relaunchedPanel = historyPanel(in: app)
        XCTAssertTrue(relaunchedPanel.appears(within: 5))
        XCTAssertEqual(relaunchedPanel.value as? String, "large")
        XCTAssertTrue(
            waitForPanelWidth(in: app) { abs($0 - largeWidth) <= 2 },
            "the chosen panel size must survive relaunch")
    }

    @MainActor
    func testCompactDensityFitsHighDensityRowsAndToggles() throws {
        let suite = "com.johnny4young.gancho.uitests.compact-density.\(UUID().uuidString)"
        let app = launchWithPanel(extraArguments: [
            "-use-temp-durable-store", "-seed-compact-density-clips",
            "-force-free-tier", "-start-capture-paused",
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-suppress-storage-notice-for-ui-test", "-AppleLanguages", "(en)",
            // Fits the hosted runner's 1024×768 display from the (100, 100) origin.
            "-panel-content-width", "864", "-panel-content-height", "560",
            "-ui-test-defaults-suite", suite
        ])
        defer { app.terminate() }

        let panel = historyPanel(in: app)
        XCTAssertTrue(panel.appears(within: 10))
        let rows = app.descendants(matching: .any).matching(identifier: "clip-row")
        XCTAssertTrue(rows.firstMatch.appears(within: 10))
        XCTAssertTrue(
            waitUntil { rows.firstMatch.frame.height > 0 },
            "standard rows must report a non-zero layout height")
        let standardHeight = rows.firstMatch.frame.height
        let listScroll = panel.scrollViews.containing(.any, identifier: "clip-row").firstMatch
        let visibleBounds =
            listScroll.exists && !listScroll.frame.isEmpty ? listScroll.frame : panel.frame
        let standardVisible = visibleRows(rows, in: visibleBounds).count

        try focusSearch(in: app, before: "toggling compact density")
        app.typeKey("d", modifierFlags: .command)

        XCTAssertTrue(
            waitUntil { self.hasCompactRowHeight(rows) },
            "compact rows must render at single-line height")
        let compactHeight = rows.firstMatch.frame.height
        XCTAssertGreaterThan(standardHeight, compactHeight + 20)

        let compactVisible = visibleRows(rows, in: visibleBounds).count
        XCTAssertGreaterThanOrEqual(
            compactVisible, standardVisible * 2,
            "compact rows must fit at least twice the standard rows (\(standardVisible))")

        try focusSearch(in: app, before: "navigating compact rows")
        app.typeKey(.downArrow, modifierFlags: [])
        // LazyVStack element order shifts across row-height transitions, so target
        // the seeded second clip by label rather than bound index.
        let secondRow = rows.matching(
            NSPredicate(format: "label MATCHES %@", "(?s).*gancho\\.app/clips/1([^0-9].*|$)")
        ).firstMatch
        XCTAssertTrue(
            waitUntil { secondRow.exists && secondRow.isSelected },
            "arrow navigation must advance selection in compact mode")
        XCTAssertEqual(rows.allElementsBoundByIndex.filter(\.isSelected).count, 1)

        app.typeKey("d", modifierFlags: .command)

        XCTAssertTrue(
            waitUntil { rows.firstMatch.frame.height > compactHeight + 20 },
            "toggling density off must restore standard two-line rows")

        try assertCommandDKeepsDeepSelectionVisible(
            in: app, rows: rows, bounds: visibleBounds)

        try keepRender(of: "history-panel", in: app, named: "panel-list-density-compact")
    }

    /// Selects a row far below the first screen, where the shorter compact rows
    /// would otherwise leave it outside the kept scroll offset, then presses ⌘D.
    @MainActor
    private func assertCommandDKeepsDeepSelectionVisible(
        in app: XCUIApplication, rows: XCUIElementQuery, bounds: CGRect
    ) throws {
        try focusSearch(in: app, before: "⌘D")
        for _ in 0..<40 { app.typeKey(.downArrow, modifierFlags: []) }
        app.typeKey("d", modifierFlags: .command)
        XCTAssertTrue(
            waitUntil { self.hasCompactRowHeight(rows) },
            "⌘D must toggle back to compact single-line rows")
        XCTAssertTrue(
            waitUntil { self.visibleRows(rows, in: bounds).contains(where: \.isSelected) },
            "switching density must keep the selected row on screen")
    }

    @MainActor
    private func visibleRows(_ rows: XCUIElementQuery, in bounds: CGRect) -> [XCUIElement] {
        rows.allElementsBoundByIndex.filter { row in
            !row.frame.isEmpty && row.frame.minY >= bounds.minY && row.frame.maxY <= bounds.maxY
        }
    }

    @MainActor
    private func hasCompactRowHeight(_ rows: XCUIElementQuery) -> Bool {
        let height = rows.firstMatch.frame.height
        return height > 0 && height < 24
    }

    @MainActor
    private func focusSearch(in app: XCUIApplication, before action: String) throws {
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 3))
        try activateForInput(app)
        search.click()
        guard SynthesizedInput.waitForKeyboardFocus(search, timeout: 2) else {
            throw XCTSkip("the search field must own keyboard focus before \(action)")
        }
        try SynthesizedInput.requireForeground(app)
    }

    @MainActor
    func testListDensityPersistsAcrossSettingsAndRelaunch() throws {
        let suite = "com.johnny4young.gancho.uitests.density-persist.\(UUID().uuidString)"
        let settingsURL = try XCTUnwrap(URL(string: "gancho://settings"))
        let commandToken = UUID().uuidString
        let persistenceArguments = [
            "-ui-test-defaults-suite", suite,
            "-force-ephemeral-store", "-seed-sample-clips", "-opaque-panel-for-ui-test",
            "-suppress-storage-notice-for-ui-test", "-AppleLanguages", "(en)"
        ]

        var app: XCUIApplication = GanchoUITestApplication()
        defer { app.terminate() }
        app.launchArguments =
            [
                "-regular-activation-for-ui-tests",
                "-command-nonce", commandToken,
                "-open-deep-link-on-launch", settingsURL.absoluteString
            ] + persistenceArguments
        app.launch()
        waitForAppToStart(app)
        XCTAssertTrue(app.windows["Settings"].firstMatch.appears(within: 5))

        let densityPicker = app.radioGroups["panel-list-density"].firstMatch
        XCTAssertTrue(densityPicker.appears(within: 3))
        XCTAssertEqual(densityPicker.radioButtons["Standard"].value as? Int, 1)
        densityPicker.radioButtons["Compact"].click()

        GanchoUITestCommands.post("openPanel", token: commandToken)
        let panel = historyPanel(in: app)
        XCTAssertTrue(panel.appears(within: 5))
        let rows = app.descendants(matching: .any).matching(identifier: "clip-row")
        XCTAssertTrue(rows.firstMatch.appears(within: 5))
        XCTAssertTrue(waitUntil { self.hasCompactRowHeight(rows) })

        app.terminate()
        app = launchWithPanel(
            extraArguments: persistenceArguments + ["-preserve-ui-test-defaults"])
        XCTAssertTrue(historyPanel(in: app).appears(within: 5))
        let relaunchedRows = app.descendants(matching: .any).matching(identifier: "clip-row")
        XCTAssertTrue(relaunchedRows.firstMatch.appears(within: 5))
        XCTAssertTrue(
            waitUntil { self.hasCompactRowHeight(relaunchedRows) },
            "compact density must survive relaunch")
    }

    /// In-panel zoom shortcuts (⌘=/⌘+, ⌘-, ⌘0) step across all four sizes
    /// and stay disabled while editing inline.
    @MainActor
    func testZoomShortcutsStepAndRespectInlineEditing() throws {
        let suite = "com.johnny4young.gancho.uitests.zoom.\(UUID().uuidString)"
        let common = [
            "-ui-test-defaults-suite", suite,
            "-force-ephemeral-store", "-seed-sample-clips",
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-suppress-storage-notice-for-ui-test", "-AppleLanguages", "(en)"
        ]

        let app = launchWithPanel(extraArguments: common)
        defer { app.terminate() }
        let panel = historyPanel(in: app)
        XCTAssertTrue(panel.appears(within: 10))
        XCTAssertEqual(panel.value as? String, "standard")

        try activateForInput(app)
        app.typeKey("=", modifierFlags: .command)
        XCTAssertTrue(
            waitUntil { panel.value as? String == "comfortable" },
            "⌘= must step Standard → Comfortable")
        app.typeKey("=", modifierFlags: [.command, .shift])
        XCTAssertTrue(
            waitUntil { panel.value as? String == "large" },
            "⌘+ must step Comfortable → Large")
        app.typeKey("-", modifierFlags: .command)
        XCTAssertTrue(
            waitUntil { panel.value as? String == "comfortable" },
            "⌘- must step Large → Comfortable")
        app.typeKey("0", modifierFlags: .command)
        XCTAssertTrue(
            waitUntil { panel.value as? String == "standard" },
            "⌘0 must reset directly to Standard")
        app.typeKey("-", modifierFlags: .command)
        XCTAssertTrue(
            waitUntil { panel.value as? String == "small" },
            "⌘- must step Standard → Small")

        let editButton = app.buttons["preview-edit-content"].firstMatch
        XCTAssertTrue(editButton.appears(within: 5))
        editButton.click()
        XCTAssertTrue(app.textViews["preview-content-field"].firstMatch.appears(within: 5))
        app.typeKey("=", modifierFlags: .command)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(
            panel.value as? String, "small",
            "⌘= must not change panel text size while editing inline")
    }

    /// Settings exposes the 4-step text size and 3-way content font pickers and persists both.
    @MainActor
    func testContentFontPreferencePersistsAcrossRelaunch() throws {
        let suite = "com.johnny4young.gancho.uitests.content-font.\(UUID().uuidString)"
        let settingsURL = try XCTUnwrap(URL(string: "gancho://settings"))
        let baseArgs = [
            "-regular-activation-for-ui-tests",
            "-open-deep-link-on-launch", settingsURL.absoluteString,
            "-ui-test-defaults-suite", suite,
            "-force-ephemeral-store", "-seed-sample-clips",
            "-opaque-panel-for-ui-test", "-suppress-storage-notice-for-ui-test",
            "-AppleLanguages", "(en)"
        ]

        var app = GanchoUITestApplication()
        defer { app.terminate() }
        app.launchArguments = baseArgs
        app.launch()
        waitForAppToStart(app)
        XCTAssertTrue(app.windows["Settings"].firstMatch.appears(within: 5))

        let textSize = app.radioGroups["panel-text-size"].firstMatch
        XCTAssertTrue(textSize.appears(within: 3))
        textSize.radioButtons["Comfortable"].click()
        XCTAssertEqual(textSize.radioButtons["Comfortable"].value as? Int, 1)

        let contentFont = app.radioGroups["panel-content-font"].firstMatch
        XCTAssertTrue(contentFont.appears(within: 3))
        XCTAssertEqual(contentFont.radioButtons["Geist"].value as? Int, 1)
        contentFont.radioButtons["System"].click()
        XCTAssertEqual(contentFont.radioButtons["System"].value as? Int, 1)

        app.terminate()

        app = GanchoUITestApplication()
        app.launchArguments = baseArgs + ["-preserve-ui-test-defaults"]
        app.launch()
        waitForAppToStart(app)
        XCTAssertTrue(app.windows["Settings"].firstMatch.appears(within: 5))
        let persistedSize = app.radioGroups["panel-text-size"].firstMatch
        XCTAssertTrue(persistedSize.appears(within: 3))
        XCTAssertEqual(persistedSize.radioButtons["Comfortable"].value as? Int, 1)
        let persistedFont = app.radioGroups["panel-content-font"].firstMatch
        XCTAssertTrue(persistedFont.appears(within: 3))
        XCTAssertEqual(
            persistedFont.radioButtons["System"].value as? Int, 1,
            "Content font selection must survive relaunch")
    }

    @MainActor
    private func activateForInput(_ app: XCUIApplication) throws {
        app.activate()
        guard app.wait(for: .runningForeground, timeout: 5) else {
            throw NSError(
                domain: "PanelDisplayPreferences", code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "The isolated app must be frontmost before sending panel input"
                ])
        }
        try SynthesizedInput.requireForeground(app)
    }

    @MainActor
    private func launchWithPanel(extraArguments: [String]) -> XCUIApplication {
        let app = GanchoUITestApplication()
        app.launchArguments = ["-open-panel-on-launch"]
        app.launchArguments += extraArguments
        app.launch()
        waitForAppToStart(app)
        _ = app.wait(for: .runningForeground, timeout: 5)
        return app
    }

    @MainActor
    private func waitForAppToStart(_ app: XCUIApplication) {
        let deadline = Date().addingTimeInterval(5)
        while app.state == .notRunning && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 5,
        pollInterval: TimeInterval = 0.1,
        _ condition: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(pollInterval))
        }
        return condition()
    }

    @MainActor
    private func waitForPanelWidth(
        in app: XCUIApplication, matching condition: @escaping (CGFloat) -> Bool
    ) -> Bool {
        waitUntil(timeout: 10) { condition(self.historyPanel(in: app).frame.width) }
    }

    @MainActor
    private func historyPanel(in app: XCUIApplication) -> XCUIElement {
        // NSPanel is exposed as a Dialog rather than a Window on macOS 26.
        app.descendants(matching: .any)["history-panel"].firstMatch
    }

    /// The segmented size control shows the remembered preset before switching.
    @MainActor
    private func choosePanelSize(
        _ preset: String, afterVerifying current: String, in app: XCUIApplication
    ) {
        let panelSize = app.radioGroups["panel-size"].firstMatch
        XCTAssertTrue(panelSize.appears(within: 3))
        XCTAssertEqual(
            panelSize.radioButtons[current].value as? Int, 1,
            "the remembered preset must show as selected")
        panelSize.radioButtons[preset].click()
    }
}

extension PanelDisplayPreferencesUITests {
    /// Settings exposes "Move pasted item to top" (off by default) and persists it across relaunch.
    @MainActor
    func testMovePastedToTopPersistsAcrossRelaunch() throws {
        let suite = "com.johnny4young.gancho.uitests.move-pasted.\(UUID().uuidString)"
        let settingsURL = try XCTUnwrap(URL(string: "gancho://settings"))
        let baseArgs = [
            "-regular-activation-for-ui-tests",
            "-open-deep-link-on-launch", settingsURL.absoluteString,
            "-ui-test-defaults-suite", suite,
            "-force-ephemeral-store", "-seed-sample-clips",
            "-opaque-panel-for-ui-test", "-suppress-storage-notice-for-ui-test",
            "-AppleLanguages", "(en)"
        ]

        var app = GanchoUITestApplication()
        defer { app.terminate() }
        app.launchArguments = baseArgs
        app.launch()
        waitForAppToStart(app)
        XCTAssertTrue(app.windows["Settings"].firstMatch.appears(within: 5))

        let toggle = app.switches["panel-move-pasted-to-top"].firstMatch
        XCTAssertTrue(toggle.appears(within: 5))
        XCTAssertEqual(switchState(toggle), 0, "Move pasted item to top must default off")
        try enableMovePastedToggle(in: app)

        app.terminate()
        app = GanchoUITestApplication()
        app.launchArguments = baseArgs + ["-preserve-ui-test-defaults"]
        app.launch()
        waitForAppToStart(app)
        XCTAssertTrue(app.windows["Settings"].firstMatch.appears(within: 5))
        let persisted = app.switches["panel-move-pasted-to-top"].firstMatch
        XCTAssertTrue(persisted.appears(within: 5))
        XCTAssertTrue(
            waitUntil(timeout: 3) { self.switchState(persisted) == 1 },
            "Move pasted item to top must survive relaunch")
    }

    /// Pasting an older clip keeps capture order while the toggle is off, and
    /// floats it under Today once the toggle is enabled.
    @MainActor
    func testMovePastedToTopReordersAfterPaste() throws {
        let suite = "com.johnny4young.gancho.uitests.move-pasted-order.\(UUID().uuidString)"
        let settingsURL = try XCTUnwrap(URL(string: "gancho://settings"))
        let commandToken = UUID().uuidString
        let app = GanchoUITestApplication()
        defer { app.terminate() }
        app.launchArguments = [
            "-regular-activation-for-ui-tests", "-command-nonce", commandToken,
            "-open-deep-link-on-launch", settingsURL.absoluteString,
            "-use-temp-durable-store", "-seed-move-pasted-clips",
            "-start-capture-paused", "-ui-test-paste-sink", "pasted",
            "-telemetry-consent", "disabled",
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-suppress-storage-notice-for-ui-test", "-AppleLanguages", "(en)",
            "-ui-test-defaults-suite", suite
        ]
        app.launch()
        waitForAppToStart(app)
        XCTAssertTrue(app.windows["Settings"].firstMatch.appears(within: 5))

        GanchoUITestCommands.post("openPanel", token: commandToken)
        let panel = historyPanel(in: app)
        XCTAssertTrue(panel.appears(within: 10))
        let older = clipRow(containing: "Older archive note", in: app)
        let newer = clipRow(containing: "Fresh today clip", in: app)
        XCTAssertTrue(older.appears(within: 10) && newer.appears(within: 10))
        XCTAssertEqual(newer.value as? String, "⌘1")
        XCTAssertEqual(older.value as? String, "⌘2")

        // Paste older clip with toggle OFF: order stays by capture time.
        try activateForInput(app)
        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(waitUntil { !panel.exists }, "pasting must dismiss the panel")
        GanchoUITestCommands.post("openPanel", token: commandToken)
        XCTAssertTrue(panel.appears(within: 5))
        XCTAssertTrue(older.appears(within: 5) && newer.appears(within: 5))
        XCTAssertTrue(
            waitUntil {
                newer.exists && older.exists
                    && newer.value as? String == "⌘1" && older.value as? String == "⌘2"
            },
            "capture order must stay stable when Move pasted item to top is off")

        // Enable the toggle in Settings and verify the reused older clip floats to Today (⌘1).
        try activateForInput(app)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntil { !panel.exists })
        try enableMovePastedToggle(in: app)

        GanchoUITestCommands.post("openPanel", token: commandToken)
        XCTAssertTrue(panel.appears(within: 5))
        XCTAssertTrue(older.appears(within: 5) && newer.appears(within: 5))
        XCTAssertTrue(
            waitUntil {
                older.exists && newer.exists
                    && older.value as? String == "⌘1" && newer.value as? String == "⌘2"
            },
            "pasted older clip must move to the top once Move pasted item to top is on")
        let headers = app.descendants(matching: .any).matching(identifier: "panel-section-header")
            .allElementsBoundByIndex
        XCTAssertEqual(headers.count, 1, "both clips must now live under Today without duplicates")
    }

    @MainActor
    private func enableMovePastedToggle(in app: XCUIApplication) throws {
        let toggle = app.switches["panel-move-pasted-to-top"].firstMatch
        XCTAssertTrue(toggle.appears(within: 5))
        try activateForInput(app)
        toggle.click()
        if !waitUntil(timeout: 3, { self.switchState(toggle) == 1 }) { toggle.click() }
        XCTAssertTrue(waitUntil(timeout: 3) { self.switchState(toggle) == 1 })
    }

    @MainActor
    private func clipRow(containing substring: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(NSPredicate(format: "label CONTAINS %@", substring)).firstMatch
    }

    @MainActor
    private func switchState(_ element: XCUIElement) -> Int? {
        (element.value as? Int) ?? (element.value as? String).flatMap(Int.init)
    }
}
