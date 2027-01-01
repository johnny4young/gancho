import XCTest

/// Verifies scoped "Not a secret" checklist selection on iOS.
final class ScopedNotSecretUITests: XCTestCase {
    @MainActor
    func testMultiSecretChecklistPartialAllowAndFinalDemotion() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-use-temp-durable-store", "-skip-onboarding", "-seed-multi-secret",
            "-AppleLanguages", "(en)"
        ]
        app.launch()
        defer { app.terminate() }

        let clipRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] 'secret'")).firstMatch
        XCTAssertTrue(clipRow.appears(within: 10))
        clipRow.tap()

        let reason = app.descendants(matching: .any)["detail-secret-reason"].firstMatch
        XCTAssertTrue(reason.appears(within: 5))
        XCTAssertTrue(
            reason.label.contains("+1 more"),
            "expected multi-finding caption, got: \(reason.label)")

        let notSecret = app.buttons["detail-not-secret"].firstMatch
        expandDetail(in: app)
        tapClearOfDock(notSecret, in: app)

        let confirm = app.buttons["detail-not-secret-confirm"].firstMatch
        XCTAssertTrue(confirm.appears(within: 5), "two findings must open the checklist")
        XCTAssertFalse(confirm.isEnabled, "confirm must start disabled with nothing checked")

        let first = app.buttons["detail-not-secret-finding-0"].firstMatch
        XCTAssertTrue(first.appears(within: 3))
        first.tap()
        XCTAssertTrue(confirm.isEnabled)
        confirm.tap()

        XCTAssertTrue(first.waitForNonexistence(timeout: 5), "the checklist must close")
        let notice = app.descendants(matching: .any)["detail-not-secret-notice"].firstMatch
        XCTAssertTrue(notice.appears(within: 5))
        // The caption reloads on its own after the notice.
        let updated = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND NOT (label CONTAINS '+1 more')"),
            object: reason)
        XCTAssertEqual(
            XCTWaiter.wait(for: [updated], timeout: 5), .completed,
            "caption should update after partial allow")

        tapClearOfDock(notSecret, in: app)
        // The system dialog may drop the identifier; the row shares its label.
        let dialogConfirm = app.buttons.matching(
            NSPredicate(format: "label == 'Not a secret' AND identifier != 'detail-not-secret'")
        ).firstMatch
        XCTAssertTrue(dialogConfirm.appears(within: 5), "one finding must ask in a dialog")
        XCTAssertFalse(first.exists, "one finding must not open the checklist")
        dialogConfirm.tap()
        XCTAssertTrue(notSecret.waitForNonexistence(timeout: 5))
        XCTAssertTrue(
            app.buttons["detail-copy"].firstMatch.exists, "the detail must still be open")
        XCTAssertFalse(reason.exists, "a demoted clip has no secret caption")
    }

    /// At half height the secret actions sit under the docked Copy bar.
    @MainActor
    private func expandDetail(in app: XCUIApplication) {
        let grabber = app.buttons["Sheet Grabber"].firstMatch
        guard grabber.appears(within: 5) else { return }
        grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(
                forDuration: 0.1,
                thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)))
    }

    /// A tap on a row under the dock lands on Copy, which closes the detail.
    @MainActor
    private func tapClearOfDock(_ element: XCUIElement, in app: XCUIApplication) {
        let detail = app.collectionViews.matching(
            NSPredicate(format: "identifier != %@", "capture-screen")
        ).firstMatch
        let dock = app.buttons["detail-copy"].firstMatch
        XCTAssertTrue(dock.appears(within: 5))
        for _ in 0..<4
        where !element.exists || !element.isHittable || element.frame.maxY > dock.frame.minY {
            detail.swipeUp()
        }
        XCTAssertTrue(element.waitForHittable(timeout: 3))
        XCTAssertLessThanOrEqual(element.frame.maxY, dock.frame.minY, "row is under the dock")
        element.tap()
    }
}
