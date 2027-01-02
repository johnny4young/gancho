import XCTest

final class ClipLargePreviewUITests: XCTestCase {
    @MainActor
    func testCommandYOpensExactReadOnlyContentAndCapturesEvidence() throws {
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-open-panel-on-launch",
            "-use-temp-durable-store", "-seed-clip-editing",
            "-force-free-tier", "-start-capture-paused", "-AppleLanguages", "(en)"
        ]
        app.launch()
        defer { app.terminate() }
        app.activate()

        let search = app.textFields["search-field"].firstMatch
        guard search.appears(within: 10) else {
            throw XCTSkip("history panel is not reachable on this runner")
        }
        let row = app.descendants(matching: .any).matching(identifier: "clip-row").firstMatch
        guard row.appears(within: 10) else {
            throw XCTSkip("seeded preview clip is not reachable on this runner")
        }

        // ⌘Y is a GLOBAL shortcut: if the menu-bar-agent panel isn't frontmost
        // on this runner it would fire in whatever app is (⌘Y opens History in
        // browsers). Skip rather than drive another app.
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        try SynthesizedInput.requireForeground(app)
        app.typeKey("y", modifierFlags: .command)

        let preview = app.sheets["large-preview-window"].firstMatch
        XCTAssertTrue(preview.appears(within: 5))
        let content = app.textViews["large-preview-content"].firstMatch
        XCTAssertTrue(content.appears(within: 5))
        XCTAssertEqual(
            content.value as? String,
            "Yesterday: fixed search\nToday: improve editing\nBlockers: none")

        try keepRender(of: "large-preview-window", in: app, named: "macOS Command-Y large preview")

        app.typeKey("/", modifierFlags: .command)
        XCTAssertFalse(
            app.descendants(matching: .any)["panel-shortcuts"].firstMatch.appears(within: 1),
            "the shortcuts card must not open behind the preview")

        app.typeKey("y", modifierFlags: .command)
        XCTAssertTrue(content.waitForNonexistence(timeout: 5))
        XCTAssertTrue(search.exists, "closing the preview should return to the history panel")
    }
}
