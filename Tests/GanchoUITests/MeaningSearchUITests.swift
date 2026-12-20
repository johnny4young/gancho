import XCTest

final class MeaningSearchUITests: XCTestCase {
    @MainActor func testEnglishLight() throws { try verify("en", "light") }
    @MainActor func testEnglishDark() throws { try verify("en", "dark") }
    @MainActor func testSpanishLight() throws { try verify("es", "light") }
    @MainActor func testSpanishDark() throws { try verify("es", "dark") }
    @MainActor private func verify(_ language: String, _ appearance: String) throws {
        continueAfterFailure = false
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch", "-use-temp-durable-store",
            "-seed-source-apps", "-force-free-tier", "-start-capture-paused",
            "-ui-test-related-results",
            "-ui-test-defaults-suite", "com.johnny4young.gancho.uitests.meaning.\(UUID())",
            "-opaque-panel-for-ui-test", "-place-panel-for-ui-test", "-AppleLanguages",
            "(\(language))",
            "-appearance", appearance, "-panel-content-width", "720", "-panel-content-height",
            "460",
            "-panel-text-size", "large"
        ]
        app.launch()
        defer { app.terminate() }
        app.activate()
        let rows = app.descendants(matching: .any).matching(identifier: "clip-row")
        XCTAssertTrue(rows.firstMatch.appears(within: 10))
        let query = app.textFields["search-field"].firstMatch
        XCTAssertTrue(query.exists)
        try typeTextReliably("syntheticnomatch", into: query, in: app)
        let noResults = app.descendants(matching: .any)["panel-empty-noresults"].firstMatch
        XCTAssertTrue(noResults.appears(within: 5))
        app.selectFilterMenuItem("search-mode-meaning", timeout: 5)
        let modeChip = app.buttons["search-mode-chip"].firstMatch
        XCTAssertTrue(modeChip.appears(within: 5))
        let status = app.descendants(matching: .any)["meaning-search-status"].firstMatch
        XCTAssertTrue(
            rows.firstMatch.appears(within: 5),
            "Meaning lists the related clips; query \(query.value ?? "nil"), chip "
                + "\(modeChip.exists), status \(status.exists), no results \(noResults.exists)")
        XCTAssertTrue(
            app.descendants(matching: .any)["meaning-search-status"].firstMatch.exists)
        try keepRender(
            of: "history-panel", in: app,
            named: "Meaning search synthetic routing — \(language) — \(appearance)")
        modeChip.click()
        XCTAssertTrue(modeChip.waitForNonexistence(timeout: 3))
        XCTAssertTrue(noResults.appears(within: 5), "Fuzzy has no related rows")
    }
}
