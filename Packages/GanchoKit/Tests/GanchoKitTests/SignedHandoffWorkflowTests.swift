import Foundation
import Testing

@Suite("Signed handoff triggers")
struct SignedHandoffWorkflowTests {
    private static func read(_ path: String) -> String {
        (try? String(
            contentsOf: LocalizationTests.repoRoot.appendingPathComponent(path), encoding: .utf8))
            ?? ""
    }

    private static let workflow = read(".github/workflows/signed-handoff.yml")

    @Test("Signed handoff runs only on manual workflow_dispatch")
    func manualDispatchOnly() {
        #expect(Self.workflow.contains("\non:\n  workflow_dispatch:\n"))
        #expect(!Self.workflow.contains("\n  pull_request:"))
        #expect(!Self.workflow.contains("\n  push:"))
        #expect(!Self.workflow.contains("\n  schedule:"))
    }

    @Test("Signed handoff carries no dead push-only reporting jobs or write permissions")
    func noDeadPushReporting() {
        #expect(!Self.workflow.contains("report-main-failure:"))
        #expect(!Self.workflow.contains("github.event_name == 'push'"))
        #expect(!Self.workflow.contains("issues: write"))
    }
}
