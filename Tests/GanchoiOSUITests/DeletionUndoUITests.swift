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
    private func linkRow(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'clip-row' AND label CONTAINS %@", "example.com")
        ).firstMatch
    }

    @MainActor
    private func deleteFromDetail(_ row: XCUIElement, in app: XCUIApplication) throws {
        try row.requireHittable(within: 10, "the seeded link must be listed")
        row.tap()
        let delete = app.buttons["detail-delete"].firstMatch
        try delete.requireHittable(within: 5, "the detail docks Delete")
        delete.tap()
    }

    @MainActor
    private func launch(undoWindow seconds: Int) throws -> XCUIApplication {
        let app = XCUIApplication()
        // The seed lands after launch, and a runner can drop the arguments:
        // relaunch once rather than test against an empty list.
        for _ in 0..<2 {
            app.terminate()
            app.launchArguments = [
                "-skip-welcome-on-launch", "-use-temp-durable-store", "-AppleLanguages", "(en)",
                "-seed-home-v4", "-ui-test-undo-window", "\(seconds)"
            ]
            app.launch()
            if linkRow(in: app).appears(within: 8) { return app }
        }
        return try XCTUnwrap(
            nil as XCUIApplication?, "the seeded home did not load after one retry")
    }
}
