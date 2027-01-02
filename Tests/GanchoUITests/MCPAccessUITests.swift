import XCTest

/// Least-privilege MCP management over the real macOS app and an encrypted,
/// throwaway store. Seed hooks require the temporary store, so these tests can
/// never read or mutate a developer's actual grants or clipboard history.
final class MCPAccessUITests: XCTestCase {
    @MainActor
    func testClientStatesAndLiveRevoke() throws {
        let app = try launchMCPAccess()
        defer { app.terminate() }

        XCTAssertTrue(app.staticTexts["mcp-client-name-claude-desktop"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts["mcp-client-name-cursor"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts["mcp-client-name-local-scripts"].firstMatch.exists)
        XCTAssertTrue(
            waitForLabelOrValue("Active", of: "mcp-client-state-claude-desktop", in: app))
        XCTAssertTrue(waitForLabelOrValue("Expired", of: "mcp-client-state-cursor", in: app))
        XCTAssertTrue(
            waitForLabelOrValue("Revoked", of: "mcp-client-state-local-scripts", in: app))
        let renew = app.descendants(matching: .any)["mcp-renew-client-cursor"].firstMatch
        XCTAssertTrue(renew.appears(within: 3), "an expired board grant offers no renewal")
        XCTAssertTrue(waitForLabelOrValue("1 active", of: "mcp-active-client-count", in: app))

        try keepMCPRender(in: app, named: "macOS MCP client grants")

        let revoke = app.buttons["mcp-revoke-client-claude-desktop"].firstMatch
        XCTAssertTrue(revoke.appears(within: 3))
        // A window that opens partly off-screen leaves this button out of
        // reach. Report that here, not as a revocation that never published.
        guard revoke.isCenterOnDisplay else {
            XCTFail("the Revoke button is not on any display (frame \(revoke.frame))")
            return
        }

        XCTAssertTrue(
            revokeGrant(
                with: revoke, stateIdentifier: "mcp-client-state-claude-desktop", in: app),
            "the grant state did not publish its live revocation")
        XCTAssertTrue(
            waitForLabelOrValue("0 active", of: "mcp-active-client-count", in: app),
            "the active-client summary did not converge after revocation")
        XCTAssertTrue(
            app.buttons["mcp-copy-command-claude-desktop"].firstMatch
                .waitForNonexistence(timeout: 5),
            "the active-only copy command remained exposed after revocation")
        try keepMCPRender(in: app, named: "macOS MCP live revoke")
    }

    @MainActor
    func testCreateExplicitClientGrant() throws {
        let app = try launchMCPAccess()
        defer { app.terminate() }

        let add = app.buttons["mcp-add-client-button"].firstMatch
        XCTAssertTrue(add.appears(within: 5))
        XCTAssertTrue(add.isEnabled)
        add.click()

        XCTAssertTrue(
            app.staticTexts["mcp-new-client-header"].firstMatch.appears(within: 3))
        let preview = app.staticTexts["mcp-connect-preview"].firstMatch
        XCTAssertTrue(preview.appears(within: 3), "the entry to be written is not shown")
        try keepRender(of: "@sheet", in: app, named: "macOS MCP connect client")
        app.popUpButtons["mcp-new-client-picker"].firstMatch.click()
        app.menuItems["Other"].firstMatch.click()
        let name = app.textFields["mcp-new-client-name-field"].firstMatch
        XCTAssertTrue(name.appears(within: 3))
        name.click()
        name.typeText("Raycast")

        let create = app.buttons["mcp-create-grant-button"].firstMatch
        XCTAssertTrue(create.appears(within: 3))
        XCTAssertTrue(create.isEnabled)
        create.click()

        XCTAssertTrue(
            app.staticTexts["mcp-client-name-raycast"].firstMatch.appears(within: 3))
        XCTAssertTrue(waitForLabelOrValue("Active", of: "mcp-client-state-raycast", in: app))
        XCTAssertTrue(waitForLabelOrValue("2 active", of: "mcp-active-client-count", in: app))
    }

    @MainActor
    func testConnectShowsAndClearsBackupNote() throws {
        let clientHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-mcp-home-\(UUID().uuidString)", isDirectory: true)
        let cursorDir = clientHome.appendingPathComponent(".cursor", isDirectory: true)
        try FileManager.default.createDirectory(at: cursorDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: clientHome) }
        try Data("{\"mcpServers\":{}}".utf8).write(
            to: cursorDir.appendingPathComponent("mcp.json"))

        let app = try launchMCPAccess(extraArguments: ["-mcp-client-home", clientHome.path])
        defer { app.terminate() }

        let add = app.buttons["mcp-add-client-button"].firstMatch
        XCTAssertTrue(add.appears(within: 5))
        add.click()
        XCTAssertTrue(app.staticTexts["mcp-new-client-header"].firstMatch.appears(within: 3))
        app.popUpButtons["mcp-new-client-picker"].firstMatch.click()
        app.menuItems["Cursor"].firstMatch.click()
        app.buttons["mcp-create-grant-button"].firstMatch.click()

        let note = app.staticTexts["mcp-backup-note"].firstMatch
        XCTAssertTrue(note.appears(within: 5), "backup path warning did not appear")
        let noteText = (note.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? note.label
        XCTAssertTrue(noteText.contains("mcp.json.gancho-backup-"))
        XCTAssertTrue(noteText.contains("credentials"))
        try keepMCPRender(in: app, named: "macOS MCP backup note")

        add.click()
        XCTAssertTrue(app.staticTexts["mcp-new-client-header"].firstMatch.appears(within: 3))
        app.popUpButtons["mcp-new-client-picker"].firstMatch.click()
        app.menuItems["Other"].firstMatch.click()
        let name = app.textFields["mcp-new-client-name-field"].firstMatch
        XCTAssertTrue(name.appears(within: 3))
        name.click()
        name.typeText("NoBackup")
        app.buttons["mcp-create-grant-button"].firstMatch.click()

        XCTAssertTrue(note.waitForNonexistence(timeout: 5), "subsequent connect left stale note")
    }

    @MainActor
    private func launchMCPAccess(extraArguments: [String] = []) throws -> XCUIApplication {
        let app = GanchoUITestApplication()
        app.launchArguments =
            [
                "-regular-activation-for-ui-tests",
                "-use-temp-durable-store",
                "-force-capture-active",
                "-disable-screen-share-auto-pause",
                "-force-pasteboard-access-allowed",
                "-seed-mcp-grants",
                "-open-mcp-access-on-launch",
                "-has-seen-welcome", "YES",
                "-AppleLanguages", "(en)"
            ] + extraArguments
        app.launch()
        app.activate()
        guard app.wait(for: .runningForeground, timeout: 5) else {
            XCTFail("Gancho did not reach the foreground")
            app.terminate()
            throw CocoaError(.fileNoSuchFile)
        }
        guard app.windows["MCP Access"].firstMatch.appears(within: 5) else {
            XCTFail("MCP Access window was not exposed to the UI runner")
            app.terminate()
            throw CocoaError(.fileNoSuchFile)
        }
        XCTAssertTrue(app.staticTexts["mcp-access-header"].firstMatch.appears(within: 3))
        return app
    }

    @MainActor
    private func revokeGrant(
        with button: XCUIElement, stateIdentifier: String, in app: XCUIApplication
    ) -> Bool {
        // A macOS system dialog can transiently intercept a synthesized click
        // after XCTest has already reported the app button as hittable. Retry
        // only while the seeded grant is still active; the observed state
        // transition remains the proof that the action was delivered.
        for _ in 0..<3 {
            if waitForLabelOrValue("Revoked", of: stateIdentifier, in: app, timeout: 1) {
                return true
            }
            app.activate()
            // Activation is asynchronous: never synthesize a click — least of
            // all the coordinate fallback — until Gancho is provably
            // frontmost, or the click lands on whatever app IS.
            guard app.wait(for: .runningForeground, timeout: 3) else { continue }
            if button.waitForHittable(timeout: 3) {
                button.click()
            } else if button.isCenterOnDisplay {
                // XCTest called the button non-hittable while its center is on
                // a display: click that center anyway and prove delivery
                // through the live state transition below. An off-screen
                // center is never clicked, because the click would be clamped
                // to the screen edge and land on whatever sits there.
                button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            } else {
                continue
            }
            if waitForLabelOrValue("Revoked", of: stateIdentifier, in: app, timeout: 3) {
                return true
            }
        }
        return waitForLabelOrValue("Revoked", of: stateIdentifier, in: app, timeout: 5)
    }

    @MainActor
    private func waitForLabelOrValue(
        _ expected: String, of identifier: String, in app: XCUIApplication,
        timeout: TimeInterval = 5
    ) -> Bool {
        let element = app.descendants(matching: .any)[identifier].firstMatch
        guard element.appears(within: timeout) else { return false }
        let predicate = NSPredicate { object, _ in
            guard let element = object as? XCUIElement else { return false }
            // One canonical string, matching the strict pre-polling semantics:
            // the value when it is a non-empty string, the label otherwise.
            let canonical =
                (element.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? element.label
            return canonical == expected
        }
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor
    private func keepMCPRender(in app: XCUIApplication, named name: String) throws {
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        XCTAssertTrue(app.windows["MCP Access"].firstMatch.appears(within: 3))
        try keepRender(of: "MCP Access", in: app, named: name)
    }
}
