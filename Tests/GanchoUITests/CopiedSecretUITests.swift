import XCTest

/// Copying a secret that no clip was flagged for says what happens to it. The
/// paste sink keeps every copy off the developer's clipboard.
final class CopiedSecretUITests: XCTestCase {
    private static let details = [
        "en": "Secret — stays on this Mac and clears in a minute",
        "es": "Secreto — se queda en esta Mac y se borra en un minuto"
    ]

    @MainActor func testEnglishLight() throws { try verify("en", "light") }
    @MainActor func testSpanishDark() throws { try verify("es", "dark") }

    @MainActor private func verify(_ language: String, _ appearance: String) throws {
        continueAfterFailure = false
        let token = UUID().uuidString
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-use-temp-durable-store",
            "-seed-unflagged-secret", "-start-capture-paused",
            "-suppress-storage-notice-for-ui-test", "-ui-test-paste-sink", "copy-only",
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-place-library-for-ui-test", "-hold-toasts-for-ui-test",
            "-AppleLanguages", "(\(language))", "-appearance", appearance,
            "-telemetry-consent", "disabled", "-command-nonce", token
        ]
        app.launch()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        let detail = try app.staticTexts[XCTUnwrap(Self.details[language])].firstMatch

        GanchoUITestCommands.post("library", token: token)
        let row = app.staticTexts["Seed token"].firstMatch
        XCTAssertTrue(row.appears(within: 8))
        try SynthesizedInput.requireForeground(app)
        row.click()
        let copy = app.buttons["snippet-copy"].firstMatch
        XCTAssertTrue(copy.waitForHittable(timeout: 5))
        copy.click()
        XCTAssertTrue(detail.appears(within: 5))
        XCTAssertFalse(app.buttons["toast-action"].firstMatch.exists)
        try keepRender(
            of: "gancho-toast-panel", in: app, named: "copy-\(language)-\(appearance)")
    }

    @MainActor func testPasteWithoutAccessibilityKeepsItsNotice() throws {
        continueAfterFailure = false
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-use-temp-durable-store",
            "-seed-unflagged-secret", "-start-capture-paused",
            "-suppress-storage-notice-for-ui-test", "-ui-test-paste-sink", "copy-only",
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-hold-toasts-for-ui-test", "-appearance", "light", "-telemetry-consent", "disabled"
        ]
        app.launch()
        defer { app.terminate() }
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 15))
        try SynthesizedInput.requireForeground(app)
        search.click()
        search.typeText("token")
        let banner = app.buttons["snippet-insert-banner"].firstMatch
        XCTAssertTrue(banner.appears(within: 5))
        banner.click()

        XCTAssertTrue(
            app.staticTexts[try XCTUnwrap(Self.details["en"])].firstMatch.appears(within: 5))
        XCTAssertTrue(
            app.staticTexts["Copied — enable Accessibility to paste directly"].firstMatch.exists)
        XCTAssertTrue(app.buttons["toast-action"].firstMatch.exists)
        try keepRender(of: "gancho-toast-panel", in: app, named: "paste-en-light")
    }
}
