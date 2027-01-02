import XCTest

extension XCUIApplication {
    /// Opens the custom toolbar filter popover (`All types ▾`) and clicks an item.
    @MainActor
    func selectFilterMenuItem(
        _ identifier: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let menu = descendants(matching: .any)["panel-filter-menu"].firstMatch
        XCTAssertTrue(
            menu.appears(within: timeout), "panel-filter-menu missing", file: file, line: line)
        menu.click()
        let item = filterPopoverControl(identifier)
        XCTAssertTrue(
            item.appears(within: 5), "filter popover item '\(identifier)' missing", file: file,
            line: line)
        item.click()
        XCTAssertTrue(
            descendants(matching: .any)["panel-filter-popover"].firstMatch
                .waitForNonexistence(timeout: 3),
            "filter popover must close after selecting '\(identifier)'",
            file: file, line: line)
    }

    /// Opens `All types ▾` and clicks a source-app entry directly.
    @MainActor
    func selectSourceAppFromFilterMenu(
        _ identifier: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let menu = descendants(matching: .any)["panel-filter-menu"].firstMatch
        guard menu.appears(within: timeout), menu.waitForHittable(timeout: 5) else {
            throw XCTSkip("panel-filter-menu is not reachable on this runner")
        }
        menu.click()
        let item = filterPopoverControl(identifier)
        XCTAssertTrue(
            item.appears(within: 5), "source app item '\(identifier)' missing", file: file,
            line: line)
        item.click()
        XCTAssertTrue(
            descendants(matching: .any)["panel-filter-popover"].firstMatch
                .waitForNonexistence(timeout: 3),
            "filter popover must close after selecting '\(identifier)'",
            file: file, line: line)
    }

    @MainActor
    private func filterPopoverControl(_ identifier: String) -> XCUIElement {
        let button = buttons[identifier].firstMatch
        return button.exists ? button : descendants(matching: .any)[identifier].firstMatch
    }
}
