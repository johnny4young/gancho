import XCTest

final class DevActionChainingUITests: XCTestCase {
    @MainActor
    func testDevActionsChainKeepTheLastValidOutputAndClose() throws {
        continueAfterFailure = false
        let app = launchChainingPanel()
        defer { app.terminate() }
        app.activate()
        try SynthesizedInput.requireForeground(app)

        let rows = app.descendants(matching: .any).matching(identifier: "clip-row")
        XCTAssertTrue(rows.firstMatch.waitForHittable(timeout: 10))
        let initialClipCount = rows.count
        rows.firstMatch.click()

        runTransform("transform-row-dev-base64Decode", in: app)
        let pipeline = app.descendants(matching: .any)["transform-pipeline"].firstMatch
        XCTAssertTrue(pipeline.appears(within: 5))
        let chips = app.descendants(matching: .any).matching(identifier: "transform-step-chip")
        XCTAssertEqual(chips.count, 1)

        // ⌘K appends to the chain; Pretty-print JSON and Sort JSON keys are offered for the decoded output.
        let transform = app.buttons["transform-button"].firstMatch
        XCTAssertTrue(transform.appears(within: 5))
        transform.click()
        let filter = app.textFields["transform-filter"].firstMatch
        XCTAssertTrue(filter.appears(within: 5))
        try typeTextReliably("json", into: filter, in: app)
        XCTAssertTrue(app.buttons["transform-row-dev-jsonSortKeys"].firstMatch.appears(within: 5))
        let prettyRow = app.buttons["transform-row-dev-jsonPretty"].firstMatch
        XCTAssertTrue(prettyRow.appears(within: 5))
        prettyRow.click()
        XCTAssertTrue(chips.element(boundBy: 1).appears(within: 5))
        XCTAssertEqual(chips.count, 2)

        let afterBox = app.descendants(matching: .any)["transform-after"].firstMatch
        let expectedPretty = "\"b\": 2,\n  \"a\": 1"
        let prettyPredicate = NSPredicate(
            format: "value CONTAINS %@ OR label CONTAINS %@", expectedPretty, expectedPretty)
        XCTAssertTrue(
            afterBox.staticTexts.matching(prettyPredicate).firstMatch.appears(within: 5))

        let copyResult = app.buttons["transform-copy-result"].firstMatch
        XCTAssertTrue(copyResult.isHittable)
        // The paste sink keeps the real clipboard untouched; the toast proves the copy ran.
        copyResult.click()
        XCTAssertTrue(
            app.descendants(matching: .any)["gancho-toast"].firstMatch.appears(within: 5))
        XCTAssertEqual(rows.count, initialClipCount)

        // A failing step joins the chain but keeps the output before it.
        try runFilteredTransform("decode jwt", rowID: "transform-row-dev-decodeJWT", in: app)
        XCTAssertTrue(chips.element(boundBy: 2).appears(within: 5))
        XCTAssertTrue(
            afterBox.staticTexts.matching(prettyPredicate).firstMatch.exists,
            "previous valid output must remain on screen")
        XCTAssertFalse(app.buttons["transform-paste-result"].firstMatch.exists)

        app.buttons["transform-close"].firstMatch.click()
        XCTAssertTrue(pipeline.waitForNonexistence(timeout: 5))
    }

    @MainActor
    private func runTransform(_ rowID: String, in app: XCUIApplication) {
        let transform = app.buttons["transform-button"].firstMatch
        XCTAssertTrue(transform.appears(within: 5))
        transform.click()
        let row = app.buttons[rowID].firstMatch
        XCTAssertTrue(row.appears(within: 5))
        row.click()
    }

    @MainActor
    private func runFilteredTransform(
        _ query: String, rowID: String, in app: XCUIApplication
    ) throws {
        let transform = app.buttons["transform-button"].firstMatch
        XCTAssertTrue(transform.appears(within: 5))
        transform.click()
        let filter = app.textFields["transform-filter"].firstMatch
        XCTAssertTrue(filter.appears(within: 5))
        try typeTextReliably(query, into: filter, in: app)
        let row = app.buttons[rowID].firstMatch
        XCTAssertTrue(row.appears(within: 5))
        row.click()
    }

    @MainActor
    private func launchChainingPanel() -> GanchoUITestApplication {
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-use-temp-durable-store",
            "-seed-dev-action-chaining", "-force-free-tier", "-start-capture-paused",
            "-AppleLanguages", "(en)", "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-suppress-storage-notice-for-ui-test", "-telemetry-consent", "disabled",
            "-panel-content-width", "720", "-panel-content-height", "640",
            "-ui-test-paste-sink", "copy-only",
            "-ui-test-defaults-suite",
            "com.johnny4young.gancho.uitests.dev-action-chaining.\(UUID().uuidString)"
        ]
        app.launch()
        return app
    }
}
