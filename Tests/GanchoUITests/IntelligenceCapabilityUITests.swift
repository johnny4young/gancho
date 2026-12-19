import XCTest

/// `-simulate-model-unavailable` and `-simulate-sequoia-capabilities` exercise
/// both non-model states deterministically on any host OS.
final class IntelligenceCapabilityUITests: XCTestCase {
    @MainActor
    func testSimulatedSequoiaExplainsTheMacOS26Requirement() throws {
        try assertCapabilityNotice(
            argument: "-simulate-sequoia-capabilities",
            suiteSuffix: "sequoia",
            expectedSubstring: "macOS 26",
            failureContext: "the Sequoia notice must name the real requirement")
    }

    @MainActor
    func testUnavailableModelExplainsAppleIntelligence() throws {
        try assertCapabilityNotice(
            argument: "-simulate-model-unavailable",
            suiteSuffix: "intelligence-capability",
            expectedSubstring: "Apple Intelligence",
            forbiddenSubstring: "macOS 26",
            failureContext: "the notice must name Apple Intelligence")
    }

    @MainActor
    private func assertCapabilityNotice(
        argument: String,
        suiteSuffix: String,
        expectedSubstring: String,
        forbiddenSubstring: String? = nil,
        failureContext: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let app = try launchSettingsWindow(extraArguments: [
            "-use-temp-durable-store", "-start-capture-paused",
            "-ui-test-defaults-suite",
            "com.johnny4young.gancho.uitests.\(suiteSuffix)",
            argument
        ])
        defer { app.terminate() }

        let captureTab = app.buttons["settings-tab-capture"].firstMatch
        XCTAssertTrue(captureTab.appears(within: 3), file: file, line: line)
        captureTab.click()

        let openIntelligence = app.buttons["open-intelligence"].firstMatch
        XCTAssertTrue(openIntelligence.appears(within: 3), file: file, line: line)
        openIntelligence.click()

        let intelligence = app.windows["Intelligence"].firstMatch
        XCTAssertTrue(intelligence.appears(within: 5), file: file, line: line)

        let notice = intelligence.descendants(matching: .any)
            .matching(identifier: "intelligence-capability-notice").firstMatch
        XCTAssertTrue(notice.appears(within: 3), file: file, line: line)
        // SwiftUI exposes static text through `value` on macOS, while other
        // accessibility roles may expose the same content through `label`.
        let noticeText = "\(notice.label) \(notice.value as? String ?? "")"
        XCTAssertTrue(
            noticeText.contains(expectedSubstring),
            "\(failureContext), got: \(noticeText)", file: file, line: line)
        if let forbiddenSubstring {
            XCTAssertFalse(
                noticeText.contains(forbiddenSubstring),
                "unexpected \(forbiddenSubstring) in notice: \(noticeText)", file: file, line: line)
        }
    }

    @MainActor
    func testPipelineFitsInsideTheWindow() throws {
        let app = try launchSettingsWindow(extraArguments: [
            "-use-temp-durable-store", "-start-capture-paused",
            "-ui-test-defaults-suite",
            "com.johnny4young.gancho.uitests.intelligence-pipeline"
        ])
        defer { app.terminate() }

        let captureTab = app.buttons["settings-tab-capture"].firstMatch
        XCTAssertTrue(captureTab.appears(within: 3))
        captureTab.click()
        let openIntelligence = app.buttons["open-intelligence"].firstMatch
        XCTAssertTrue(openIntelligence.appears(within: 3))
        openIntelligence.click()

        let intelligence = app.windows["Intelligence"].firstMatch
        XCTAssertTrue(intelligence.appears(within: 5))
        let window = intelligence.frame
        for index in 0..<5 {
            let stage = intelligence.descendants(matching: .any)
                .matching(identifier: "intelligence-stage-\(index)").firstMatch
            XCTAssertTrue(stage.appears(within: 3), "stage \(index) missing")
            XCTAssertTrue(
                window.contains(stage.frame),
                "stage \(index) at \(stage.frame) must sit inside the window \(window)")
        }
    }
}
