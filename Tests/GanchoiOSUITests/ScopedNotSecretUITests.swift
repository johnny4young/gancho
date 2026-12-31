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
        XCTAssertTrue(notSecret.appears(within: 5))
        notSecret.tap()

        let sheet = app.descendants(matching: .any)["detail-not-secret-sheet"].firstMatch
        XCTAssertTrue(sheet.appears(within: 5))
        let confirm = app.buttons["detail-not-secret-confirm"].firstMatch
        XCTAssertTrue(confirm.appears(within: 3))
        XCTAssertFalse(confirm.isEnabled, "confirm must start disabled with nothing checked")

        let first = app.buttons["detail-not-secret-finding-0"].firstMatch
        XCTAssertTrue(first.appears(within: 3))
        first.tap()
        XCTAssertTrue(confirm.isEnabled)
        confirm.tap()

        XCTAssertTrue(sheet.waitForNonexistence(timeout: 5))
        let notice = app.descendants(matching: .any)["detail-not-secret-notice"].firstMatch
        XCTAssertTrue(notice.appears(within: 5))
        XCTAssertTrue(reason.appears(within: 5))
        XCTAssertFalse(
            reason.label.contains("+1 more"),
            "caption should update after partial allow, got: \(reason.label)")

        notSecret.tap()
        let dialogConfirm = app.buttons["detail-not-secret-confirm"].firstMatch
        XCTAssertTrue(dialogConfirm.appears(within: 5))
        dialogConfirm.tap()
        XCTAssertTrue(notSecret.waitForNonexistence(timeout: 5))
    }
}
