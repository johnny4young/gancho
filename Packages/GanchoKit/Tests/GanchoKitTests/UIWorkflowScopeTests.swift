import Foundation
import Testing

@Suite("Hosted UI scope routing")
struct UIWorkflowScopeTests {
    @Test("The macOS job's allocation fits repeated suites and full platform gates stay")
    func stressAllocation() throws {
        let source = try workflow()
        #expect(source.contains("timeout-minutes: 90"))
        let macOSGate =
            "if: ${{ inputs.scope != 'ios-interaction-stress'"
            + " && inputs.scope != 'ios-full' && inputs.scope != 'ipad-full' }}"
        let iPadGate =
            "if: ${{ (inputs.scope || 'full') == 'full'"
            + " || inputs.scope == 'ios-full' || inputs.scope == 'ipad-full' }}"
        #expect(source.contains(macOSGate))
        #expect(
            source.contains(
                "if: ${{ inputs.scope != 'interaction-stress' && inputs.scope != 'ipad-full' }}"
            ))
        #expect(source.contains(iPadGate))
        #expect(source.contains("GANCHO_WARM_UP_TEST: GanchoiOSUITests/IOSOnboardingUITests"))
        #expect(source.contains("scripts/ipad-ui-suites.txt"))
        #expect(source.contains("case \"$GANCHO_IOS_UI_SCOPE\" in"))
        #expect(source.contains("-only-testing:GanchoiOSUITests/OutboundPrivacyUITests"))
        let scopedCoverage = source.components(
            separatedBy: #"echo "Coverage scope: $UI_EVIDENCE_LABEL""#)
        #expect(scopedCoverage.count == 4, "each coverage summary must name its scope")
        let macOSLabel =
            "UI_EVIDENCE_LABEL: ${{ inputs.scope == 'feature-stress' && 'macOS feature stress (10x)'"
        let iOSLabel =
            "UI_EVIDENCE_LABEL: ${{ inputs.scope == 'feature-stress' && 'iOS feature stress (10x)'"
        for label in [macOSLabel, iOSLabel] {
            #expect(
                source.components(separatedBy: label).count == 3,
                "evidence and coverage must share every stress label")
        }
    }

    @Test("A failed or timed-out weekly run opens one issue; dispatched runs never do")
    func scheduledFailureOpensAnIssue() throws {
        let parts = try workflow().components(separatedBy: "\n  report-scheduled-failure:\n")
        let afterFailure = try #require(parts.dropFirst().first, "no report job")
        let job = afterFailure.components(separatedBy: "\n  report-scheduled-flakes:\n")[0]
        #expect(job.contains("needs: [macos-ui, ios-ui, ipad-ui]"))
        #expect(job.contains("always() && github.event_name == 'schedule'"))
        for platform in ["macos-ui", "ios-ui", "ipad-ui"] {
            #expect(
                job.contains(
                    #"contains(fromJSON('["failure","cancelled"]'), needs.\#(platform).result)"#))
        }
        #expect(job.contains("issues: write"))
        #expect(!parts[0].contains("issues: write"), "only the report jobs may write issues")
        // A real failure (including timeout or mid-run cancellation) is reported
        // in the attempt it happens, even when another job waits on a rerun.
        let realFailureFilter =
            #"select(.conclusion == "failure" or .conclusion == "timed_out""#
            + #" or (.conclusion == "cancelled" and (.runner_id // 0) != 0))"#
        #expect(job.contains(realFailureFilter))
        #expect(job.contains(#"[ "$real_failures" -eq 0 ]"#))
    }

    @Test("A weekly test that passes only on retry opens its own issue")
    func scheduledFlakesOpenAnIssue() throws {
        let source = try workflow()
        let parts = source.components(separatedBy: "\n  report-scheduled-flakes:\n")
        let job = try #require(parts.dropFirst().first, "no flaky report job")
        #expect(job.contains("needs: [macos-ui, ios-ui, ipad-ui]"))
        #expect(job.contains("always() && github.event_name == 'schedule'"))
        for platform in ["macos-ui", "ios-ui", "ipad-ui"] {
            #expect(job.contains("needs.\(platform).outputs.flaky > 0"))
            #expect(job.contains("needs.\(platform).outputs.flaky_tests"))
        }
        #expect(job.contains("issues: write"))
        // All three platform jobs export the collector's flaky count and names.
        #expect(
            source.components(separatedBy: "flaky: ${{ steps.evidence.outputs.flaky }}").count
                == 4)
        #expect(source.components(separatedBy: "        id: evidence\n").count == 4)
    }

    @Test("The capacity re-run starts only the jobs that never got a runner")
    func capacityRerunIsScoped() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let rerun = try String(
            contentsOf: root.appendingPathComponent(".github/workflows/ui-tests-rerun.yml"),
            encoding: .utf8)
        #expect(rerun.contains(#"actions/jobs/$job_id/rerun"#))
        #expect(rerun.contains(#"elif [ "$real_failures" -eq 0 ]; then"#))
        #expect(rerun.contains("github.event.workflow_run.event == 'schedule'"))
        #expect(!rerun.contains("actions/checkout"), "the re-run never checks out code")
    }

    private func workflow() throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(
            contentsOf: root.appendingPathComponent(".github/workflows/ui-tests.yml"),
            encoding: .utf8)
    }

    @Test("The shared iPad suite list names real UI test classes and stays non-empty")
    func ipadSuiteListMatchesUITestFiles() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let content = try String(
            contentsOf: root.appendingPathComponent("scripts/ipad-ui-suites.txt"),
            encoding: .utf8)
        #expect(!content.contains("\r"), "suite list must use LF line endings")
        let rawLines = content.split(separator: "\n", omittingEmptySubsequences: false).map(
            String.init)
        var suites: [String] = []
        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            #expect(
                line == trimmed,
                "suite list lines must not have leading or trailing spaces: \(line.debugDescription)"
            )
            if !trimmed.isEmpty && !trimmed.hasPrefix("#") {
                suites.append(trimmed)
            }
        }
        #expect(!suites.isEmpty)
        #expect(suites.contains("GanchoiOSUITests/IPadSplitUITests"))
        let testsDir = root.appendingPathComponent("Tests/GanchoiOSUITests")
        for suite in suites {
            let parts = suite.split(separator: "/")
            guard parts.count == 2, parts[0] == "GanchoiOSUITests" else {
                Issue.record("unexpected entry: \(suite)")
                continue
            }
            let file = testsDir.appendingPathComponent("\(parts[1]).swift")
            #expect(
                FileManager.default.fileExists(atPath: file.path),
                "missing test file for \(suite)")
        }
    }

    @Test(
        arguments: [
            "full", "ios-full", "ipad-full", "interaction-stress", "ios-interaction-stress",
            "feature-stress", "",
            "full; touch INJECTED", "-skip-testing:GanchoUITests"
        ], ["macos", "ios"])
    func routesOnlyKnownScopes(scope: String, platform: String) throws {
        let source = try workflow()
        let variable = platform == "macos" ? "GANCHO_UI_SCOPE" : "GANCHO_IOS_UI_SCOPE"
        let start = try #require(source.range(of: "          case \"$\(variable)\" in"))
        let end = try #require(
            source.range(of: "          esac", range: start.upperBound..<source.endIndex))
        let routing = String(source[start.lowerBound..<end.upperBound])
        #expect(source.contains(#""${test_arguments[@]}""#))

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-ui-scope-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        // Execute only the closed scope switch, never xcodebuild or GUI automation.
        process.arguments = ["-c", routing + #"; printf '%s\0' "${test_arguments[@]}""#]
        process.environment = [variable: scope, "PATH": "/usr/bin:/bin"]
        process.currentDirectoryURL = directory
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let arguments = try #require(String(bytes: data, encoding: .utf8)).split(separator: "\0")
            .map(
                String.init)
        assertRoute(
            arguments: arguments, exitStatus: process.terminationStatus,
            platform: platform, scope: scope)
        #expect(
            !FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("INJECTED").path))
    }
    private static let retryOnce = ["-retry-tests-on-failure", "-test-iterations", "2"]

    private func assertRoute(
        arguments: [String], exitStatus: Int32, platform: String, scope: String
    ) {
        switch (platform, scope) {
        case (_, "full"):
            // Full platform gates retry a failed test once; stress scopes never do.
            #expect(exitStatus == 0)
            let target = platform == "macos" ? "GanchoUITests" : "GanchoiOSUITests"
            #expect(arguments == Self.retryOnce + ["-only-testing:\(target)"])
        case ("ios", "ios-full"):
            #expect(exitStatus == 0)
            #expect(arguments == Self.retryOnce + ["-only-testing:GanchoiOSUITests"])
        case ("macos", "interaction-stress"):
            let suites = [
                "PasteBackUITests", "ReuseSuggestionUITests", "ClipLargePreviewUITests",
                "ClipTitleEditingUITests", "PanelBoardUITests", "PanelKeyboardScrollUITests",
                "PanelReproUITests", "SourceAppFilterUITests", "VisualLibraryUITests"
            ]
            #expect(exitStatus == 0)
            #expect(
                arguments == ["-test-iterations", "10"]
                    + suites.map { "-only-testing:GanchoUITests/\($0)" })
        case ("macos", "feature-stress"):
            #expect(exitStatus == 0)
            #expect(
                arguments == [
                    "-test-iterations", "10",
                    "-only-testing:GanchoUITests/LibrarySnippetDraftUITests",
                    "-only-testing:GanchoUITests/VisualLibraryUITests",
                    "-only-testing:GanchoUITests/ReuseSuggestionUITests",
                    "-only-testing:GanchoUITests/TranslationCapabilityUITests",
                    "-only-testing:GanchoUITests/SelectedContextUITests",
                    "-only-testing:GanchoUITests/TextRecipeUITests"
                ])
        case ("ios", "feature-stress"):
            #expect(exitStatus == 0)
            #expect(
                arguments == [
                    "-test-iterations", "10",
                    "-only-testing:GanchoiOSUITests/TranslationCapabilityUITests",
                    "-only-testing:GanchoiOSUITests/ClipTitleEditingUITests"
                ])
        case ("ios", "ios-interaction-stress"):
            #expect(exitStatus == 0)
            #expect(
                arguments == [
                    "-test-iterations", "10",
                    "-only-testing:GanchoiOSUITests/OutboundPrivacyUITests"
                ])
        default:
            #expect(exitStatus == 2)
            #expect(arguments == ["::error::Unsupported UI test scope\n"])
        }
    }

}
