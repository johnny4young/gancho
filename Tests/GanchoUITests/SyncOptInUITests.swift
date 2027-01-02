import XCTest

/// iCloud sync stays off until the person says yes, in the panel or in Settings.
final class SyncOptInUITests: XCTestCase {
    @MainActor
    func testThePanelAsksBeforeSyncingAndCanBeDeclined() throws {
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch",
            "-force-capture-active", "-force-pasteboard-access-allowed",
            "-disable-screen-share-auto-pause", "-show-sync-opt-in",
            "-AppleLanguages", "(en)"
        ]
        app.launch()
        defer { app.terminate() }

        let prompt = app.descendants(matching: .any)["sync-opt-in-prompt"].firstMatch
        XCTAssertTrue(prompt.appears(within: 5))
        let decline = app.buttons["sync-opt-in-decline"].firstMatch
        XCTAssertTrue(decline.appears(within: 2))
        XCTAssertTrue(app.buttons["sync-opt-in-accept"].firstMatch.exists)

        app.activate()
        try SynthesizedInput.requireForeground(app)
        // The prompt is modal, so Accessibility reaches nothing behind it until it closes.
        let search = app.textFields["search-field"].firstMatch
        XCTAssertFalse(search.exists)
        guard decline.isCenterOnDisplay else {
            throw XCTSkip("the sync prompt is off screen on this runner")
        }
        XCTAssertTrue(decline.waitForHittable(timeout: 5))
        decline.click()
        XCTAssertTrue(prompt.waitForNonexistence(timeout: 5))
        XCTAssertTrue(search.appears(within: 5))
    }

    @MainActor
    func testThePanelAsksAgainAfterAPurge() throws {
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-opaque-panel-for-ui-test",
            "-force-capture-active", "-force-pasteboard-access-allowed",
            "-disable-screen-share-auto-pause", "-show-sync-opt-in",
            "-icloud-sync-opt-in", "disabled", "-icloud-sync-stopped-by-purge", "YES",
            "-AppleLanguages", "(en)"
        ]
        app.launch()
        defer { app.terminate() }

        let prompt = app.descendants(matching: .any)["sync-opt-in-prompt"].firstMatch
        XCTAssertTrue(prompt.appears(within: 5))
        XCTAssertTrue(app.staticTexts["iCloud data was deleted"].firstMatch.exists)
        XCTAssertTrue(app.buttons["sync-opt-in-accept"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts["sync-opt-in-clip-count"].firstMatch.exists)
        try keepRender(of: "history-panel", in: app, named: "sync-purge-prompt")
    }

    @MainActor
    func testEscapeHidesThePanelAndLeavesTheQuestionUnanswered() throws {
        let commandToken = UUID().uuidString
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-command-nonce", commandToken,
            "-force-capture-active", "-force-pasteboard-access-allowed",
            "-disable-screen-share-auto-pause", "-show-sync-opt-in",
            "-AppleLanguages", "(en)"
        ]
        app.launch()
        defer { app.terminate() }

        let prompt = app.descendants(matching: .any)["sync-opt-in-prompt"].firstMatch
        XCTAssertTrue(prompt.appears(within: 5))
        app.activate()
        try SynthesizedInput.requireForeground(app)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(prompt.waitForNonexistence(timeout: 5))

        GanchoUITestCommands.post("openPanel", token: commandToken)
        XCTAssertTrue(prompt.appears(within: 10), "Escape must not answer the question")
    }

    @MainActor
    func testSettingsShowsSyncOffAndLockedWithoutPro() throws {
        let app = try launchSettingsWindow(extraArguments: [
            "-use-temp-durable-store", "-start-capture-paused",
            "-ui-test-defaults-suite",
            "com.johnny4young.gancho.uitests.sync-opt-in.\(UUID().uuidString)"
        ])
        defer { app.terminate() }
        let privacyTab = app.buttons["settings-tab-privacy"].firstMatch
        XCTAssertTrue(privacyTab.appears(within: 3))
        privacyTab.click()

        let toggle = app.switches["privacy-icloud-sync-toggle"].firstMatch
        XCTAssertTrue(toggle.appears(within: 5))
        XCTAssertFalse(toggle.isEnabled)
        XCTAssertEqual(toggle.value as? Int, 0)
        try keepRender(of: "Settings", in: app, named: "settings-icloud-sync")
    }
}
