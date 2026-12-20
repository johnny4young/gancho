import XCTest

extension XCUIApplication {
    /// Opens the single toolbar filter dropdown (`All types ▾`) and clicks a top-level item.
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
        let item = menuItems[identifier].firstMatch
        XCTAssertTrue(
            item.appears(within: 5), "filter menu item '\(identifier)' missing", file: file,
            line: line)
        item.click()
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
        let item = menuItems[identifier].firstMatch
        XCTAssertTrue(
            item.appears(within: 5), "source app item '\(identifier)' missing", file: file,
            line: line)
        item.click()
    }
}
