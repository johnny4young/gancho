import UIKit
import XCTest

extension XCTestCase {
    @MainActor
    func requirePhoneIdiom(
        _ reason: String = "this layout is iPhone only",
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            throw XCTSkip(reason, file: file, line: line)
        }
    }

    @MainActor
    func requirePadIdiom(
        _ reason: String = "the split view is iPad only",
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip(reason, file: file, line: line)
        }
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
}
