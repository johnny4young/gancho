import XCTest

/// Deleting a clip hides it at once and offers Undo until the delete commits.
/// `-ui-test-undo-window` is a DEBUG-only hook on a throwaway store.
final class DeletionUndoUITests: XCTestCase {
    @MainActor
    func testUndoBringsADeletedClipBack() throws {
        // A window no runner can outlast, so the banner is there to tap.
        let app = try launch(undoWindow: 120)
        defer { app.terminate() }
        let row = linkRow(in: app)
        try deleteFromDetail(row, in: app)

        XCTAssertTrue(row.waitForNonexistence(timeout: 5), "the row leaves the list at once")
        let undo = app.buttons["deletion-undo-action"].firstMatch
        try undo.requireHittable(within: 5, "a delete offers Undo")
        undo.tap()

        XCTAssertTrue(row.appears(within: 5), "Undo puts the clip back")
        XCTAssertTrue(undo.waitForNonexistence(timeout: 5), "the banner leaves with the undo")
    }

    @MainActor
    func testTheDeleteCommitsWhenItsWindowCloses() throws {
        let app = try launch(undoWindow: 1)
        defer { app.terminate() }
        let row = linkRow(in: app)
        try deleteFromDetail(row, in: app)

        // Not the banner's appearance: a runner can miss a one-second view.
        let banner = app.descendants(matching: .any)["deletion-undo"].firstMatch
        XCTAssertTrue(banner.waitForNonexistence(timeout: 20), "the banner closes with the window")
        // The list reloads from the store after the commit, so a clip that was
        // only hidden would be back by now.
        XCTAssertTrue(row.waitForNonexistence(timeout: 5), "the clip is gone for good")
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "clip-row").firstMatch
                .appears(within: 5), "the other clips are still listed")
    }

    @MainActor
    func testASnippetDeletedFromTheBoardsSheetCanBeUndoneThere() throws {
        let app = try launch(undoWindow: 600)
        defer { app.terminate() }
        app.buttons["boards-home-open"].firstMatch.tap()
        let snippet = app.buttons["boards-home-snippet"].firstMatch
        for _ in 0..<3 where !(snippet.exists && snippet.isHittable) { app.swipeUp() }
        try deleteFromDetail(snippet, in: app)

        XCTAssertTrue(snippet.waitForNonexistence(timeout: 5), "the sheet drops the snippet")
        // The list under the sheet keeps its own, out of reach.
        let undos = app.buttons.matching(identifier: "deletion-undo-action")
        XCTAssertTrue(undos.element(boundBy: 1).appears(within: 5), "the sheet has its own Undo")
        let undo = try XCTUnwrap(undos.allElementsBoundByIndex.first { $0.isHittable })
        let sheet = XCTAttachment(screenshot: app.screenshot())
        sheet.name = "boards-sheet-undo"
        sheet.lifetime = .keepAlways
        add(sheet)
        undo.tap()

        XCTAssertTrue(snippet.appears(within: 5), "Undo puts the snippet back")
    }

    /// A delete waiting for Undo is still in the store, so it still holds its pin.
    @MainActor
    func testDeletingAPinAtTheLimitMakesRoomForAnother() throws {
        let app = try launch(
            undoWindow: 600, extraArguments: ["-seed-home-pin-limit", "-force-free-tier"])
        defer { app.terminate() }
        try deleteFromDetail(clipRow("Ship the onboarding", in: app), in: app)
        let link = linkRow(in: app)
        for _ in 0..<6 where !(link.exists && link.isHittable) { app.swipeUp() }
        try link.requireHittable(within: 5, "the unpinned link must be listed")
        link.tap()
        let pin = app.buttons["detail-pin"].firstMatch
        try pin.requireHittable(within: 5, "the detail docks Pin")
        XCTAssertEqual(pin.label, "Pin")
        pin.tap()

        let pinned = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == 'Pinned'"), object: pin)
        XCTAssertEqual(XCTWaiter().wait(for: [pinned], timeout: 10), .completed)
    }

    @MainActor
    private func linkRow(in app: XCUIApplication) -> XCUIElement {
        clipRow("example.com", in: app)
    }

    @MainActor
    private func clipRow(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'clip-row' AND label CONTAINS %@", text)
        ).firstMatch
    }

    @MainActor
    private func deleteFromDetail(_ row: XCUIElement, in app: XCUIApplication) throws {
        try row.requireHittable(within: 10, "the clip to delete must be listed")
        row.tap()
        let delete = app.buttons["detail-delete"].firstMatch
        try delete.requireHittable(within: 5, "the detail docks Delete")
        delete.tap()
    }

    @MainActor
    private func launch(
        undoWindow seconds: Int, extraArguments: [String] = []
    ) throws -> XCUIApplication {
        let app = XCUIApplication()
        // The seed lands after launch, and a runner can drop the arguments:
        // relaunch once rather than test against an empty list.
        for _ in 0..<2 {
            app.terminate()
            app.launchArguments =
                [
                    "-skip-welcome-on-launch", "-use-temp-durable-store", "-AppleLanguages", "(en)",
                    "-seed-home-v4", "-ui-test-undo-window", "\(seconds)"
                ] + extraArguments
            app.launch()
            if clipRow("Ship the onboarding", in: app).appears(within: 8) { return app }
        }
        return try XCTUnwrap(
            nil as XCUIApplication?, "the seeded home did not load after one retry")
    }
}
