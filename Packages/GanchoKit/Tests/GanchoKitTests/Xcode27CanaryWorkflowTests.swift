import Foundation
import Testing

@Suite("Xcode 27 canary workflow")
struct Xcode27CanaryWorkflowTests {
    private static let workflowPath = ".github/workflows/xcode-27-canary.yml"
    private static let ciWorkflowPath = ".github/workflows/ci.yml"
    private static let selectorPath = "scripts/select-xcode-27.sh"

    private func source(_ path: String) throws -> String {
        try String(
            contentsOf: LocalizationTests.repoRoot.appendingPathComponent(path),
            encoding: .utf8)
    }

    private func jobBlock(_ source: String, name: String) throws -> String {
        let parts = source.components(separatedBy: "\n  \(name):\n")
        let block = try #require(parts.dropFirst().first, "missing job: \(name)")
        return block.split(separator: "\n", omittingEmptySubsequences: false)
            .prefix { $0.hasPrefix("    ") || $0.isEmpty }
            .joined(separator: "\n")
    }

    @Test("Canary workflow is manual-only, least-privilege, and serialized")
    func workflowStructure() throws {
        let workflow = try source(Self.workflowPath)
        #expect(workflow.contains("workflow_dispatch:"))
        #expect(!workflow.contains("\n  schedule:"))
        #expect(workflow.contains("\npermissions:\n  contents: read\n"))
        #expect(workflow.contains("\nconcurrency:\n  group: xcode-27-canary\n"))
        #expect(workflow.contains("  cancel-in-progress: false\n"))

        let canary = try jobBlock(workflow, name: "canary")
        #expect(canary.contains("runs-on: xcode-27"))
        #expect(canary.contains("timeout-minutes: 60"))
        #expect(!canary.contains("issues: write"))
        #expect(canary.contains("SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH"))
        #expect(canary.contains("xcode-spm-xcode27-"))
        #expect(!canary.contains("Packages/GanchoKit/.build"))
        #expect(canary.components(separatedBy: "timeout-minutes: 15").count == 4)
        #expect(canary.contains("timeout-minutes: 2"))
        #expect(canary.components(separatedBy: "timeout-minutes: 5").count == 3)
        #expect(canary.contains(#"Selected Xcode path contains a newline"#))

        let cacheIndex = try #require(canary.range(of: "build/xcode-packages")?.lowerBound)
        let projectIndex = try #require(canary.range(of: "make project")?.lowerBound)
        #expect(cacheIndex < projectIndex)

        let ci = try source(Self.ciWorkflowPath)
        #expect(!ci.contains("sdk-next-canary"))
    }

    @Test("Canary exports all seven outcomes and guards warning extraction")
    func canaryOutputsAndWarningCheck() throws {
        let canary = try jobBlock(try source(Self.workflowPath), name: "canary")
        let expectedOutputs = [
            "xcode_version:",
            "package_tests:",
            "macos_build:",
            "ios_build:",
            "has_warnings:",
            "warning_count:",
            "missing_logs:"
        ]
        for key in expectedOutputs {
            #expect(canary.contains("      \(key)"))
        }

        #expect(canary.contains(#"[ "${#logs[@]}" -gt 0 ]"#))
        #expect(canary.contains(">build/xcode27-warnings.txt 2>&1"))
        #expect(canary.contains("if-no-files-found: ignore"))
        #expect(canary.contains("retention-days: 14"))
    }

    @Test("Reporter scopes issues: write, uses env inputs, and reports unhealthy runs")
    func reporterSafetyAndSemantics() throws {
        let workflow = try source(Self.workflowPath)
        let parts = workflow.components(separatedBy: "\n  report-canary:\n")
        let reporter = try #require(parts.dropFirst().first, "missing report-canary job")
        #expect(!parts[0].contains("issues: write"), "only report-canary may write issues")
        #expect(reporter.contains("needs: [canary]"))
        #expect(reporter.contains("if: always()"))
        #expect(reporter.contains("runs-on: ubuntu-26.04"))
        #expect(reporter.contains("timeout-minutes: 5"))
        #expect(reporter.contains("issues: write"))

        let runSection = try #require(reporter.components(separatedBy: "run: |").dropFirst().first)
        #expect(!runSection.contains("${{"), "do not interpolate expressions directly in shell")
        #expect(runSection.contains(#"gh issue list --repo "$GITHUB_REPOSITORY""#))
        #expect(runSection.contains(#"gh issue comment "$existing" --repo "$GITHUB_REPOSITORY""#))
        #expect(runSection.contains(#"gh issue create --repo "$GITHUB_REPOSITORY""#))
        #expect(runSection.contains(#"gh issue close "$existing" --repo "$GITHUB_REPOSITORY""#))
        #expect(runSection.contains(#"[ "$CANARY_RESULT" = "cancelled" ]"#))
        #expect(runSection.contains(#"[ "$PACKAGE_TESTS" != "failure" ]"#))
        #expect(runSection.contains(#"[ "$MACOS_BUILD" != "failure" ]"#))
        #expect(runSection.contains(#"[ "$IOS_BUILD" != "failure" ]"#))
        #expect(runSection.contains(#"[ "$CANARY_RESULT" = "success" ]"#))
        #expect(runSection.contains(#"[ "$PACKAGE_TESTS" = "success" ]"#))
        #expect(runSection.contains(#"[ "$MACOS_BUILD" = "success" ]"#))
        #expect(runSection.contains(#"[ "$IOS_BUILD" = "success" ]"#))
        #expect(runSection.contains(#"[ "$HAS_WARNINGS" = "false" ]"#))
        #expect(runSection.contains(#"[ "$MISSING_LOGS" = "0" ]"#))
        #expect(runSection.contains(#"[ "$REF_FULL" = "refs/heads/main" ]"#))
        #expect(runSection.contains(#"marker="<!-- xcode-27-canary -->""#))
        #expect(runSection.contains("--json number,title,body"))
        #expect(runSection.contains("select(.title == env.TITLE"))
        #expect(runSection.contains("contains(env.MARKER)"))
    }

    @Test("Xcode 27 selector script self-test passes under Bash 3.2")
    func selectorSelfTest() throws {
        let stderrPipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [
            LocalizationTests.repoRoot.appendingPathComponent(Self.selectorPath).path,
            "--self-test"
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe
        try process.run()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let stderr = String(data: stderrData, encoding: .utf8) ?? ""
        #expect(process.terminationStatus == 0, "\(stderr)")
    }
}
