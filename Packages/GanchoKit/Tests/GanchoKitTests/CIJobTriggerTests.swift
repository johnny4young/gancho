import Foundation
import Testing

@Suite("CI job triggers")
struct CIJobTriggerTests {
    private static let events = ["push", "pull_request", "schedule", "workflow_dispatch"]

    private static func workflowSource() throws -> String {
        try String(
            contentsOf: LocalizationTests.repoRoot.appendingPathComponent(
                ".github/workflows/ci.yml"),
            encoding: .utf8)
    }

    @Test("The iOS simulator check holds a macOS runner only on manual dispatch")
    func iOSCheckSkipsPushesAndPullRequests() throws {
        let condition = try jobCondition("ios-ui")
        let runs = try Self.events.filter {
            try evaluate(
                condition, ["github.event_name": $0, "needs.changes.outputs.run_macos": "true"])
        }
        #expect(runs == ["workflow_dispatch"], "if: \(condition)")
    }

    @Test("The macOS package test job follows the change classifier routing output")
    func macOSPackageTestsFollowClassifier() throws {
        let condition = try jobCondition("test")
        #expect(try evaluate(condition, ["needs.changes.outputs.run_macos": "true"]))
        #expect(try !evaluate(condition, ["needs.changes.outputs.run_macos": "false"]))
    }

    @Test("The app compile job follows run_macos && swift after test and skips workflow_dispatch")
    func compileAppsFollowsMacOSRoutingAndSkipsDispatch() throws {
        let block = try jobBlock("compile-apps")
        #expect(block.contains("needs: [changes, test]"))
        let condition = try jobCondition("compile-apps")
        for event in Self.events {
            for runMacOS in ["true", "false"] {
                for swift in ["true", "false"] {
                    for testResult in ["success", "failure", "skipped", "cancelled"] {
                        let actual = try evaluate(
                            condition,
                            [
                                "github.event_name": event,
                                "needs.changes.outputs.run_macos": runMacOS,
                                "needs.changes.outputs.swift": swift,
                                "needs.test.result": testResult
                            ])
                        let expected =
                            event != "workflow_dispatch"
                            && runMacOS == "true"
                            && swift == "true"
                            && testResult == "success"
                        #expect(
                            actual == expected,
                            "event=\(event) run_macos=\(runMacOS) swift=\(swift) test=\(testResult)"
                        )
                    }
                }
            }
        }
    }

    @Test("PR Gate (Linux) aggregates all checks and fails on cancellation")
    func prGateAggregatesAndFailsOnCancellation() throws {
        let block = try jobBlock("pr-gate")
        #expect(block.contains("name: PR Gate (Linux)"))
        #expect(block.contains("needs: [changes, linux-checks, test, compile-apps]"))
        #expect(block.contains("if: always()"))
        #expect(!block.contains("!cancelled()"))
        #expect(
            block.contains(
                #"[ "$COMPILE_APPS_RESULT" != "success" ] && [ "$COMPILE_APPS_RESULT" != "skipped" ]"#
            ),
            "must use allowlist semantics so cancelled compile-apps fails the gate")
    }

    @Test("Main CI failure reporting runs only on push and scopes issues: write to the job")
    func mainFailureReportScopesPermissions() throws {
        let source = try Self.workflowSource()
        let parts = source.components(separatedBy: "\n  report-main-failure:\n")
        _ = try #require(parts.dropFirst().first, "no report-main-failure job")
        #expect(!parts[0].contains("issues: write"), "only report-main-failure may write issues")
        let job = try jobBlock("report-main-failure")
        #expect(job.contains("needs: [changes, linux-checks, test, compile-apps]"))
        #expect(job.contains("if: always() && github.event_name == 'push'"))
        #expect(job.contains("issues: write"))
        #expect(job.contains(#"TITLE: "CI failed on main""#))
        #expect(job.contains("select(.title == env.TITLE)"))
        #expect(job.contains("SWIFT_CHANGED: ${{ needs.changes.outputs.swift }}"))
        #expect(
            job.contains(#"[ "$TEST_RESULT" != "success" ] && [ "$TEST_RESULT" != "skipped" ]"#),
            "must use allowlist semantics so abandoned runs also open an issue")
        #expect(
            job.contains(
                #"[ "$COMPILE_APPS_RESULT" != "success" ] && [ "$COMPILE_APPS_RESULT" != "skipped" ]"#
            ),
            "must use allowlist semantics so cancelled compile-apps also opens an issue")
        #expect(
            job.contains(#"[ "$COMPILE_APPS_RESULT" = "success" ]"#)
                && job.contains(#"[ "$SWIFT_CHANGED" = "true" ]"#),
            "must not auto-close an app-compile failure when compile-apps was skipped")
    }

    @Test("SwiftPM and Xcode cache keys stay unified across workflows")
    func cacheKeysAreUnifiedAcrossWorkflows() throws {
        let workflows = [
            "ci.yml", "ui-test-focus.yml", "release.yml", "perf.yml", "ui-tests.yml",
            "signed-handoff.yml"
        ]
        for file in workflows {
            let content = try String(
                contentsOf: LocalizationTests.repoRoot.appendingPathComponent(
                    ".github/workflows/\(file)"),
                encoding: .utf8)
            #expect(
                !content.contains("spm-${{ runner.os }}-${{ runner.environment }}-"),
                "\(file) fragments SwiftPM cache keys by runner.environment")
            #expect(
                !content.contains("xcode-spm-${{ runner.os }}-${{ runner.environment }}-"),
                "\(file) fragments Xcode package cache keys by runner.environment")
        }
    }

    @Test("Tart spillover routing preserves fork isolation and skips remote SwiftPM cache")
    func tartSpilloverRoutingIsPreserved() throws {
        let forkSafeExpr =
            "runs-on: ${{ vars.USE_LOCAL_MACOS_RUNNER == 'true' && "
            + "(github.event_name != 'pull_request' || "
            + "github.event.pull_request.head.repo.full_name == github.repository) "
            + "&& 'tart-macos-26' || 'macos-26' }}"
        let dispatchOnlyExpr =
            "runs-on: ${{ vars.USE_LOCAL_MACOS_RUNNER == 'true' && 'tart-macos-26' || 'macos-26' }}"

        let testJob = try jobBlock("test")
        #expect(testJob.contains(forkSafeExpr))
        #expect(testJob.contains("if: runner.environment == 'github-hosted'"))
        let compileAppsJob = try jobBlock("compile-apps")
        #expect(compileAppsJob.contains(forkSafeExpr))
        #expect(compileAppsJob.contains("if: runner.environment == 'github-hosted'"))
        #expect(try jobBlock("build-apps").contains(forkSafeExpr))
        #expect(try jobBlock("ios-ui").contains(dispatchOnlyExpr))

        let focusWorkflow = try String(
            contentsOf: LocalizationTests.repoRoot.appendingPathComponent(
                ".github/workflows/ui-test-focus.yml"),
            encoding: .utf8)
        #expect(focusWorkflow.contains(forkSafeExpr))

        let uiTestsWorkflow = try String(
            contentsOf: LocalizationTests.repoRoot.appendingPathComponent(
                ".github/workflows/ui-tests.yml"),
            encoding: .utf8)
        #expect(uiTestsWorkflow.contains(dispatchOnlyExpr))
    }

    @Test("No workflow runs a job or step on an event it never receives")
    func eventConditionsMatchTriggers() throws {
        let directory = LocalizationTests.repoRoot.appendingPathComponent(".github/workflows")
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "yml" }
        try #require(!files.isEmpty)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let afterOn = try #require(source.components(separatedBy: "\non:\n").dropFirst().first)
            let triggers = afterOn.split(separator: "\n", omittingEmptySubsequences: false)
                .prefix { $0.hasPrefix(" ") || $0.hasPrefix("#") || $0.isEmpty }
            for match in source.matches(of: /event_name == '(\w+)'/) {
                #expect(
                    triggers.contains { $0.hasPrefix("  \(match.1):") },
                    "\(file.lastPathComponent) waits for \(match.1), which never triggers it")
            }
        }
    }

    private func jobBlock(_ job: String) throws -> String {
        let source = try Self.workflowSource()
        let block = try #require(source.components(separatedBy: "\n  \(job):\n").dropFirst().first)
        return block.split(separator: "\n", omittingEmptySubsequences: false)
            .prefix { $0.hasPrefix("    ") || $0.isEmpty }
            .joined(separator: "\n")
    }

    private func jobCondition(_ job: String) throws -> String {
        let lines = try jobBlock(job).split(separator: "\n")
        let line = try #require(lines.first { $0.hasPrefix("    if: ") })
        return String(line.dropFirst("    if: ".count))
    }

    /// Evaluates `a == 'x' && b != 'y' || …` over context paths; anything else fails the test.
    private func evaluate(_ condition: String, _ context: [String: String]) throws -> Bool {
        try condition.components(separatedBy: "||").contains { disjunct in
            try disjunct.components(separatedBy: "&&").allSatisfy { term in
                let negated = term.contains("!=")
                let sides = term.components(separatedBy: negated ? "!=" : "==")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                try #require(sides.count == 2, "Extend the evaluator for: \(term)")
                let value = try #require(context[sides[0]], "Unknown context: \(sides[0])")
                let literal = sides[1].trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                return (value == literal) != negated
            }
        }
    }
}
