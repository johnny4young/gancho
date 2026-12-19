import XCTest

final class MarkdownTablePreviewUITests: XCTestCase {
    private static let seededMarkdown = """
        Release summary:

        | Service | Latency | Region | Status | Notes |
        | :--- | ---: | :---: | --- | --- |
        | **Auth** | 12 ms | us-east | Ready | Handles `a \\| b` |
        | Search | 28 ms | eu-west | Ready | Indexed |
        """

    @MainActor
    func testPeekRendersMarkdownTableAndPreservesRawSource() throws {
        let suite = "com.johnny4young.gancho.uitests.markdown-table.\(UUID().uuidString)"
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch",
            "-ui-test-defaults-suite", suite,
            "-suppress-storage-notice-for-ui-test",
            "-use-temp-durable-store", "-seed-markdown-table",
            "-force-free-tier", "-start-capture-paused",
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-panel-text-size", "large",
            "-AppleLanguages", "(en)"
        ]
        app.launch()
        app.activate()
        defer {
            app.terminate()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }

        let panel = app.dialogs["history-panel"].firstMatch
        guard panel.appears(within: 10) else {
            throw XCTSkip("history panel is not reachable on this runner")
        }
        let row = app.descendants(matching: .any).matching(identifier: "clip-row").firstMatch
        XCTAssertTrue(row.appears(within: 10), "seeded markdown table row must appear")
        row.click()

        let table = app.descendants(matching: .any)["markdown-table"].firstMatch
        assertRenderedTableAndDock(in: app, panel: panel, table: table)
        assertRawToggleAndEditPreservesSource(in: app, table: table)
    }

    @MainActor
    private func assertRenderedTableAndDock(
        in app: XCUIApplication, panel: XCUIElement, table: XCUIElement
    ) {
        XCTAssertTrue(table.appears(within: 5), "ClipPeek must render GFM table structure")
        // `.isHeader` exposes text via `label` on macOS 26 and `value` on macOS 27.
        let headerCell = table.descendants(matching: .any)
            .matching(NSPredicate(format: "value == %@ OR label == %@", "Service", "Service"))
            .firstMatch
        let rightCell = table.staticTexts.matching(NSPredicate(format: "value == %@", "12 ms"))
            .firstMatch
        let escapedCell = table.staticTexts.matching(
            NSPredicate(format: "value == %@", "Handles a | b")
        ).firstMatch
        XCTAssertTrue(headerCell.appears(within: 3))
        XCTAssertTrue(rightCell.appears(within: 3))
        XCTAssertTrue(escapedCell.appears(within: 3))

        let dock = app.descendants(matching: .any)["peek-dock"].firstMatch
        XCTAssertTrue(dock.appears(within: 3), "peek dock must remain present")
        XCTAssertFalse(panel.frame.isEmpty)
        XCTAssertFalse(dock.frame.isEmpty)
        XCTAssertTrue(panel.frame.contains(dock.frame), "Wide table must not push dock offscreen")
    }

    @MainActor
    private func assertRawToggleAndEditPreservesSource(
        in app: XCUIApplication, table: XCUIElement
    ) {
        let toggle = app.buttons["preview-markdown-toggle"].firstMatch
        XCTAssertTrue(toggle.appears(within: 5))
        toggle.click()
        XCTAssertTrue(table.waitForNonexistence(timeout: 3), "Raw mode hides rendered table")
        let rawContent = app.staticTexts.matching(
            NSPredicate(
                format: "identifier == 'preview-content' AND value CONTAINS %@",
                "| Service | Latency |")
        ).firstMatch
        XCTAssertTrue(rawContent.appears(within: 3))

        toggle.click()
        XCTAssertTrue(table.appears(within: 3), "Preview mode restores rendered table")

        let edit = app.buttons["preview-edit-content"].firstMatch
        XCTAssertTrue(edit.appears(within: 3))
        edit.click()
        let field = app.textViews["preview-content-field"].firstMatch
        XCTAssertTrue(field.appears(within: 3))
        XCTAssertEqual(field.value as? String, Self.seededMarkdown)
        let cancel = app.buttons["preview-cancel-content"].firstMatch
        XCTAssertTrue(cancel.appears(within: 3))
        cancel.click()
        XCTAssertTrue(table.appears(within: 3))
    }
}
