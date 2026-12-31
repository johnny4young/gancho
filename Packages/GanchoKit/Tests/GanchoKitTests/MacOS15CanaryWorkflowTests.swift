import Foundation
import Testing

@Suite("macOS 15 canary workflow and floor checks")
struct MacOS15CanaryWorkflowTests {
    private static func text(_ components: String...) throws -> String {
        var url = LocalizationTests.repoRoot
        for component in components {
            url.appendPathComponent(component)
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test("Canary workflow is manual-dispatch, timeout-bounded, and uncached")
    func canaryWorkflowStructure() throws {
        let workflow = try Self.text(".github", "workflows", "macos-15-canary.yml")

        #expect(workflow.contains("workflow_dispatch:"))
        #expect(!workflow.contains("\nschedule:"))
        #expect(!workflow.contains("  schedule:"))
        #expect(workflow.contains("contents: read"))
        #expect(workflow.contains("concurrency:"))
        #expect(workflow.contains("cancel-in-progress: true"))
        #expect(workflow.contains("runs-on: macos-15"))
        #expect(workflow.contains("GANCHO_DIRECT_DOWNLOAD"))
        #expect(workflow.contains("ditto -c -k --keepParent"))
        #expect(workflow.contains("ditto -x -k"))
        #expect(workflow.contains("GH_TOKEN: ${{ github.token }}"))
        #expect(workflow.contains("scripts/smoke-launch-macos.sh"))
        #expect(workflow.contains("scripts/check-macos-floor-links.py"))
        #expect(!workflow.contains("continue-on-error: true"))
        #expect(!workflow.contains("spm-"))

        for job in ["build", "smoke-macos-15", "package-tests-macos-15"] {
            let parts = workflow.components(separatedBy: "\n  \(job):\n")
            let block = try #require(parts.dropFirst().first, "missing job \(job)")
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false)
                .prefix { $0.hasPrefix("    ") || $0.isEmpty }
                .joined(separator: "\n")
            #expect(lines.contains("timeout-minutes:"), "job \(job) must set timeout-minutes")
        }
    }

    @Test("Packaging, QA, and release workflow enforce macOS 15 linkage and smoke")
    func scriptsAndReleaseWorkflowWireFloorChecks() throws {
        let qa = try Self.text("scripts", "qa-release.sh")
        #expect(qa.contains("check-macos-floor-links.py"))
        #expect(qa.contains("SKIP_FLOOR_LINK_CHECK"))

        let dmg = try Self.text("scripts", "package-macos-dmg.sh")
        #expect(dmg.contains("check-macos-floor-links.py"))

        let zip = try Self.text("scripts", "package-macos-zip.sh")
        #expect(zip.contains("check-macos-floor-links.py"))

        let release = try Self.text(".github", "workflows", "release.yml")
        #expect(release.contains("verify-macos-15:"))
        #expect(release.contains("needs: [verify, verify-macos-15]"))
        #expect(release.contains("scripts/smoke-launch-macos.sh"))
        #expect(release.contains("check-macos-floor-links.py"))
        #expect(release.contains("GANCHO_DIRECT_DOWNLOAD"))

        let doc = try Self.text("docs", "DEPLOYMENT-FLOOR.md")
        #expect(doc.contains("macos-15-canary.yml"))
        #expect(doc.contains("check-macos-floor-links.py"))
        #expect(doc.contains("November 29, 2027"))
    }
}
