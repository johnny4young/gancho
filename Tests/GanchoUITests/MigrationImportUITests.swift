import Foundation
import XCTest

/// Settings migration smoke over the real app. Synthetic content is gated by
/// the ephemeral-store launch flag, so these flows can never touch a user's
/// history or foreign source files.
final class MigrationImportUITests: XCTestCase {
    @MainActor
    func testOnboardingOffersGuidedMigration() throws {
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-regular-activation-for-ui-tests",
            "-force-ephemeral-store",
            "-force-capture-active",
            "-disable-screen-share-auto-pause",
            "-open-welcome-on-launch", "-ui-test-onboarding-step", "3",
            "-AppleLanguages", "(en)"
        ]
        app.launch()
        defer { app.terminate() }
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))

        let entry = app.buttons["onboarding-open-migration-importer"].firstMatch
        XCTAssertTrue(entry.appears(within: 5))
        XCTAssertTrue(entry.isHittable)
        entry.click()
        XCTAssertTrue(
            app.descendants(matching: .any)["migration-import-sheet"].firstMatch
                .appears(within: 5))
        XCTAssertTrue(app.buttons["migration-select-maccy"].firstMatch.exists)
        XCTAssertTrue(app.buttons["migration-select-csv"].firstMatch.exists)
    }

    @MainActor
    func testDryRunPreviewAndCancel() throws {
        let app = try launchImporter(seedArgument: "-seed-migration-preview")
        defer { app.terminate() }

        XCTAssertEqual(value(of: "migration-ready-count", in: app), "3")
        XCTAssertEqual(value(of: "migration-duplicate-count", in: app), "1")
        XCTAssertEqual(value(of: "migration-unsupported-count", in: app), "2")
        XCTAssertEqual(value(of: "migration-protected-count", in: app), "1")
        XCTAssertEqual(value(of: "migration-pinned-count", in: app), "1")

        try keepMigrationRender(in: app, named: "macOS guided migration dry-run preview")

        app.buttons["migration-cancel"].firstMatch.click()
        XCTAssertTrue(
            app.buttons["migration-select-maccy"].firstMatch.appears(within: 3),
            "Cancel must discard the in-memory plan and return to source choice")
        assertInsideSheet(app.sheets.firstMatch.buttons["Done"].firstMatch, in: app)
    }

    @MainActor
    func testApprovedImportShowsFinalSummary() throws {
        let app = try launchImporter(seedArgument: "-seed-migration-preview")
        defer { app.terminate() }

        let confirm = app.buttons["migration-confirm"].firstMatch
        XCTAssertTrue(confirm.appears(within: 5))
        confirm.click()
        XCTAssertTrue(
            app.staticTexts["migration-complete-title"].firstMatch.appears(within: 5))
        XCTAssertEqual(value(of: "migration-imported-count", in: app), "3")
        XCTAssertEqual(value(of: "migration-skipped-count", in: app), "1")
        XCTAssertEqual(value(of: "migration-imported-protected-count", in: app), "1")

        try keepMigrationRender(in: app, named: "macOS guided migration completion")
    }

    @MainActor
    func testFreeTierPinLimitNoticeAppearsWithoutBlockingImport() throws {
        let app = try launchImporter(
            seedArgument: "-seed-migration-free-pin-limit",
            extraArguments: ["-force-free-tier"])
        defer { app.terminate() }

        XCTAssertEqual(value(of: "migration-pinned-count", in: app), "16")
        XCTAssertTrue(
            app.descendants(matching: .any)["migration-free-pin-limit-notice"].firstMatch
                .appears(within: 5),
            "Free-tier pin notice should appear when imported pins reach or exceed the Free cap")
        let confirm = app.buttons["migration-confirm"].firstMatch
        XCTAssertTrue(confirm.appears(within: 3))
        XCTAssertTrue(confirm.isEnabled, "Free-tier pin notice must stay non-blocking")
        assertInsideSheet(confirm, in: app)
    }

    @MainActor
    func testCorruptSourceShowsRecoverableError() throws {
        let app = try launchImporter(seedArgument: "-seed-migration-error")
        defer { app.terminate() }

        XCTAssertTrue(app.staticTexts["migration-error"].firstMatch.appears(within: 5))
        let back = app.buttons["migration-back"].firstMatch
        XCTAssertTrue(back.appears(within: 3))
        back.click()
        XCTAssertTrue(app.buttons["migration-select-csv"].firstMatch.appears(within: 3))
    }

    @MainActor
    private func launchImporter(
        seedArgument: String,
        extraArguments: [String] = []
    ) throws -> XCUIApplication {
        let app = GanchoUITestApplication()
        app.launchArguments =
            [
                "-regular-activation-for-ui-tests",
                "-open-deep-link-on-launch", "gancho://settings",
                "-force-ephemeral-store",
                "-force-capture-active",
                "-ui-test-paste-sink", "copy-only",
                "-disable-screen-share-auto-pause",
                "-show-migration-importer",
                seedArgument,
                "-AppleLanguages", "(en)"
            ] + extraArguments
        app.launch()

        guard app.windows["Settings"].firstMatch.appears(within: 5) else {
            XCTFail("Settings window not exposed to the UI runner")
            app.terminate()
            throw CocoaError(.fileNoSuchFile)
        }
        let sheet = app.descendants(matching: .any)["migration-import-sheet"].firstMatch
        guard sheet.appears(within: 5) else {
            XCTFail("Migration sheet not exposed to the UI runner")
            app.terminate()
            throw CocoaError(.fileNoSuchFile)
        }
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        return app
    }

    /// A sheet shorter than its content centres it and cuts off both ends.
    @MainActor
    private func assertInsideSheet(_ button: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(button.appears(within: 3))
        XCTAssertGreaterThanOrEqual(
            app.sheets.firstMatch.frame.maxY - button.frame.maxY, 8,
            "The import sheet cuts off its footer")
    }

    @MainActor
    private func value(of identifier: String, in app: XCUIApplication) -> String {
        let value = app.staticTexts[identifier].firstMatch
        XCTAssertTrue(value.appears(within: 5), "Missing value: \(identifier)")
        return (value.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? value.label
    }

    @MainActor
    private func keepMigrationRender(in app: XCUIApplication, named name: String) throws {
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        XCTAssertTrue(app.sheets.firstMatch.appears(within: 3))
        try keepRender(of: "@sheet", in: app, named: name)
    }
}
