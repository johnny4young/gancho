import XCTest

/// A secret's peek: the stored mask with its countdown, a reveal that masks
/// itself again, and Delete now.
final class PeekSecretUITests: XCTestCase {
    @MainActor
    func testSecretPeekCountsDownRevealsForTenSecondsAndDeletes() throws {
        let nonce = UUID().uuidString
        let app = launchPanel(nonce: nonce)
        defer { app.terminate() }
        app.selectFilterMenuItem("filter-secrets", timeout: 15)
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

    @MainActor
    func testMarkNotSecretUnmasksClipAndSurfacesExceptionInIntelligence() throws {
        let suite = "com.johnny4young.gancho.uitests.not-secret.\(UUID().uuidString)"
        let nonce = UUID().uuidString
        let app = launchPanel(
            nonce: nonce, seedFlag: "-seed-peek-false-positive-secret", defaultsSuite: suite)
        defer { app.terminate() }

        let row = app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(NSPredicate(format: "label BEGINSWITH 'secret,'")).firstMatch
        XCTAssertTrue(row.appears(within: 15))
        row.click()

        let hero = app.descendants(matching: .any)["peek-secret-hero"].firstMatch
        XCTAssertTrue(hero.appears(within: 5))
        let reason = app.descendants(matching: .any)["peek-secret-reason"].firstMatch
        XCTAssertTrue(reason.appears(within: 5), "reason caption should identify the matched rule")
        XCTAssertTrue(
            text(of: reason).contains("Probable password"),
            "expected Probable password reason, got: \(text(of: reason))")

        let notSecret = app.buttons["peek-not-secret"].firstMatch
        XCTAssertTrue(notSecret.appears(within: 5))

        notSecret.click()
        confirmNotSecret(in: app)
        XCTAssertTrue(
            hero.waitForNonexistence(timeout: 5),
            "Not a secret should demote the clip out of the secret hero")
        let codeRow = app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(NSPredicate(format: "label CONTAINS[c] '#!/usr/bin/env bash'")).firstMatch
        XCTAssertTrue(
            codeRow.appears(within: 5),
            "demoted clip should reclassify to code with an unmasked preview")
        app.terminate()

        // Reopen Settings → Intelligence on the same defaults suite to verify
        // category toggles and the persisted exception row.
        let settingsApp = try launchSettingsWindow(extraArguments: [
            "-use-temp-durable-store", "-start-capture-paused",
            "-preserve-ui-test-defaults",
            "-ui-test-defaults-suite", suite
        ])
        defer { settingsApp.terminate() }
        let captureTab = settingsApp.buttons["settings-tab-capture"].firstMatch
        XCTAssertTrue(captureTab.appears(within: 5))
        captureTab.click()
        let openIntelligence = settingsApp.buttons["open-intelligence"].firstMatch
        XCTAssertTrue(openIntelligence.appears(within: 5))
        openIntelligence.click()

        let intelligence = settingsApp.windows["Intelligence"].firstMatch
        XCTAssertTrue(intelligence.appears(within: 5))
        let passwordsChip = intelligence.buttons["intelligence-secret-group-passwords"].firstMatch
        XCTAssertTrue(passwordsChip.appears(within: 5))
        let resetExceptions = intelligence.buttons["intelligence-clear-secret-exceptions"]
            .firstMatch
        XCTAssertTrue(
            resetExceptions.appears(within: 5),
            "Intelligence should show the Reset control when exceptions exist")

        passwordsChip.click()
        resetExceptions.click()
        XCTAssertTrue(
            resetExceptions.waitForNonexistence(timeout: 5),
            "Reset should clear saved secret exceptions")
    }

    @MainActor
    func testNotSecretAsksFirstAndMarkAsSecretReverts() throws {
        let app = launchPanel(
            nonce: UUID().uuidString, seedFlag: "-seed-peek-false-positive-secret")
        defer { app.terminate() }
        let secretRows = app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(NSPredicate(format: "label BEGINSWITH 'secret,'"))
        let row = secretRows.firstMatch
        XCTAssertTrue(row.appears(within: 15))
        row.click()
        let hero = app.descendants(matching: .any)["peek-secret-hero"].firstMatch
        XCTAssertTrue(hero.appears(within: 5))
        let notSecret = app.buttons["peek-not-secret"].firstMatch
        XCTAssertTrue(notSecret.appears(within: 5))

        notSecret.click()
        let cancel = app.sheets.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.appears(within: 5), "Not a secret must ask before demoting")
        cancel.click()
        XCTAssertTrue(app.sheets.firstMatch.waitForNonexistence(timeout: 5))
        XCTAssertTrue(hero.exists, "cancelling must keep the clip a secret")

        notSecret.click()
        confirmNotSecret(in: app)
        XCTAssertTrue(hero.waitForNonexistence(timeout: 5))
        let codeRow = app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(NSPredicate(format: "label CONTAINS[c] '#!/usr/bin/env bash'")).firstMatch
        XCTAssertTrue(codeRow.appears(within: 5))

        codeRow.rightClick()
        let markSecret = app.menuItems["Mark as secret"].firstMatch
        XCTAssertTrue(
            markSecret.waitForHittable(timeout: 3), "a demoted clip offers Mark as secret")
        markSecret.click()
        XCTAssertTrue(row.appears(within: 5), "Mark as secret should mask the clip again")
        XCTAssertTrue(
            codeRow.waitForNonexistence(timeout: 5), "the reverted clip must not stay readable")
    }

    @MainActor
    func testMultiSecretChecklistPartialAllowAndPrivateModeDismissal() throws {
        let nonce = UUID().uuidString
        let app = launchPanel(nonce: nonce, seedFlag: "-seed-peek-multi-secret")
        defer { app.terminate() }

        let row = app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(NSPredicate(format: "label BEGINSWITH 'secret,'")).firstMatch
        XCTAssertTrue(row.appears(within: 15))
        row.click()

        let hero = app.descendants(matching: .any)["peek-secret-hero"].firstMatch
        XCTAssertTrue(hero.appears(within: 5))
        let reason = app.descendants(matching: .any)["peek-secret-reason"].firstMatch
        XCTAssertTrue(reason.appears(within: 5))
        XCTAssertTrue(
            text(of: reason).contains("+1 more"),
            "expected multi-finding caption, got: \(text(of: reason))")

        let notSecret = app.buttons["peek-not-secret"].firstMatch
        XCTAssertTrue(notSecret.appears(within: 5))

        // Unchecked default keeps confirm disabled; Cancel dismisses without change.
        notSecret.click()
        let sheet = app.descendants(matching: .any)["not-secret-selection-sheet"].firstMatch
        XCTAssertTrue(sheet.appears(within: 5))
        let confirm = app.buttons["not-secret-confirm"].firstMatch
        XCTAssertTrue(confirm.appears(within: 3))
        XCTAssertFalse(confirm.isEnabled, "confirm must stay disabled while nothing is checked")
        app.buttons["not-secret-cancel"].firstMatch.click()
        XCTAssertTrue(sheet.waitForNonexistence(timeout: 5))
        XCTAssertTrue(hero.exists)

        // Private Mode dismisses an open checklist sheet.
        notSecret.click()
        XCTAssertTrue(sheet.appears(within: 5))
        GanchoUITestCommands.post("togglePrivateMode", token: nonce)
        XCTAssertTrue(sheet.waitForNonexistence(timeout: 5))
        GanchoUITestCommands.post("togglePrivateMode", token: nonce)
        XCTAssertTrue(hero.appears(within: 5))

        // Allow only the first finding -> clip stays secret and caption updates.
        notSecret.click()
        XCTAssertTrue(sheet.appears(within: 5))
        let first = app.buttons["not-secret-finding-0"].firstMatch
        XCTAssertTrue(first.appears(within: 3))
        first.click()
        XCTAssertTrue(confirm.isEnabled)
        XCTAssertTrue(
            app.descendants(matching: .any)["not-secret-remaining-count"].firstMatch
                .appears(within: 3))
        confirm.click()
        XCTAssertTrue(sheet.waitForNonexistence(timeout: 5))
        XCTAssertTrue(hero.exists, "partial allow must keep the clip protected")
        XCTAssertTrue(reason.appears(within: 5))
        XCTAssertFalse(
            text(of: reason).contains("+1 more"),
            "caption should update after partial allow, got: \(text(of: reason))")

        // Allowing the last remaining finding uses the single-finding dialog and demotes.
        notSecret.click()
        confirmNotSecret(in: app)
        XCTAssertTrue(
            hero.waitForNonexistence(timeout: 5),
            "allowing the last remaining finding should demote the clip")
    }

    /// The confirmation is a sheet on the panel; its button is matched by id, then label.
    @MainActor
    private func confirmNotSecret(in app: XCUIApplication) {
        let byID = app.buttons["not-secret-confirm"].firstMatch
        let confirm =
            byID.appears(within: 3) ? byID : app.sheets.buttons["Not a secret"].firstMatch
        XCTAssertTrue(confirm.appears(within: 3), "Not a secret must ask for confirmation")
        confirm.click()
    }

    /// macOS puts a static text's string in its label or its value.
    @MainActor
    private func text(of element: XCUIElement) -> String {
        element.label.isEmpty ? (element.value as? String ?? "") : element.label
    }

    @MainActor
    private func launchPanel(
        nonce: String,
        seedFlag: String = "-seed-peek-secret",
        defaultsSuite: String = "com.johnny4young.gancho.uitests.secret.\(UUID().uuidString)"
    ) -> XCUIApplication {
        continueAfterFailure = false
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-use-temp-durable-store",
            seedFlag, "-force-free-tier", "-start-capture-paused",
            "-command-nonce", nonce,
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
            "-suppress-storage-notice-for-ui-test", "-AppleLanguages", "(en)",
            "-panel-content-width", "720", "-panel-content-height", "460",
            "-ui-test-defaults-suite", defaultsSuite
        ]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        return app
    }
}
