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

    @Test("A failed or timed-out run on main opens one issue; pull requests never do")
    func mainFailureOpensAnIssue() throws {
        let parts = Self.workflow.components(separatedBy: "\n  report-main-failure:\n")
        let job = try #require(parts.dropFirst().first, "no report job")
        #expect(job.contains("needs: [signed-handoff]"))
        #expect(job.contains("always() && github.event_name == 'push'"))
        #expect(
            job.contains(
                #"contains(fromJSON('["failure","cancelled"]'), needs.signed-handoff.result)"#))
        #expect(job.contains("issues: write"))
        #expect(!parts[0].contains("issues: write"), "only the report job may write issues")
    }
}
