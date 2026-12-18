import AppKit
import XCTest

final class DevActionChainingUITests: XCTestCase {
    private static let seededBase64 = Data(#"{"b":2,"a":1}"#.utf8).base64EncodedString()
    @MainActor
    func testDevActionsChainRecoverErrorsStepBackAndReset() throws {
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
        XCTAssertTrue(
            app.descendants(matching: .any)["transform-pipeline"].firstMatch.appears(within: 5))
        let chips = app.descendants(matching: .any).matching(identifier: "transform-step-chip")
        XCTAssertEqual(chips.count, 1)

        // Pretty-print JSON surfaces directly for the decoded JSON output.
        runTransform("transform-row-dev-jsonPretty", in: app)
        XCTAssertTrue(chips.element(boundBy: 1).appears(within: 5))
        XCTAssertEqual(chips.count, 2)

        let afterBox = app.descendants(matching: .any)["transform-after"].firstMatch
        let prettyPredicate = NSPredicate(
            format: "value CONTAINS %@ OR label CONTAINS %@", "\"a\" : 1", "\"a\" : 1")
        XCTAssertTrue(
            afterBox.staticTexts.matching(prettyPredicate).firstMatch.appears(within: 5))

        // Invalid step fails cleanly while preserving prior valid output and chain.
        try runFilteredTransform("decode jwt", rowID: "transform-row-dev-decodeJWT", in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["transform-error"].firstMatch.appears(within: 5))
        XCTAssertEqual(chips.count, 2, "failed step must not enter the active chain")
        XCTAssertTrue(
            afterBox.staticTexts.matching(prettyPredicate).firstMatch.exists,
            "previous valid output must remain intact")

        verifyCopyPasteAndUnwind(
            app: app, rows: rows, initialClipCount: initialClipCount, chips: chips,
            afterBox: afterBox)
    }

    @MainActor
    private func verifyCopyPasteAndUnwind(
        app: XCUIApplication, rows: XCUIElementQuery, initialClipCount: Int,
        chips: XCUIElementQuery, afterBox: XCUIElement
    ) {
        XCTAssertTrue(app.buttons["transform-paste-result"].firstMatch.isHittable)
        let copyResult = app.buttons["transform-copy-result"].firstMatch
        XCTAssertTrue(copyResult.isHittable)
        copyResult.click()
        let copyDeadline = Date().addingTimeInterval(3)
        var copied = NSPasteboard.general.string(forType: .string) ?? ""
        while !copied.contains("\"a\" : 1"), Date() < copyDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            copied = NSPasteboard.general.string(forType: .string) ?? ""
        }
        XCTAssertTrue(copied.contains("\"a\" : 1"), "Copy result must write transformed JSON")
        XCTAssertEqual(rows.count, initialClipCount)

        let stepBack = app.buttons["transform-step-back"].firstMatch
        XCTAssertTrue(stepBack.isHittable)
        stepBack.click()
        XCTAssertTrue(
            app.descendants(matching: .any)["transform-error"].firstMatch.waitForNonexistence(
                timeout: 3))
        XCTAssertEqual(chips.count, 1)
        let decodedPredicate = NSPredicate(
            format: "value CONTAINS %@ OR label CONTAINS %@",
            #"{"b":2,"a":1}"#, #"{"b":2,"a":1}"#)
        XCTAssertTrue(
            afterBox.staticTexts.matching(decodedPredicate).firstMatch.appears(within: 5))

        let reset = app.buttons["transform-reset"].firstMatch
        XCTAssertTrue(reset.isHittable)
        reset.click()
        XCTAssertTrue(chips.firstMatch.waitForNonexistence(timeout: 5))
        XCTAssertTrue(
            app.descendants(matching: .any)["transform-original-chip"].firstMatch.appears(within: 5)
        )
        XCTAssertEqual(chips.count, 0)
        let originalPredicate = NSPredicate(
            format: "value CONTAINS %@ OR label CONTAINS %@",
            Self.seededBase64, Self.seededBase64)
        XCTAssertTrue(
            afterBox.staticTexts.matching(originalPredicate).firstMatch.appears(within: 5))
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
