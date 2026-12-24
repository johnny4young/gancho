import Foundation
import XCTest

/// Verifies the pre-restore retention protection sheet in macOS Settings
/// against a real synthetic `.ganchoarchive` on a disposable store.
final class BackupRestoreProtectionUITests: XCTestCase {
    @MainActor
    func testAtRiskBackupOpensProtectionSheetAndAppliesBoardProtection() throws {
        let app = try launchSettingsWindow(
            extraArguments: ["-ui-test-restore-expired-backup"])
        defer { app.terminate() }

        let sheet = app.descendants(matching: .any)["restore-protection-sheet"].firstMatch
        XCTAssertTrue(
            sheet.appears(within: 8),
            "Backup with clips older than the retention window must open the protection sheet")

        let summary = app.staticTexts["restore-protection-summary"].firstMatch
        XCTAssertTrue(summary.appears(within: 3))
        let summaryText =
            (summary.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? summary.label
        XCTAssertTrue(
            summaryText.contains("2"),
            "Expected 2 at-risk clips in summary, got: \(summaryText)")

        for identifier in [
            "restore-protection-option-board",
            "restore-protection-option-pin",
            "restore-protection-option-none"
        ] {
            XCTAssertTrue(
                app.buttons[identifier].firstMatch.exists,
                "Missing protection option: \(identifier)")
        }

        XCTAssertFalse(
            app.buttons["restore-protection-option-forever"].firstMatch.exists,
            "Free would archive clips this old, so keeping history forever is not offered")
        try keepRender(of: "Settings", in: app, named: "Restore protection sheet")

        let confirm = app.buttons["restore-protection-confirm"].firstMatch
        XCTAssertTrue(confirm.appears(within: 3))
        confirm.click()

        let note = app.staticTexts["backup-transfer-note"].firstMatch
        XCTAssertTrue(note.appears(within: 8), "Expected restore transfer note after confirmation")
        let noteText = (note.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? note.label
        XCTAssertTrue(
            noteText.contains("3 clips") && noteText.contains("1 board"),
            "Expected restored clips and board count, got: \(noteText)")
    }

    @MainActor
    func testCancelDismissesProtectionSheetWithoutRestoring() throws {
        let app = try launchSettingsWindow(
            extraArguments: ["-ui-test-restore-expired-backup"])
        defer { app.terminate() }

        let cancel = app.buttons["restore-protection-cancel"].firstMatch
        XCTAssertTrue(cancel.appears(within: 8))
        cancel.click()

        XCTAssertTrue(
            cancel.waitForNonexistence(timeout: 5),
            "Cancel should dismiss the retention protection sheet")
        XCTAssertFalse(
            app.staticTexts["backup-transfer-note"].firstMatch.exists,
            "Cancelled restore must not report a restore summary")
    }

    @MainActor
    func testQuestionArrivesWithSettingsClosed() {
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-regular-activation-for-ui-tests", "-has-seen-welcome", "YES",
            "-ui-test-restore-expired-backup", "-AppleLanguages", "(en)"
        ]
        app.launch()
        defer { app.terminate() }

        XCTAssertTrue(
            app.buttons["restore-protection-confirm"].firstMatch.appears(within: 10),
            "The question must open Settings when its window is closed")
    }
}
