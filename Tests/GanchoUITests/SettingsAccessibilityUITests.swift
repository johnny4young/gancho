import XCTest

final class SettingsAccessibilityUITests: XCTestCase {
    @MainActor
    func testSettingsTabsControlsAndModalDismissalAccessibility() throws {
        let app = try launchSettingsWindow(extraArguments: [
            "-use-temp-durable-store", "-seed-sample-boards", "-start-capture-paused",
            "-AppleLanguages", "(en)",
            "-ui-test-defaults-suite",
            "com.johnny4young.gancho.uitests.settings-a11y.\(UUID().uuidString)"
        ])
        defer { app.terminate() }

        let settings = app.windows["Settings"].firstMatch
        XCTAssertTrue(settings.appears(within: 5))
        app.activate()
        try SynthesizedInput.requireForeground(app)

        verifyGeneralTab(in: settings)
        try verifyCaptureAndIntelligence(in: settings, app: app)
        verifyRetentionTab(in: settings)
        verifyPrivacyTabAndCenter(in: settings, app: app)
        try verifyIntegrationsAndMCPSheet(in: settings, app: app)
        verifyProAndAboutTabs(in: settings)
    }

    @MainActor
    func testKeyboardSidebarArrowNavigation() throws {
        let app = try launchSettingsWindow(extraArguments: [
            "-use-temp-durable-store", "-start-capture-paused", "-AppleLanguages", "(en)",
            "-ui-test-defaults-suite",
            "com.johnny4young.gancho.uitests.settings-nav.\(UUID().uuidString)"
        ])
        defer { app.terminate() }

        let settings = app.windows["Settings"].firstMatch
        XCTAssertTrue(settings.appears(within: 5))
        app.activate()
        try SynthesizedInput.requireForeground(app)

        let generalTab = settings.buttons["settings-tab-general"].firstMatch
        XCTAssertTrue(generalTab.appears(within: 3))
        generalTab.click()

        try SynthesizedInput.requireForeground(app)
        app.typeKey(.downArrow, modifierFlags: [])
        let builtIn = settings.descendants(matching: .any)
            .matching(identifier: "denylist-built-in").firstMatch
        XCTAssertTrue(builtIn.appears(within: 3))

        let retentionTimeline = settings.descendants(matching: .any)
            .matching(identifier: "retention-timeline").firstMatch
        app.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(retentionTimeline.appears(within: 3))

        app.typeKey(.upArrow, modifierFlags: [])
        XCTAssertTrue(builtIn.appears(within: 3))
        XCTAssertTrue(retentionTimeline.waitForNonexistence(timeout: 3))
    }

    @MainActor
    private func verifyGeneralTab(in settings: XCUIElement) {
        let generalTab = settings.buttons["settings-tab-general"].firstMatch
        XCTAssertTrue(generalTab.appears(within: 3))
        generalTab.click()

        let appearancePicker = settings.descendants(matching: .any)
            .matching(identifier: "general-appearance").firstMatch
        XCTAssertTrue(appearancePicker.appears(within: 3))
        let lightOption = appearancePicker.radioButtons["Light"].firstMatch
        if lightOption.exists {
            lightOption.click()
        } else {
            appearancePicker.buttons["Light"].firstMatch.click()
        }

        for shortcutID in [
            "general-panel-shortcut", "general-quick-paste-shortcut",
            "general-cyclic-paste-shortcut",
            "general-paste-stack-shortcut", "general-skip-stack-shortcut",
            "general-back-stack-shortcut", "general-last-transform-shortcut",
            "general-copy-screen-text-shortcut"
        ] {
            let recorder = settings.descendants(matching: .any)
                .matching(identifier: shortcutID).firstMatch
            XCTAssertTrue(recorder.appears(within: 3), "\(shortcutID) missing")
            XCTAssertFalse(
                recorder.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "\(shortcutID) must expose a non-empty VoiceOver label")
        }
    }

    @MainActor
    private func verifyCaptureAndIntelligence(in settings: XCUIElement, app: XCUIApplication) throws
    {
        let captureTab = settings.buttons["settings-tab-capture"].firstMatch
        XCTAssertTrue(captureTab.appears(within: 3))
        captureTab.click()

        let builtIn = settings.descendants(matching: .any)
            .matching(identifier: "denylist-built-in").firstMatch
        XCTAssertTrue(builtIn.appears(within: 3))
        // macOS folds the row into the native disclosure triangle, whose value is 0 or 1.
        XCTAssertTrue(
            waitForValue(0, of: builtIn, timeout: 2), "denylist-built-in starts collapsed")
        builtIn.click()
        XCTAssertTrue(
            waitForValue(1, of: builtIn, timeout: 2), "denylist-built-in expands on click")

        let addMenu = settings.descendants(matching: .any)
            .matching(identifier: "denylist-add-menu").firstMatch
        XCTAssertTrue(addMenu.appears(within: 3))
        addMenu.click()
        let byID = app.menuItems["denylist-add-by-id"].firstMatch
        XCTAssertTrue(byID.appears(within: 3))
        byID.click()

        let idField = settings.textFields["denylist-add-field"].firstMatch
        XCTAssertTrue(idField.appears(within: 3))
        try SynthesizedInput.requireForeground(app)
        XCTAssertTrue(
            SynthesizedInput.waitForKeyboardFocus(idField, timeout: 2),
            "denylist-add-field did not acquire keyboard focus")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(idField.waitForNonexistence(timeout: 3))

        let openIntelligence = settings.buttons["open-intelligence"].firstMatch
        XCTAssertTrue(openIntelligence.appears(within: 3))
        openIntelligence.click()

        let intelligence = app.windows["Intelligence"].firstMatch
        XCTAssertTrue(intelligence.appears(within: 5))
        for toggleID in ["intelligence-toggle-titles", "intelligence-toggle-detect-secrets"] {
            XCTAssertTrue(
                intelligence.descendants(matching: .any)
                    .matching(identifier: toggleID).firstMatch.appears(within: 3),
                "\(toggleID) missing")
        }
        let awsKeysChip = intelligence.buttons["intelligence-secret-group-awsKeys"].firstMatch
        XCTAssertTrue(awsKeysChip.appears(within: 3))
        XCTAssertTrue(
            waitForValue("Enabled", of: awsKeysChip, timeout: 2),
            "awsKeys chip should start Enabled")
        awsKeysChip.click()
        XCTAssertTrue(
            waitForValue("Disabled", of: awsKeysChip, timeout: 2),
            "awsKeys chip should toggle to Disabled")
        awsKeysChip.click()
        XCTAssertTrue(
            waitForValue("Enabled", of: awsKeysChip, timeout: 2),
            "awsKeys chip should toggle back to Enabled")
        intelligence.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
        XCTAssertTrue(intelligence.waitForNonexistence(timeout: 3))
    }

    @MainActor
    private func waitForValue<T: Equatable>(
        _ expected: T, of element: XCUIElement, timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if (element.value as? T) == expected { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return (element.value as? T) == expected
    }

    @MainActor
    private func verifyRetentionTab(in settings: XCUIElement) {
        settings.buttons["settings-tab-retention"].firstMatch.click()
        XCTAssertTrue(
            settings.descendants(matching: .any)
                .matching(identifier: "retention-timeline").firstMatch.appears(within: 3))
    }

    @MainActor
    private func verifyPrivacyTabAndCenter(in settings: XCUIElement, app: XCUIApplication) {
        settings.buttons["settings-tab-privacy"].firstMatch.click()
        for id in [
            "privacy-status-capturing", "privacy-status-encrypted",
            "privacy-status-skipped", "privacy-status-sync",
            "privacy-private-mode-toggle", "privacy-private-mode-shortcut"
        ] {
            XCTAssertTrue(
                settings.descendants(matching: .any)
                    .matching(identifier: id).firstMatch.appears(within: 3),
                "\(id) missing")
        }
        let privateShortcut = settings.descendants(matching: .any)
            .matching(identifier: "privacy-private-mode-shortcut").firstMatch
        XCTAssertFalse(
            privateShortcut.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        settings.buttons["settings-privacy-center-card"].firstMatch.click()
        let privacyCenter = app.windows["Privacy Center"].firstMatch
        XCTAssertTrue(privacyCenter.appears(within: 5))
        XCTAssertTrue(
            privacyCenter.descendants(matching: .any)
                .matching(identifier: "privacy-hero-claim").firstMatch.appears(within: 3))
        privacyCenter.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
        XCTAssertTrue(privacyCenter.waitForNonexistence(timeout: 3))
    }

    @MainActor
    private func verifyIntegrationsAndMCPSheet(
        in settings: XCUIElement, app: XCUIApplication
    ) throws {
        settings.buttons["settings-tab-integrations"].firstMatch.click()
        XCTAssertTrue(
            settings.descendants(matching: .any)
                .matching(identifier: "integrations-mcp-toggle").firstMatch.appears(within: 3))
        settings.buttons["open-mcp-access"].firstMatch.click()
        let mcpAccess = app.windows["MCP Access"].firstMatch
        XCTAssertTrue(mcpAccess.appears(within: 5))

        let addClient = mcpAccess.buttons["mcp-add-client-button"].firstMatch
        XCTAssertTrue(addClient.appears(within: 3))
        XCTAssertTrue(addClient.isEnabled, "Add client must be enabled when boards exist")
        addClient.click()
        let sheetHeader = mcpAccess.descendants(matching: .any)
            .matching(identifier: "mcp-new-client-header").firstMatch
        XCTAssertTrue(sheetHeader.appears(within: 3))
        try SynthesizedInput.requireForeground(app)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheetHeader.waitForNonexistence(timeout: 3))
        mcpAccess.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
        XCTAssertTrue(mcpAccess.waitForNonexistence(timeout: 3))
    }

    @MainActor
    private func verifyProAndAboutTabs(in settings: XCUIElement) {
        settings.buttons["settings-tab-pro"].firstMatch.click()
        XCTAssertTrue(
            settings.descendants(matching: .any)
                .matching(identifier: "pro-plan-row").firstMatch.appears(within: 3))

        settings.buttons["settings-tab-about"].firstMatch.click()
        for linkID in ["about-link-website", "about-link-github", "about-link-issues"] {
            XCTAssertTrue(
                settings.descendants(matching: .any)
                    .matching(identifier: linkID).firstMatch.appears(within: 3),
                "\(linkID) missing")
        }
    }
}
