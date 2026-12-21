import XCTest

/// Verifies Peek layout safety in compact (760x480) and standard/large panels:
/// secret (masked and revealed), Private Mode, and image sizing across selection
/// changes and DetachedPeek without clipping `peek-dock`.
final class PeekCompactLayoutUITests: XCTestCase {
    @MainActor
    func testCompactPanelKeepsDockInsideFrameForSecretAndPrivateMode() throws {
        try verifyCompactSecretAndPrivateLayout(appearance: "light", textSize: "large")
        try verifyCompactSecretAndPrivateLayout(appearance: "dark", textSize: "large")
    }

    @MainActor
    func testStandardPanelKeepsNonPreviewStageExpanded() throws {
        let nonce = UUID().uuidString
        let app = launchPanel(
            nonce: nonce,
            seeds: ["-seed-peek-secret"],
            appearance: "light",
            width: 864,
            height: 540,
            textSize: "standard"
        )
        defer { app.terminate() }

        let panel = app.dialogs["history-panel"].firstMatch
        XCTAssertTrue(panel.appears(within: 15))
        selectSecretRow(in: app)

        let secretHero = app.descendants(matching: .any)["peek-secret-hero"].firstMatch
        XCTAssertTrue(secretHero.appears(within: 5))
        assertDockInside(panel: panel, in: app, context: "standard secret masked")

        GanchoUITestCommands.post("togglePrivateMode", token: nonce)
        let privateNotice = app.descendants(matching: .any)["peek-private-mode"].firstMatch
        XCTAssertTrue(privateNotice.appears(within: 5))
        XCTAssertGreaterThanOrEqual(
            privateNotice.frame.height, 140,
            "Private Mode stage should stay visually expanded in a standard panel")
        assertDockInside(panel: panel, in: app, context: "standard private mode")
        try keepRender(of: "history-panel", in: app, named: "standard-private-light")
    }

    @MainActor
    func testImagePeekSizesOnFirstOpen() throws {
        for (appearance, width, height, tag) in [
            ("light", 864, 540, "standard-image-light"),
            ("dark", 864, 540, "standard-image-dark")
        ] {
            let app = launchPanel(
                nonce: UUID().uuidString,
                seeds: ["-seed-recognized-text-image"],
                appearance: appearance,
                width: width,
                height: height,
                textSize: "standard"
            )
            defer { app.terminate() }

            let panel = app.dialogs["history-panel"].firstMatch
            XCTAssertTrue(panel.appears(within: 15))
            let regionToggle = app.descendants(matching: .any)["peek-region-toggle"].firstMatch
            XCTAssertTrue(regionToggle.appears(within: 10))
            assertDockInside(panel: panel, in: app, context: tag)
            try keepRender(of: "history-panel", in: app, named: tag)
        }
    }

    @MainActor
    func testImagePeekSizesAfterSecretSwitchAndInDetachedWindow() throws {
        let nonce = UUID().uuidString
        let app = launchPanel(
            nonce: nonce,
            seeds: ["-seed-visual-library", "-seed-peek-secret"],
            appearance: "light",
            width: 1_080,
            height: 680,
            textSize: "standard"
        )
        defer { app.terminate() }

        let panel = app.dialogs["history-panel"].firstMatch
        XCTAssertTrue(panel.appears(within: 15))

        selectSecretRow(in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["peek-secret-hero"].firstMatch.appears(within: 5))

        let imageRow = app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(NSPredicate(format: "label BEGINSWITH 'image,'")).firstMatch
        XCTAssertTrue(imageRow.appears(within: 5))
        imageRow.click()

        let regionToggle = app.descendants(matching: .any)["peek-region-toggle"].firstMatch
        XCTAssertTrue(regionToggle.appears(within: 5))
        let hero = app.descendants(matching: .any)["peek-hero"].firstMatch
        XCTAssertTrue(hero.appears(within: 5))
        XCTAssertGreaterThan(
            hero.frame.height, 260,
            "image hero in a large panel should use the measured viewport height, not the 184 pt fallback"
        )
        assertDockInside(panel: panel, in: app, context: "large panel image peek")
        try keepRender(of: "history-panel", in: app, named: "large-image-light")

        let popOut = panel.buttons["peek-pop-out"].firstMatch
        XCTAssertTrue(popOut.appears(within: 5))
        popOut.click()
        XCTAssertTrue(panel.waitForNonexistence(timeout: 5))

        let detached = app.children(matching: .any).matching(
            NSPredicate(
                format: "(elementType == %lu OR elementType == %lu) AND identifier == %@",
                XCUIElement.ElementType.window.rawValue,
                XCUIElement.ElementType.dialog.rawValue,
                "detached-peek-window")
        ).firstMatch
        XCTAssertTrue(detached.appears(within: 5))
        XCTAssertTrue(
            detached.descendants(matching: .any)["peek-region-toggle"].firstMatch
                .appears(within: 5))
        let detachedDock = detached.descendants(matching: .any)["peek-dock"].firstMatch
        XCTAssertTrue(detachedDock.appears(within: 5))
        XCTAssertTrue(
            detached.frame.insetBy(dx: -1, dy: -1).contains(detachedDock.frame),
            "detached peek dock (\(detachedDock.frame)) must fit within window (\(detached.frame))")
    }

    // MARK: - Helpers

    @MainActor
    private func verifyCompactSecretAndPrivateLayout(
        appearance: String, textSize: String
    ) throws {
        let nonce = UUID().uuidString
        let app = launchPanel(
            nonce: nonce,
            seeds: ["-seed-peek-secret"],
            appearance: appearance,
            width: 760,
            height: 480,
            textSize: textSize
        )
        defer { app.terminate() }

        let panel = app.dialogs["history-panel"].firstMatch
        XCTAssertTrue(panel.appears(within: 15))
        selectSecretRow(in: app)

        XCTAssertTrue(
            app.descendants(matching: .any)["peek-secret-hero"].firstMatch.appears(within: 5))
        try keepRender(
            of: "history-panel", in: app,
            named: "compact-secret-masked-\(appearance)-\(textSize)")
        assertDockInside(
            panel: panel, in: app, context: "compact secret masked (\(appearance)/\(textSize))")

        let reveal = app.buttons["peek-reveal-button"].firstMatch
        XCTAssertTrue(reveal.appears(within: 5))
        reveal.click()
        XCTAssertTrue(app.staticTexts["peek-revealed"].firstMatch.appears(within: 5))
        try keepRender(
            of: "history-panel", in: app,
            named: "compact-secret-revealed-\(appearance)-\(textSize)")
        assertDockInside(
            panel: panel, in: app, context: "compact secret revealed (\(appearance)/\(textSize))")

        GanchoUITestCommands.post("togglePrivateMode", token: nonce)
        XCTAssertTrue(
            app.descendants(matching: .any)["peek-private-mode"].firstMatch.appears(within: 5))
        try keepRender(
            of: "history-panel", in: app,
            named: "compact-private-\(appearance)-\(textSize)")
        assertDockInside(
            panel: panel, in: app, context: "compact private mode (\(appearance)/\(textSize))")
    }

    @MainActor
    private func selectSecretRow(in app: XCUIApplication) {
        let row = app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(NSPredicate(format: "label BEGINSWITH 'secret,'")).firstMatch
        XCTAssertTrue(row.appears(within: 10))
        row.click()
    }

    @MainActor
    private func assertDockInside(
        panel: XCUIElement, in app: XCUIApplication, context: String
    ) {
        let dock = app.descendants(matching: .any)["peek-dock"].firstMatch
        XCTAssertTrue(dock.appears(within: 5), "peek-dock missing in \(context)")
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.appears(within: 5), "search-field missing in \(context)")
        let panelFrame = panel.frame
        let bounds = panelFrame.insetBy(dx: -1, dy: -1)
        XCTAssertTrue(
            bounds.contains(search.frame),
            "search-field (\(search.frame)) clipped outside panel (\(panelFrame)) in \(context)")
        XCTAssertTrue(
            bounds.contains(dock.frame),
            "peek-dock (\(dock.frame)) clipped outside panel (\(panelFrame)) in \(context)")
    }

    @MainActor
    private func launchPanel(
        nonce: String,
        seeds: [String],
        appearance: String,
        width: Int,
        height: Int,
        textSize: String
    ) -> XCUIApplication {
        continueAfterFailure = false
        let app = GanchoUITestApplication()
        app.launchArguments =
            [
                "-open-panel-on-launch", "-use-temp-durable-store",
                "-force-free-tier", "-start-capture-paused",
                "-command-nonce", nonce,
                "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
                "-suppress-storage-notice-for-ui-test", "-suppress-paused-notice-for-ui-test",
                "-ui-test-paste-target", "Terminal",
                "-AppleLanguages", "(en)",
                "-appearance", appearance,
                "-panel-text-size", textSize,
                "-panel-content-width", "\(width)",
                "-panel-content-height", "\(height)",
                "-ui-test-defaults-suite",
                "com.johnny4young.gancho.uitests.peek-layout.\(UUID().uuidString)"
            ] + seeds
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        return app
    }
}
