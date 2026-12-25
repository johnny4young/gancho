import XCTest

/// The upgrade window on the free tier, opened from Settings › Pro: the
/// purchase is the one filled verb.
extension DesignV4SnapshotUITests {
    @MainActor func testPaywallLight() throws { try paywall(appearance: "light") }

    @MainActor func testPaywallDark() throws { try paywall(appearance: "dark") }

    @MainActor private func paywall(appearance: String) throws {
        let app = try launchSettingsWindow(
            extraArguments: stableArguments(appearance) + ["-force-free-tier"])
        defer { app.terminate() }
        let tab = app.windows["Settings"].buttons["settings-tab-pro"].firstMatch
        XCTAssertTrue(tab.appears(within: 3))
        tab.click()
        let open = app.windows["Settings"].buttons["pro-see-what-pro-adds"].firstMatch
        XCTAssertTrue(open.appears(within: 5))
        open.click()
        XCTAssertTrue(app.descendants(matching: .any)["paywall"].firstMatch.appears(within: 6))
        XCTAssertTrue(app.buttons["stay-free-button"].firstMatch.exists)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        try DesignSnapshot.save(
            DesignSnapshot.renderWindow(titled: "Gancho Pro", named: "paywall", in: renders),
            named: "paywall-\(appearance)")
    }
}
