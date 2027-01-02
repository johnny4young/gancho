import XCTest

final class ImageTextUITests: XCTestCase {
    @MainActor
    func testOpeningAnImageReadsItsLinesAndHoldsTheSecretBack() throws {
        let app = try launchSeededApp()
        defer { app.terminate() }

        app.descendants(matching: .any).matching(identifier: "clip-row").firstMatch.tap()
        let copyImage = app.buttons["detail-copy"].firstMatch
        XCTAssertTrue(copyImage.appears(within: 5))
        XCTAssertEqual(copyImage.label, "Copy image")
        XCTAssertTrue(app.buttons["detail-board"].firstMatch.exists)
        XCTAssertFalse(
            app.buttons["detail-save-snippet"].firstMatch.exists,
            "an image can't become a snippet, so it shows no Snippet")
        XCTAssertTrue(
            app.descendants(matching: .any)["detail-ocr-region-4"].firstMatch
                .appears(within: 60), "recognition never finished")
        for line in 1...4 {
            XCTAssertTrue(
                app.descendants(matching: .any)["detail-ocr-region-\(line)"].firstMatch.exists,
                "region \(line)")
        }
        // The rows sit under Copy: raise the sheet, then scroll to them.
        let secretLine = app.descendants(matching: .any)["detail-ocr-line-4"].firstMatch
        drag(app, from: 0.85, to: 0.3)
        for _ in 0..<3 where !(secretLine.exists && secretLine.isHittable) {
            drag(app, from: 0.8, to: 0.55)
        }
        XCTAssertTrue(secretLine.appears(within: 2))
        XCTAssertFalse(app.descendants(matching: .any)["detail-ocr-line-5"].firstMatch.exists)
        XCTAssertFalse(secretLine.label.contains("AKIA"), "the key must start masked")
        XCTAssertFalse(app.descendants(matching: .any)["detail-ocr-translate"].firstMatch.exists)

        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label == 'Open gancho.app'")).firstMatch
                .exists, "the link line offers its link")
        let copyAll = app.buttons["detail-ocr-copy-all"].firstMatch
        XCTAssertTrue(copyAll.label.contains("3"), copyAll.label)
        app.buttons["detail-ocr-reveal-4"].firstMatch.tap()
        XCTAssertTrue(
            app.buttons["detail-ocr-copy-line-4"].firstMatch.appears(within: 2))
        XCTAssertTrue(copyAll.label.contains("4"), copyAll.label)
    }

    @MainActor
    func testSaveLeavesTheHeldLineOut() throws {
        let app = try launchSeededApp()
        defer { app.terminate() }

        saveImageText(in: app)

        let saved = savedRow(in: app)
        XCTAssertTrue(saved.appears(within: 5), "the saved text clip")
        XCTAssertFalse(saved.label.contains("AKIA"), saved.label)
    }

    /// The second save dedupes against the stored row, so a delete still waiting
    /// for its undo window would take the new save with it.
    @MainActor
    func testSavingADeletedTextAgainKeepsIt() throws {
        // A window no runner can outlast: only the save may close it.
        let app = try launchSeededApp(extraArguments: ["-ui-test-undo-window", "600"])
        defer { app.terminate() }
        saveImageText(in: app)
        let saved = savedRow(in: app)
        try saved.requireHittable(within: 5, "the saved text clip")
        saved.tap()
        let delete = app.buttons["detail-delete"].firstMatch
        try delete.requireHittable(within: 5, "the detail docks Delete")
        delete.tap()
        XCTAssertTrue(saved.waitForNonexistence(timeout: 5), "the row leaves the list at once")
        let undo = app.buttons["deletion-undo-action"].firstMatch
        XCTAssertTrue(undo.appears(within: 5), "the delete can still be undone")

        saveImageText(in: app)

        XCTAssertTrue(saved.appears(within: 5), "the new save must be listed")
        XCTAssertFalse(undo.exists, "the save closed the undo window")
    }

    @MainActor
    private func savedRow(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'clip-row' AND label CONTAINS 'Hola Gancho'")
        ).firstMatch
    }

    /// Opens the first clip, which must be the image, and saves its text.
    @MainActor
    private func saveImageText(in app: XCUIApplication) {
        app.descendants(matching: .any).matching(identifier: "clip-row").firstMatch.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["detail-ocr-region-4"].firstMatch
                .appears(within: 60), "recognition never finished")
        drag(app, from: 0.85, to: 0.3)
        let save = app.buttons["detail-ocr-save"].firstMatch
        for _ in 0..<4 where !(save.exists && save.isHittable) {
            drag(app, from: 0.8, to: 0.55)
        }
        save.tap()
        app.buttons["Done"].firstMatch.tap()
    }

    /// Raises the detail sheet, then scrolls it, by screen fraction.
    @MainActor
    private func drag(_ app: XCUIApplication, from start: CGFloat, to end: CGFloat) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: start)).press(
            forDuration: 0.05,
            thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: end)))
    }

    @MainActor
    private func launchSeededApp(
        extraArguments: [String] = []
    ) throws -> XCUIApplication {
        try requirePhoneIdiom("detail sheet drag flow is iPhone only")
        let app = XCUIApplication()
        for _ in 0..<2 {
            app.terminate()
            app.launchArguments =
                [
                    "-skip-welcome-on-launch", "-use-temp-durable-store", "-seed-image-text",
                    "-force-free-tier", "-AppleLanguages", "(en)"
                ] + extraArguments
            app.launch()
            let row = app.descendants(matching: .any).matching(identifier: "clip-row").firstMatch
            if row.appears(within: 8) { return app }
        }
        return try XCTUnwrap(
            nil as XCUIApplication?,
            "the isolated image-text fixture did not become available after one retry")
    }
}
