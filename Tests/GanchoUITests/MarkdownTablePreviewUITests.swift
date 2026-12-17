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
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch",
            "-ui-test-defaults-suite",
            "com.johnny4young.gancho.uitests.markdown-table.\(UUID().uuidString)",
            "-suppress-storage-notice-for-ui-test",
            "-use-temp-durable-store", "-seed-markdown-table",
            "-force-free-tier", "-start-capture-paused",
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-panel-text-size", "large",
            "-AppleLanguages", "(en)"
        ]
        app.launch()
        app.activate()
        defer { app.terminate() }

        let row = app.descendants(matching: .any).matching(identifier: "clip-row").firstMatch
        guard row.appears(within: 10) else {
            throw XCTSkip("seeded markdown table row is not reachable on this runner")
        }

        let table = app.descendants(matching: .any)["markdown-table"].firstMatch
        XCTAssertTrue(table.appears(within: 5), "ClipPeek must render GFM table structure")
        let headerCell = table.staticTexts.matching(NSPredicate(format: "value == %@", "Service"))
            .firstMatch
        let rightCell = table.staticTexts.matching(NSPredicate(format: "value == %@", "12 ms"))
            .firstMatch
        let escapedCell = table.staticTexts.matching(
            NSPredicate(format: "value == %@", "Handles a | b")
        ).firstMatch
        XCTAssertTrue(headerCell.appears(within: 3))
        XCTAssertTrue(rightCell.appears(within: 3))
        XCTAssertTrue(escapedCell.appears(within: 3))

        let panel = app.dialogs["history-panel"].firstMatch
        let dock = app.descendants(matching: .any)["peek-dock"].firstMatch
        XCTAssertTrue(panel.frame.contains(dock.frame), "Wide table must not push dock offscreen")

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
        app.buttons["preview-cancel-content"].firstMatch.click()
        XCTAssertTrue(table.appears(within: 3))
    }
}
