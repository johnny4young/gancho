import XCTest

/// Captures the iPhone marketing screenshot for `site/assets/screen-ios-masked.png`
/// from the real iOS Simulator using populated synthetic showcase clips.
/// Run explicitly via `TEST_RUNNER_GANCHO_MARKETING_SCREENS=1 xcodebuild test ...`.
final class MarketingScreensiOSUITests: XCTestCase {
    @MainActor
    func testMaskedSecretOverPopulatedHome() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["GANCHO_MARKETING_SCREENS"] == "1",
            "marketing captures run only when GANCHO_MARKETING_SCREENS=1")
        let app = XCUIApplication()
        app.launchArguments = [
            "-skip-welcome-on-launch", "-use-temp-durable-store",
            "-seed-marketing-showcase", "-ui-test-pasteboard-hints", "link",
            "-force-free-tier", "-AppleLanguages", "(en)"
        ]
        app.launch()
        defer { app.terminate() }

        let rows = app.descendants(matching: .any).matching(identifier: "clip-row")
        XCTAssertTrue(
            rows.element(boundBy: 4).appears(within: 12),
            "populated iOS showcase clips must load before capture")

        let secretRow = rows.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Secret,")
        ).firstMatch
        XCTAssertTrue(secretRow.appears(within: 5), "the masked secret row must appear")
        secretRow.press(forDuration: 1.0)

        XCTAssertTrue(app.buttons["Copy"].firstMatch.appears(within: 5))
        XCTAssertFalse(app.buttons["clip-share-action"].exists)
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "screen-ios-masked"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testViewportShowcaseCapture() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["GANCHO_MARKETING_SCREENS"] == "1",
            "marketing captures run only when GANCHO_MARKETING_SCREENS=1")
        let app = XCUIApplication()
        app.launchArguments = [
            "-skip-welcome-on-launch", "-use-temp-durable-store",
            "-seed-marketing-showcase", "-ui-test-pasteboard-hints", "link",
            "-force-free-tier", "-AppleLanguages", "(en)"
        ]
        app.launch()
        defer { app.terminate() }

        let rows = app.descendants(matching: .any).matching(identifier: "clip-row")
        XCTAssertTrue(
            rows.element(boundBy: 4).appears(within: 12),
            "populated iOS showcase clips must load before capture")

        let screenshot = app.screenshot()
        let pixelWidth =
            screenshot.image.cgImage?.width
            ?? Int((screenshot.image.size.width * screenshot.image.scale).rounded())
        let pixelHeight =
            screenshot.image.cgImage?.height
            ?? Int((screenshot.image.size.height * screenshot.image.scale).rounded())
        let layout = app.hasSplitSidebar ? "split" : "compact"
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "screen-ios-\(layout)-\(pixelWidth)x\(pixelHeight)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
