import AppKit
import XCTest

extension DesignV4SnapshotUITests {
    // MARK: ⌘K — the action panel over the code clip's peek.

    @MainActor func testPanelActionPanelLight() throws {
        try actionPanel(appearance: "light")
    }

    @MainActor func testPanelActionPanelDark() throws {
        try actionPanel(appearance: "dark")
    }

    @MainActor private func actionPanel(appearance: String) throws {
        let app = GanchoUITestApplication()
        app.launchArguments =
            stableArguments(appearance) + [
                "-open-panel-on-launch", "-seed-visual-library",
                "-force-free-tier", "-opaque-panel-for-ui-test", "-place-panel-for-ui-test",
                "-suppress-storage-notice-for-ui-test", "-suppress-paused-notice-for-ui-test",
                "-ui-test-paste-target", "Xcode", "-ui-test-paste-sink", "pasted",
                "-AppleLanguages", "(en)"
            ]
        app.launch()
        defer { app.terminate() }
        // The code clip is the newest seed, so it is selected on open.
        let code = app.descendants(matching: .any).matching(identifier: "clip-row")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "code,")).firstMatch
        XCTAssertTrue(code.appears(within: 8))
        try SynthesizedInput.requireForeground(app)
        app.typeKey("k", modifierFlags: .command)
        XCTAssertTrue(
            app.descendants(matching: .any)["transform-popover"].firstMatch.appears(within: 5))
        try DesignSnapshot.save(settledPanel(of: app), named: "panel-action-panel-\(appearance)")
    }

    /// The panel once two renders in a row match, so the action panel has
    /// finished arriving however long that took. A render taken while another
    /// app holds the focus has no caret, so it never counts.
    @MainActor private func settledPanel(of app: XCUIApplication) throws -> NSImage {
        var last: Data?
        for attempt in 0..<20 {
            if app.state == .runningForeground {
                let file = try DesignSnapshot.requestRender(
                    of: "Gancho", named: "panel-\(attempt)", in: renders)
                let render = try Data(contentsOf: file)
                if render == last { return try XCTUnwrap(NSImage(data: render)) }
                last = render
            } else {
                app.activate()
                last = nil
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTFail("the action panel never settled")
        return try XCTUnwrap(last.flatMap(NSImage.init(data:)))
    }
}
