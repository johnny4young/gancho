import XCTest

final class BackupRestoreUITests: XCTestCase {
    /// The restore starts with Settings closed, as when it closes mid-check.
    @MainActor
    func testQuestionAboutOlderClipsReopensSettings() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-skip-welcome-on-launch", "-use-temp-durable-store", "-force-free-tier",
            "-ui-test-restore-expired-backup", "-AppleLanguages", "(en)"
        ]
        app.launch()
        defer { app.terminate() }

        let board = app.buttons["Put them in a “Restored” board"].firstMatch
        XCTAssertTrue(board.appears(within: 15), "the question never appeared")
        XCTAssertTrue(app.buttons["Pin them"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Keep history forever"].firstMatch.exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "iOS restore question"
        attachment.lifetime = .keepAlways
        add(attachment)
        board.tap()

        let note = app.staticTexts["restore-note"].firstMatch
        for _ in 0..<6 where !note.exists { app.swipeUp() }
        XCTAssertTrue(note.appears(within: 5))
        XCTAssertTrue(note.label.contains("3 clips and 1 board"), note.label)
    }
}
