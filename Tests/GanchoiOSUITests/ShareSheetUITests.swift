import XCTest

/// The share extension end to end: Safari shares a page, the sheet shows what
/// will be saved, and Gancho receives it with the title, board and pin chosen.
final class ShareSheetUITests: XCTestCase {
    @MainActor
    func testTheInstantSwitchSavesWithoutTheSheet() throws {
        let gancho = try launchGancho(instant: true)
        defer { gancho.terminate() }
        let safari = try openShareSheetInSafari(instant: true)
        defer { safari.terminate() }
        XCTAssertFalse(
            safari.descendants(matching: .any)["share-save-button"].firstMatch
                .appears(within: 4), "no sheet with the switch on")
        gancho.activate()
        let row = gancho.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'clip-row' AND label CONTAINS %@", "example.com")
        ).firstMatch
        XCTAssertTrue(row.appears(within: 15), "the share was saved at once")
    }

    @MainActor
    func testSharingFromSafariSavesTheTitleBoardAndPin() throws {
        let gancho = try launchGancho(instant: false)
        defer { gancho.terminate() }
        // The seeded boards must exist before the sheet reads their snapshot.
        let seeded = gancho.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Seed board 1")
        ).firstMatch
        XCTAssertTrue(seeded.appears(within: 10))

        let safari = try openShareSheetInSafari(instant: false)
        defer { safari.terminate() }
        let save = safari.descendants(matching: .any)["share-save-button"].firstMatch
        XCTAssertTrue(save.appears(within: 10), "the sheet shows what will be saved")
        let preview = safari.descendants(matching: .any)["share-preview"].firstMatch
        XCTAssertTrue(preview.label.contains("example.com"), preview.label)
        // The field starts with the page title the sharing app handed over.
        let title = safari.textFields["share-title-field"].firstMatch
        title.tap()
        let current = (title.value as? String) ?? ""
        title.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        title.typeText("Synthetic share")
        let board = safari.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'share-board-chip' AND label == 'Seed board 1'")
        ).firstMatch
        XCTAssertTrue(board.exists)
        board.tap()
        XCTAssertTrue(board.isSelected)
        let pin = safari.switches["share-pin-toggle"].switches.firstMatch
        pin.tap()
        XCTAssertEqual(pin.value as? String, "1")
        save.tap()
        XCTAssertTrue(
            save.waitForNonexistence(timeout: 5), "the sheet closes once the share is saved")

        gancho.activate()
        let row = gancho.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'clip-row' AND label CONTAINS %@", "example.com")
        ).firstMatch
        XCTAssertTrue(row.appears(within: 15), "the shared page arrives")
        row.tap()
        let titled = gancho.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR value == %@", "Synthetic share", "Synthetic share")
        ).firstMatch
        XCTAssertTrue(titled.appears(within: 5), "titled as typed in the sheet")
        XCTAssertTrue(
            gancho.buttons["Pinned"].firstMatch.appears(within: 5), "and pinned")
        gancho.buttons["Done"].firstMatch.tap()
        let chip = gancho.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Seed board 1")
        ).firstMatch
        XCTAssertTrue(chip.appears(within: 5))
        chip.tap()
        XCTAssertTrue(
            row.appears(within: 5), "and on the board chosen in the sheet")
    }

    @MainActor
    private func launchGancho(instant: Bool) throws -> XCUIApplication {
        try requirePhoneIdiom()
        let gancho = XCUIApplication()
        gancho.launchArguments = [
            "-skip-welcome-on-launch", "-use-temp-durable-store", "-seed-sample-boards",
            "-share-saves-instantly", instant ? "YES" : "NO", "-AppleLanguages", "(en)"
        ]
        gancho.launch()
        guard
            gancho.descendants(matching: .any)["capture-screen"].firstMatch
                .appears(within: 10)
        else {
            gancho.terminate()
            return try XCTUnwrap(
                nil as XCUIApplication?, "capture screen must appear on iPhone")
        }
        return gancho
    }

    /// Safari on a page, its share sheet, and Gancho picked from the row.
    @MainActor
    private func openShareSheetInSafari(instant: Bool) throws -> XCUIApplication {
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCUIDevice.shared.system.open(URL(string: "https://example.com")!)
        guard safari.wait(for: .runningForeground, timeout: 15) else {
            throw XCTSkip("Safari did not open on this runner")
        }
        let more = safari.buttons["MoreMenuButton"].firstMatch
        guard more.appears(within: 10) else { throw XCTSkip("no Safari menu") }
        // A share before the page loads carries no URL, and the load closes an open menu.
        let page = safari.descendants(matching: .any).matching(
            NSPredicate(format: "label == 'Example Domain'")
        ).firstMatch
        guard page.appears(within: 30) else {
            throw XCTSkip("example.com did not load on this runner")
        }
        let share = safari.descendants(matching: .any).matching(
            NSPredicate(format: "label == 'Share'")
        ).firstMatch
        // Safari's toolbar can report no hit point for this button and can drop a tap.
        for _ in 0..<3 where !share.exists && more.exists {
            more.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            _ = share.appears(within: 4)
        }
        XCTAssertTrue(share.exists)
        share.tap()
        let target = safari.descendants(matching: .any).matching(
            NSPredicate(format: "label == 'Gancho' OR label == 'Save to Gancho'")
        ).firstMatch
        XCTAssertTrue(target.appears(within: 10), "Gancho is offered in the share sheet")
        // The sheet can drop a tap while it settles: the switch closes it, the
        // sheet mode shows Gancho's own sheet.
        let save = safari.descendants(matching: .any)["share-save-button"].firstMatch
        var taken = false
        for _ in 0..<3 where !taken && target.exists {
            target.tap()
            taken = instant ? target.waitForNonexistence(timeout: 6) : save.appears(within: 6)
        }
        if instant { XCTAssertTrue(taken, "Gancho takes the tap on its share cell") }

        return safari
    }
}
