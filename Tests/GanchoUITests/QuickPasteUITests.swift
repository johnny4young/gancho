import XCTest

/// End-to-end UI checks for the cursor-anchored Quick Paste mini-list.
final class QuickPasteUITests: XCTestCase {
    @MainActor
    func testQuickPasteShowsCompactNumberedRowsNavigatesAndDismissesOnEscape() throws {
        let app = launchQuickPaste(
            storeFlag: "-use-temp-durable-store",
            extraArguments: ["-seed-panel-sections"])
        defer { app.terminate() }

        let panel = app.descendants(matching: .any)["quick-paste-panel"].firstMatch
        XCTAssertTrue(panel.appears(within: 8))

        let rows = panel.descendants(matching: .any).matching(identifier: "clip-row")
        XCTAssertTrue(rows.element(boundBy: 8).appears(within: 5))
        XCTAssertEqual(rows.count, 9, "Quick Paste caps at nine visible rows")

        let badges = (0..<rows.count).compactMap { rows.element(boundBy: $0).value as? String }
        XCTAssertEqual(
            badges, ["1", "2", "3", "4", "5", "6", "7", "8", "9"],
            "Quick Paste badges must show plain numbers without Command symbol")
        XCTAssertTrue(rows.element(boundBy: 0).isSelected)

        try SynthesizedInput.requireForeground(app)
        app.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(
            waitForSelection(of: rows.element(boundBy: 1), timeout: 3),
            "Down arrow should advance Quick Paste selection")
        app.typeKey(.upArrow, modifierFlags: [])
        XCTAssertTrue(
            waitForSelection(of: rows.element(boundBy: 0), timeout: 3),
            "Up arrow should move Quick Paste selection back to row 1")

        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(panel.waitForNonexistence(timeout: 5), "Escape must close Quick Paste")
    }

    @MainActor
    func testQuickPasteShowsEmptyStateWhenHistoryIsEmpty() throws {
        let app = launchQuickPaste()
        defer { app.terminate() }

        let panel = app.descendants(matching: .any)["quick-paste-panel"].firstMatch
        XCTAssertTrue(panel.appears(within: 8))

        let empty = panel.descendants(matching: .any)["quick-paste-empty"].firstMatch
        XCTAssertTrue(empty.appears(within: 5))
        XCTAssertEqual(empty.value as? String ?? empty.label, "Nothing copied yet")
    }

    @MainActor
    func testQuickPasteMasksSensitiveClip() throws {
        let app = launchQuickPaste(
            storeFlag: "-use-temp-durable-store",
            extraArguments: ["-seed-peek-secret"])
        defer { app.terminate() }

        let panel = app.descendants(matching: .any)["quick-paste-panel"].firstMatch
        XCTAssertTrue(panel.appears(within: 8))

        let row = panel.descendants(matching: .any).matching(identifier: "clip-row").firstMatch
        XCTAssertTrue(row.appears(within: 5))
        XCTAssertFalse(
            row.label.contains("synthetic-peek-secret"),
            "Masked secret payload must never appear in Quick Paste row label: \(row.label)")
    }

    @MainActor
    func testQuickPasteNumberKeyPastesAndDismisses() throws {
        let app = launchQuickPaste(extraArguments: [
            "-seed-sample-clips",
            "-ui-test-paste-sink", "pasted",
            "-telemetry-consent", "disabled"
        ])
        defer { app.terminate() }

        let panel = app.descendants(matching: .any)["quick-paste-panel"].firstMatch
        XCTAssertTrue(panel.appears(within: 8))

        let rows = panel.descendants(matching: .any).matching(identifier: "clip-row")
        XCTAssertTrue(rows.element(boundBy: 2).appears(within: 5))
        XCTAssertEqual(rows.count, 3)

        try SynthesizedInput.requireForeground(app)
        app.typeKey("2", modifierFlags: [])
        XCTAssertTrue(
            panel.waitForNonexistence(timeout: 5),
            "Pressing digit 2 must paste the clip and dismiss Quick Paste")
    }

    @MainActor
    func testQuickPasteShortcutRecorderAppearsInGeneralSettings() throws {
        let app = try launchSettingsWindow(extraArguments: [
            "-use-temp-durable-store", "-start-capture-paused",
            "-AppleLanguages", "(en)",
            "-ui-test-defaults-suite",
            "com.johnny4young.gancho.uitests.qp-settings.\(UUID().uuidString)"
        ])
        defer { app.terminate() }

        let settings = app.windows["Settings"].firstMatch
        XCTAssertTrue(settings.appears(within: 5))
        let recorder = settings.descendants(matching: .any)
            .matching(identifier: "general-quick-paste-shortcut").firstMatch
        XCTAssertTrue(recorder.appears(within: 5))
        XCTAssertFalse(
            recorder.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "Quick paste recorder must expose a VoiceOver label")
    }

    @MainActor
    private func launchQuickPaste(
        storeFlag: String = "-force-ephemeral-store",
        extraArguments: [String] = []
    ) -> GanchoUITestApplication {
        let app = GanchoUITestApplication()
        app.launchArguments =
            [
                "-regular-activation-for-ui-tests",
                "-open-quick-paste-on-launch",
                storeFlag,
                "-start-capture-paused",
                "-force-capture-active",
                "-force-pasteboard-access-allowed",
                "-disable-screen-share-auto-pause",
                "-opaque-panel-for-ui-test",
                "-place-panel-for-ui-test",
                "-AppleLanguages", "(en)",
                "-ui-test-defaults-suite",
                "com.johnny4young.gancho.uitests.qp.\(UUID().uuidString)"
            ] + extraArguments
        app.launch()
        app.activate()
        return app
    }

    @MainActor
    private func waitForSelection(of element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "selected == YES")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}
