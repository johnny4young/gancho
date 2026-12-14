import XCTest

/// A secret's peek: the stored mask with its countdown, a reveal that masks
/// itself again, and Delete now.
final class PeekSecretUITests: XCTestCase {
    @MainActor
    func testSecretPeekCountsDownRevealsForTenSecondsAndDeletes() throws {
        let nonce = UUID().uuidString
        let app = launchPanel(nonce: nonce)
        defer { app.terminate() }
        let secrets = app.buttons["filter-secrets"].firstMatch
        XCTAssertTrue(secrets.appears(within: 15))
        secrets.click()
        let row = app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(NSPredicate(format: "label BEGINSWITH 'secret,'")).firstMatch
        XCTAssertTrue(row.appears(within: 5))
        row.click()

        let hero = app.descendants(matching: .any)["peek-secret-hero"].firstMatch
        XCTAssertTrue(hero.appears(within: 5))
        XCTAssertEqual(text(of: app.staticTexts["peek-masked"].firstMatch), "●●●● 4Q2v")
        XCTAssertEqual(text(of: app.staticTexts["preview-title"].firstMatch), "Secret")
        let countdown = app.descendants(matching: .any)["peek-secret-countdown"].firstMatch
        XCTAssertTrue(text(of: countdown).hasPrefix("Self-destructs in 9:"), text(of: countdown))
        XCTAssertTrue(app.descendants(matching: .any)["peek-secret-note"].firstMatch.exists)
        XCTAssertFalse(
            app.descendants(matching: .any)["peek-expiry"].firstMatch.exists,
            "the hero's countdown replaces the header's expiry chip")
        try keepRender(of: "history-panel", in: app, named: "Secret peek — masked with countdown")

        app.buttons["peek-reveal-button"].firstMatch.click()
        let revealed = app.staticTexts["peek-revealed"].firstMatch
        XCTAssertTrue(revealed.appears(within: 5))
        XCTAssertEqual(text(of: revealed), "synthetic-peek-secret-4Q2v")
        XCTAssertTrue(app.descendants(matching: .any)["peek-reveal-ring"].firstMatch.exists)
        XCTAssertTrue(
            app.staticTexts["peek-masked"].firstMatch.appears(within: 13),
            "the reveal masks itself again after 10 s")
        XCTAssertFalse(revealed.exists)

        // Private mode while revealed masks it at once, and it stays masked after.
        app.buttons["peek-reveal-button"].firstMatch.click()
        XCTAssertTrue(revealed.appears(within: 5))
        GanchoUITestCommands.post("togglePrivateMode", token: nonce)
        XCTAssertTrue(
            app.descendants(matching: .any)["peek-private-mode"].firstMatch
                .appears(within: 5))
        let kindOnly = app.descendants(matching: .any)["peek-kind-only"].firstMatch
        XCTAssertTrue(kindOnly.appears(within: 5))
        XCTAssertEqual(
            text(of: kindOnly).lowercased(), "kind only",
            "the caption says the kind is all it shows")
        XCTAssertFalse(
            app.descendants(matching: .any)["peek-expiry"].firstMatch.exists,
            "with previews hidden the caption adds no expiry")
        GanchoUITestCommands.post("togglePrivateMode", token: nonce)
        XCTAssertTrue(app.staticTexts["peek-masked"].firstMatch.appears(within: 5))
        XCTAssertFalse(revealed.exists)
        XCTAssertFalse(kindOnly.exists)

        app.buttons["peek-delete-now"].firstMatch.click()
        XCTAssertTrue(row.waitForNonexistence(timeout: 5), "Delete now removes the secret")
    }

    /// macOS puts a static text's string in its label or its value.
    @MainActor
    private func text(of element: XCUIElement) -> String {
        element.label.isEmpty ? (element.value as? String ?? "") : element.label
    }

    @MainActor
    private func launchPanel(nonce: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-use-temp-durable-store",
            "-seed-peek-secret", "-force-free-tier", "-start-capture-paused",
            "-command-nonce", nonce,
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-suppress-storage-notice-for-ui-test", "-AppleLanguages", "(en)",
            "-panel-content-width", "720", "-panel-content-height", "460",
            "-ui-test-defaults-suite",
            "com.johnny4young.gancho.uitests.secret.\(UUID().uuidString)"
        ]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        return app
    }
}
