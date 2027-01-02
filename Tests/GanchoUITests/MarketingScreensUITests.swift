import AppKit
import XCTest

/// Captures all macOS marketing screenshots for `site/assets/` from the real app
/// using rich, synthetic fixtures (`-seed-marketing-showcase`). Run explicitly via:
/// `TEST_RUNNER_GANCHO_MARKETING_SCREENS=1 xcodebuild test -project Gancho.xcodeproj
///   -scheme Gancho -only-testing:GanchoUITests/MarketingScreensUITests ...`
final class MarketingScreensUITests: XCTestCase {
    private static func skipUnlessEnabled() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["GANCHO_MARKETING_SCREENS"] == "1",
            "marketing captures run only when GANCHO_MARKETING_SCREENS=1")
    }

    @MainActor
    private func launchShowcase(_ extra: [String]) -> XCUIApplication {
        let app = GanchoUITestApplication()
        app.launchArguments =
            [
                "-open-panel-on-launch",
                "-use-temp-durable-store", "-seed-marketing-showcase", "-force-free-tier",
                "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
                "-suppress-storage-notice-for-ui-test", "-suppress-paused-notice-for-ui-test",
                "-ui-test-paste-target", "Xcode", "-ui-test-paste-sink", "pasted",
                "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
            ] + extra
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        let rows = app.descendants(matching: .any).matching(identifier: "clip-row")
        XCTAssertTrue(
            rows.element(boundBy: 5).appears(within: 15),
            "marketing showcase must seed rich clips before capture")
        return app
    }

    @MainActor
    private func select(_ predicate: NSPredicate, in app: XCUIApplication) {
        let rows = app.descendants(matching: .any).matching(identifier: "clip-row")
        let row = rows.matching(predicate).firstMatch
        XCTAssertTrue(row.appears(within: 5))
        row.click()
        let selected = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isSelected == true"), object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 3), .completed)
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
    }

    @MainActor
    func testReleaseHeroActionPanelDark() throws {
        try Self.skipUnlessEnabled()
        let app = launchShowcase(["-appearance", "dark"])
        defer { app.terminate() }
        select(NSPredicate(format: "label CONTAINS %@", "loadClip"), in: app)
        try SynthesizedInput.requireForeground(app)
        app.typeKey("k", modifierFlags: .command)
        XCTAssertTrue(
            app.descendants(matching: .any)["transform-popover"].firstMatch.appears(within: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        try keepRender(of: "history-panel", in: app, named: "v0.12.0-release")
    }

    @MainActor
    func testReleaseHeroV014Dark() throws {
        try Self.skipUnlessEnabled()
        let app = launchShowcase(["-appearance", "dark", "-seed-markdown-table"])
        defer { app.terminate() }
        try SynthesizedInput.requireForeground(app)
        app.typeKey("d", modifierFlags: .command)
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        select(NSPredicate(format: "label CONTAINS %@", "Latency"), in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["markdown-table"].firstMatch.appears(within: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        try keepRender(of: "history-panel", in: app, named: "v0.14.0-release")
    }

    @MainActor
    func testReleaseHeroV015Dark() throws {
        try Self.skipUnlessEnabled()
        let app = launchShowcase(["-appearance", "dark"])
        defer { app.terminate() }
        select(NSPredicate(format: "label CONTAINS %@", "docs.gancho.app"), in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["peek-link-hero"].firstMatch.appears(within: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        try keepRender(of: "history-panel", in: app, named: "v0.15.0-release")
    }

    @MainActor
    func testReleaseHeroV016Dark() throws {
        try Self.skipUnlessEnabled()
        let app = launchShowcase(["-appearance", "dark", "-show-sync-opt-in"])
        defer { app.terminate() }
        XCTAssertTrue(
            app.descendants(matching: .any)["sync-opt-in-prompt"].firstMatch.appears(within: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        try keepRender(of: "history-panel", in: app, named: "v0.16.0-release")
    }

    @MainActor
    func testPanelLinkPeekLight() throws {
        try Self.skipUnlessEnabled()
        let app = launchShowcase(["-appearance", "light"])
        defer { app.terminate() }
        select(NSPredicate(format: "label CONTAINS %@", "docs.gancho.app"), in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["peek-link-hero"].firstMatch.appears(within: 5))
        try keepRender(of: "history-panel", in: app, named: "screen-panel-peek")
    }

    @MainActor
    func testPanelGalleryColorDark() throws {
        try Self.skipUnlessEnabled()
        let app = launchShowcase(["-appearance", "dark", "-panel-layout", "gallery"])
        defer { app.terminate() }
        XCTAssertTrue(
            app.descendants(matching: .any)["panel-gallery"].firstMatch.appears(within: 5))
        select(NSPredicate(format: "label CONTAINS %@", "#0B7A6F"), in: app)
        try keepRender(of: "history-panel", in: app, named: "screen-panel-gallery")
    }

    @MainActor
    func testPanelAmbientImageDark() throws {
        try Self.skipUnlessEnabled()
        let app = launchShowcase(["-appearance", "dark", "-panel-ambient-tint", "YES"])
        defer { app.terminate() }
        select(NSPredicate(format: "label CONTAINS %@", "1280 × 720"), in: app)
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        try keepRender(of: "history-panel", in: app, named: "screen-panel-ambient")
    }

    @MainActor
    func testPanelOCRPeekDark() throws {
        try Self.skipUnlessEnabled()
        let app = launchShowcase(["-appearance", "dark"])
        defer { app.terminate() }
        select(NSPredicate(format: "label CONTAINS %@", "720 × 340"), in: app)
        let copyText = app.descendants(matching: .any)["image-copy-text"].firstMatch
        XCTAssertTrue(copyText.appears(within: 8))
        copyText.click()
        XCTAssertTrue(
            app.descendants(matching: .any)["peek-ocr-line-0"].firstMatch.appears(within: 25))
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        try keepRender(of: "history-panel", in: app, named: "screen-ocr-peek")
    }

    @MainActor
    func testLibraryLight() throws {
        try Self.skipUnlessEnabled()
        let token = UUID().uuidString
        let app = launchShowcase([
            "-appearance", "light", "-place-library-for-ui-test",
            "-library-board-size-for-ui-test", "-command-nonce", token
        ])
        defer { app.terminate() }
        GanchoUITestCommands.post("library", token: token)
        let library = app.windows["Library"].firstMatch
        XCTAssertTrue(library.appears(within: 6))
        let cards = library.buttons.matching(identifier: "library-clip")
        let seeded = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "count >= 6"), object: cards)
        XCTAssertEqual(XCTWaiter.wait(for: [seeded], timeout: 10), .completed)
        try SynthesizedInput.requireForeground(app)
        library.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.01)).hover()
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        try keepRender(of: "Library", in: app, named: "screen-library")
    }

    @MainActor
    func testPrivacySettingsLight() throws {
        try Self.skipUnlessEnabled()
        let app = try launchSettingsWindow(extraArguments: [
            "-appearance", "light", "-seed-marketing-showcase",
            "-suppress-storage-notice-for-ui-test", "-AppleLocale", "en_US"
        ])
        defer { app.terminate() }
        let privacyButton = app.windows["Settings"].buttons["settings-tab-privacy"].firstMatch
        XCTAssertTrue(privacyButton.appears(within: 5))
        privacyButton.click()
        let skipped = app.windows["Settings"].descendants(matching: .any)["privacy-status-skipped"]
            .firstMatch
        XCTAssertTrue(skipped.appears(within: 8))
        let populated = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "14"), object: skipped)
        _ = XCTWaiter.wait(for: [populated], timeout: 6)
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        try keepRender(of: "Settings", in: app, named: "screen-privacy-settings")
    }
}
