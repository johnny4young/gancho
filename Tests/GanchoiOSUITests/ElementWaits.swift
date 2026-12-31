import UIKit
import XCTest

extension XCTestCase {
    @MainActor
    func requirePhoneIdiom(
        _ reason: String = "this layout is iPhone only",
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            throw XCTSkip(reason, file: file, line: line)
        }
    }
}

extension XCUIApplication {
    /// True when the running viewport renders the persistent split-view sidebar
    /// (iPad or unfolded foldable phone) instead of the compact stack.
    @MainActor
    var hasSplitSidebar: Bool {
        descendants(matching: .any)["sidebar-board-row"].firstMatch.exists
    }
}

extension XCUIElement {
    /// `waitForExistence` first looks after a second even when the element is
    /// already there; one check up front skips that second.
    @MainActor
    func appears(within timeout: TimeInterval) -> Bool {
        exists || waitForExistence(timeout: timeout)
    }

    @MainActor
    func waitForNonexistence(timeout: TimeInterval) -> Bool {
        !exists || waitForNonExistence(timeout: timeout)
    }

    @MainActor
    func waitForHittable(timeout: TimeInterval) -> Bool {
        if exists && isHittable { return true }
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND hittable == true"), object: self)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    /// Fails and stops the test when an element the app owns never appears. A
    /// skip there would turn a regression green.
    @MainActor
    func requireAppearance(
        within timeout: TimeInterval, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        _ = try XCTUnwrap(appears(within: timeout) ? self : nil, message, file: file, line: line)
    }

    /// `requireAppearance` for an element the test is about to tap.
    @MainActor
    func requireHittable(
        within timeout: TimeInterval, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        _ = try XCTUnwrap(
            waitForHittable(timeout: timeout) ? self : nil, message, file: file, line: line)
    }
}
