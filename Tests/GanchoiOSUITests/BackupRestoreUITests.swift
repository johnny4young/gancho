import XCTest

final class BackupRestoreUITests: XCTestCase {
    /// The restore starts with Settings closed, as when it closes mid-check.
    @MainActor
    func testQuestionAboutOlderClipsReopensSettings() {
        let app = launchWithExpiredBackup()
        defer { app.terminate() }

        let board = app.buttons["Put them in a “Restored” board"].firstMatch
        XCTAssertTrue(board.appears(within: 15), "the question never appeared")
        XCTAssertTrue(app.buttons["Pin them"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Keep history forever"].firstMatch.exists)
        keepDialog(in: app, named: "iOS restore question")
        board.tap()

        let note = app.staticTexts["restore-note"].firstMatch
        for _ in 0..<6 where !note.exists { app.swipeUp() }
        XCTAssertTrue(note.appears(within: 5))
        XCTAssertTrue(note.label.contains("3 clips and 1 board"), note.label)
    }

    @MainActor
    func testCancellingTheQuestionLeavesRestoreUsable() {
        let app = launchWithExpiredBackup()
        defer { app.terminate() }

        let board = app.buttons["Put them in a “Restored” board"].firstMatch
        XCTAssertTrue(board.appears(within: 15), "the question never appeared")
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists {
            cancel.tap()
        } else {
            // A popover dialog has no Cancel button; tapping outside dismisses it.
            // Below the status bar, which swallows the tap.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.12)).tap()
        }
        XCTAssertTrue(board.waitForNonexistence(timeout: 5))

        let restore = app.buttons["restore-history"].firstMatch
        for _ in 0..<6 where !restore.exists { app.swipeUp() }
        XCTAssertTrue(restore.appears(within: 5))
        XCTAssertTrue(restore.isEnabled, "Restore stayed disabled after the question closed")
        XCTAssertFalse(app.staticTexts["restore-note"].firstMatch.exists)
    }

    @MainActor
    private func launchWithExpiredBackup() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-skip-welcome-on-launch", "-use-temp-durable-store", "-force-free-tier",
            "-ui-test-restore-expired-backup", "-AppleLanguages", "(en)"
        ]
        app.launch()
        return app
    }

    @MainActor
    private func keepDialog(in app: XCUIApplication, named name: String) {
        let sheet = app.sheets.firstMatch
        let dialog = sheet.exists ? sheet : app.popovers.firstMatch
        XCTAssertTrue(dialog.exists, "no dialog element to capture")
        guard dialog.exists else { return }
        let attachment = XCTAttachment(screenshot: dialog.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
