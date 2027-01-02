import XCTest

/// Verifies `ProInfoView` uses native StoreKit restore/purchase controls and
/// never steers users to external checkout copy.
final class ProInfoUITests: XCTestCase {
    @MainActor
    func testProInfoShowsRestoreAndOmitsExternalCheckoutEN() throws {
        try verifyProInfo(language: "en", settingsLabel: "Settings", attachmentName: "pro-info-en")
    }

    @MainActor
    func testProInfoShowsRestoreAndOmitsExternalCheckoutES() throws {
        try verifyProInfo(
            language: "es", settingsLabel: "Configuración", attachmentName: "pro-info-es")
    }

    @MainActor
    private func verifyProInfo(
        language: String, settingsLabel: String, attachmentName: String
    ) throws {
        try requirePhoneIdiom()
        let app = XCUIApplication()
        app.launchArguments = [
            "-skip-welcome-on-launch", "-use-temp-durable-store", "-force-free-tier",
            "-AppleLanguages", "(\(language))"
        ]
        app.launch()
        defer { app.terminate() }

        try app.descendants(matching: .any)["capture-screen"].firstMatch
            .requireAppearance(within: 10, "capture screen must appear on iPhone")
        let settingsButton = app.buttons[settingsLabel].firstMatch
        try settingsButton.requireHittable(within: 5, "settings button must be tappable")
        settingsButton.tap()

        let openPro = app.buttons["open-pro"].firstMatch
        try openPro.requireHittable(within: 5, "Gancho Pro row must appear in Settings")
        openPro.tap()

        let proInfo = app.descendants(matching: .any)["pro-info"].firstMatch
        try proInfo.requireAppearance(within: 5, "Pro info screen must appear")
        let restore = app.buttons["restore-purchase"].firstMatch
        try restore.requireAppearance(within: 5, "Restore purchase button must appear")
        XCTAssertTrue(
            app.buttons["upgrade-lifetime"].firstMatch.exists
                || app.descendants(matching: .any)["iap-unavailable"].firstMatch.exists,
            "Pro screen must show a native purchase button or an unavailable notice")

        if ProcessInfo.processInfo.environment["GANCHO_CAPTURE_PRO_INFO"] == "1" {
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = attachmentName
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        XCTAssertFalse(
            app.descendants(matching: .any)["see-pro"].firstMatch.exists,
            "external pricing link must not exist on iOS")
        let externalCopy = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "gancho.app")
        ).firstMatch
        XCTAssertFalse(
            externalCopy.exists, "iOS Pro screen must not mention external gancho.app pricing")
    }
}
