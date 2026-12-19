import XCTest

final class SourceAppFilterUITests: XCTestCase {
    @MainActor
    func testSourceAppFilterNarrowsHistoryAndCapturesEvidence() throws {
        try requirePhoneIdiom()
        let app = XCUIApplication()
        app.launchArguments = [
            "-skip-welcome-on-launch", "-use-temp-durable-store", "-seed-source-apps",
            "-AppleLanguages", "(en)"
        ]
        app.launch()
        defer { app.terminate() }

        let capture = app.descendants(matching: .any)["capture-screen"].firstMatch
        guard capture.appears(within: 10) else {
            XCTFail("capture screen must appear on iPhone")
            return
        }

        let filter = app.descendants(matching: .any)["history-filter-menu"].firstMatch
        guard filter.waitForHittable(timeout: 8) else {
            XCTFail("history filter menu must be reachable on iPhone")
            return
        }
        filter.tap()

        let safari = app.descendants(matching: .any)["Safari"].firstMatch
        XCTAssertTrue(safari.appears(within: 5), "Safari source filter is missing")
        XCTAssertTrue(safari.isHittable, "Safari source filter is not hittable")
        safari.tap()

        XCTAssertTrue(app.staticTexts["Safari source alpha"].appears(within: 5))
        XCTAssertTrue(app.staticTexts["Safari source link"].appears(within: 5))
        XCTAssertFalse(app.staticTexts["Xcode source sample"].exists)

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "iOS source-app filter — Safari"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
