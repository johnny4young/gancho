import XCTest

/// The archived-history card offers the ways out of each restore state.
final class PrivacyCenterArchiveRestoreUITests: XCTestCase {
    @MainActor
    private func launch(state: String) -> GanchoUITestApplication {
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-regular-activation-for-ui-tests",
            "-use-temp-durable-store", "-open-privacy-center-on-launch", "-start-capture-paused",
            "-has-seen-welcome", "YES",
            "-ui-test-defaults-suite", "com.johnny4young.gancho.uitests.\(UUID().uuidString)",
            "-AppleLanguages", "(en)", "-ui-test-archive-restore", state
        ]
        app.launch()
        app.activate()
        return app
    }

    @MainActor
    func testInterruptedRestoreOffersUndo() throws {
        let app = launch(state: "interrupted")
        defer { app.terminate() }
        let undo = app.buttons["privacy-restore-undo"].firstMatch
        XCTAssertTrue(undo.appears(within: 10))
        XCTAssertEqual(undo.label, "Undo restore")
        XCTAssertEqual(
            app.buttons["privacy-relaunch-archive-restore"].firstMatch.label, "Relaunch")
    }

    @MainActor
    func testScheduledRestoreOffersCancel() throws {
        let app = launch(state: "scheduled")
        defer { app.terminate() }
        let cancel = app.buttons["privacy-restore-cancel"].firstMatch
        XCTAssertTrue(cancel.appears(within: 10))
        XCTAssertEqual(cancel.label, "Cancel restore")
        XCTAssertTrue(app.buttons["privacy-relaunch-archive-restore"].firstMatch.exists)
        XCTAssertFalse(app.buttons["privacy-restore-undo"].firstMatch.exists)
        XCTAssertFalse(app.buttons["privacy-delete-archived-copies"].firstMatch.exists)
    }

    @MainActor
    func testArchivedCopiesDeleteAfterConfirmation() throws {
        let app = launch(state: "copies")
        defer { app.terminate() }
        let delete = app.buttons["privacy-delete-archived-copies"].firstMatch
        XCTAssertTrue(delete.appears(within: 10))
        XCTAssertEqual(delete.label, "Delete archived copies…")

        app.activate()
        try SynthesizedInput.requireForeground(app)
        delete.click()
        let confirmation = app.windows["Privacy Center"].sheets.firstMatch
        XCTAssertTrue(confirmation.appears(within: 3))
        confirmation.buttons["Cancel"].click()
        XCTAssertTrue(confirmation.waitForNonexistence(timeout: 3))
        XCTAssertTrue(delete.exists)

        delete.click()
        XCTAssertTrue(confirmation.appears(within: 3))
        confirmation.buttons["Delete"].click()
        let card = app.descendants(matching: .any)["privacy-archived-copies-card"].firstMatch
        XCTAssertTrue(card.waitForNonexistence(timeout: 5))
    }
}
