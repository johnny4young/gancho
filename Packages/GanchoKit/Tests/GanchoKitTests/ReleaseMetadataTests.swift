import Foundation
import Testing

@Suite("Release metadata")
struct ReleaseMetadataTests {
    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // GanchoKitTests/
            .deletingLastPathComponent()  // Tests/
            .deletingLastPathComponent()  // GanchoKit/
            .deletingLastPathComponent()  // Packages/
            .deletingLastPathComponent()  // repo root
    }

    private static func text(_ components: String...) throws -> String {
        let url = components.reduce(repositoryRoot) { $0.appendingPathComponent($1) }
        return try String(contentsOf: url, encoding: .utf8)
    }

    private static func firstCapture(in text: String, pattern: String) throws -> String {
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let match = try #require(
            regex.firstMatch(in: text, range: range),
            "Missing pattern: \(pattern)")
        #expect(match.numberOfRanges > 1)
        let captureRange = try #require(Range(match.range(at: 1), in: text))
        return String(text[captureRange])
    }

    private static func matchCount(in text: String, pattern: String) throws -> Int {
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.numberOfMatches(in: text, range: range)
    }

    @Test("The benchmark target measures without suites racing each other")
    func benchRunsWithoutCrossSuiteParallelism() throws {
        // Swift Testing runs SUITES concurrently by default, and the harnesses'
        // `.serialized` traits only order the tests inside each one. Measured:
        // two `.serialized` suites sleeping 1 s each finish in 1.0 s together
        // and 2.0 s with this flag. Dropping it would not fail anything — the
        // budgets would simply start reporting each other's contention, which
        // is exactly the load sensitivity the harness exists to keep out.
        let makefile = try Self.text("Makefile")
        let bench = try #require(
            makefile.components(separatedBy: "\n\n").first { $0.hasPrefix("bench:") },
            "the bench target moved; this assertion needs to follow it")
        // Recipe lines only. The comment above the command explains the flag
        // and therefore contains the string too — asserting on the whole block
        // would pass with the flag deleted, which is how this assertion first
        // went in.
        let recipe =
            bench
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("#") && !$0.hasPrefix("bench:") }
            .joined(separator: " ")
        #expect(recipe.contains("--no-parallel"), "bench recipe: \(recipe)")
        #expect(recipe.contains("GANCHO_PERF=1"), "the harnesses are opt-in and stay that way")
    }

    @Test func projectChangelogAndFormulaVersionsStayInSync() throws {
        let project = try Self.text("project.yml")
        let changelog = try Self.text("CHANGELOG.md")
        let formula = try Self.text("scripts", "homebrew", "gancho.rb")
        let mcpServer = try Self.text(
            "Packages", "GanchoKit", "Sources", "GanchoMCP", "MCPServer.swift")

        let marketingVersion = try Self.firstCapture(
            in: project,
            pattern: #"(?m)^\s*MARKETING_VERSION:\s*"?([0-9]+\.[0-9]+\.[0-9]+)"?\s*$"#)
        let buildVersion = try Self.firstCapture(
            in: project,
            pattern: #"(?m)^\s*CURRENT_PROJECT_VERSION:\s*"?([0-9]+)"?\s*$"#)
        let changelogVersion = try Self.firstCapture(
            in: changelog,
            pattern: #"(?m)^## \[([0-9]+\.[0-9]+\.[0-9]+)\]"#)
        let formulaVersion = try Self.firstCapture(
            in: formula,
            pattern: #"(?m)^\s*version "([0-9]+\.[0-9]+\.[0-9]+)"\s*$"#)
        let mcpServerVersion = try Self.firstCapture(
            in: mcpServer,
            pattern:
                #"(?m)^\s*public static let defaultServerVersion = "([0-9]+\.[0-9]+\.[0-9]+)"\s*$"#)

        #expect(Int(buildVersion) ?? 0 >= 1)
        #expect(changelog.contains("## [Unreleased]"))
        #expect(changelogVersion == marketingVersion)
        #expect(formulaVersion == marketingVersion)
        #expect(mcpServerVersion == marketingVersion)
        #expect(formula.contains("archive/refs/tags/v#{version}.tar.gz"))

        for plistPath in [
            ["Apps", "GanchoMac", "Info.plist"],
            ["Apps", "GanchoiOS", "Info.plist"],
            ["Apps", "GanchoShare", "Info.plist"],
            ["Apps", "GanchoKeyboard", "Info.plist"],
            ["Apps", "GanchoWidgets", "Info.plist"]
        ] {
            let url = plistPath.reduce(Self.repositoryRoot) { $0.appendingPathComponent($1) }
            let plist = try String(contentsOf: url, encoding: .utf8)
            #expect(plist.contains("<string>$(MARKETING_VERSION)</string>"))
            #expect(plist.contains("<string>$(CURRENT_PROJECT_VERSION)</string>"))
        }
    }

    /// The floor is Apple Silicon on macOS 15: the build settings, the package
    /// manifest, the appcast guard, the CLI formula, and the floor document
    /// must all say so.
    @Test func deploymentFloorIsAppleSiliconOnMacOS15() throws {
        let project = try Self.text("project.yml")
        #expect(project.contains("macOS: \"15.0\""))
        #expect(project.contains("ARCHS[sdk=macosx*]: arm64"))
        #expect(!project.contains("macOS: \"26.0\""))
        #expect(!project.contains("\"15.4\""))
        let package = try Self.text("Packages", "GanchoKit", "Package.swift")
        #expect(package.contains(".macOS(.v15)"))
        #expect(package.contains(".iOS(.v26)"))
        let appcast = try Self.text("scripts", "generate-appcast.sh")
        #expect(appcast.contains("sparkle:hardwareRequirements"))
        #expect(appcast.contains("sparkle:minimumSystemVersion"))
        #expect(appcast.contains("minimum != '15.0'"))
        let formula = try Self.text("scripts", "homebrew", "gancho.rb")
        #expect(formula.contains("depends_on macos: :sequoia"))
        #expect(formula.contains("depends_on arch: :arm64"))
        let doc = try Self.text("docs", "DEPLOYMENT-FLOOR.md")
        #expect(doc.contains("`macOS 15.0 / iOS 26`"))
        #expect(doc.contains("The deployment target itself is the gate"))
        // Package gates never compile the app target; PR CI runs on macOS 26.
        #expect(!doc.contains("compile error in every regular build"))
        #expect(doc.contains("## Runtime evidence"))
        #expect(doc.contains("15.0, 15.1 and 15.4"))
        // v0.10.2 needs 15.4, so 15.0–15.3 have no installable release yet.
        for text in [try Self.text("README.md"), try Self.text("docs", "PRODUCT-TRUTH.md")] {
            #expect(!text.contains("macOS 15\nstay on v0.10.2"))
            #expect(!text.contains("or macOS 15 on v0.10.2"))
            #expect(text.contains("15.0–15.3"))
        }
        let site = try Self.text("site", "index.html")
        #expect(!site.contains("or macOS 15 stay on v0.10.2"))
        #expect(!site.contains("o macOS 15 se quedan en v0.10.2"))
    }

    @Test func releaseWorkflowBuildsTheProfileBackedSignedDMG() throws {
        let workflow = try Self.text(".github", "workflows", "release.yml")

        #expect(workflow.contains("tags: [\"v*\"]"))
        #expect(workflow.contains("make release-check"))
        #expect(workflow.contains("GITHUB_REF_NAME#v"))
        // The publish job fails closed around the signed, notarized,
        // profile-backed direct-download DMG, then publishes + bumps the cask.
        #expect(workflow.contains("make package-dmg"))
        #expect(workflow.contains("MACOS_PROVISIONING_PROFILE_BASE64"))
        #expect(workflow.contains("REQUIRE_PRODUCTION_RELEASE: \"1\""))
        #expect(workflow.contains("REQUIRE_SYNC_ENTITLEMENTS: \"1\""))
        #expect(!workflow.contains("GANCHO_LICENSE_SIGNING_KEY: ${{ secrets."))
        #expect(workflow.contains("softprops/action-gh-release"))
        #expect(workflow.contains("dist/Gancho-*.dmg"))
        #expect(workflow.contains("update-homebrew-tap.sh"))
    }

    @Test func directDownloadBuildCannotEmbedALicenseSigner() throws {
        let project = try Self.text("project.yml")
        let info = try Self.text("Apps", "GanchoMac", "Info.plist")
        let makefile = try Self.text("Makefile")
        let packaging = try Self.text("scripts", "package-macos-dmg.sh")

        for buildInput in [project, info, makefile] {
            #expect(!buildInput.contains("GANCHO_LICENSE_SIGNING_KEY"))
            #expect(!buildInput.contains("GanchoLicenseSigningKey"))
        }
        #expect(packaging.contains(#"[ -z "${GANCHO_LICENSE_SIGNING_KEY:-}" ]"#))

        let generator = Self.repositoryRoot
            .appendingPathComponent("scripts/generate-license-keypair.swift")
        #expect(!FileManager.default.fileExists(atPath: generator.path))
    }

    @Test func releaseWorkflowRequiresOutcomeLedNotesForTheTag() throws {
        let project = try Self.text("project.yml")
        let workflow = try Self.text(".github", "workflows", "release.yml")
        let marketingVersion = try Self.firstCapture(
            in: project,
            pattern: #"(?m)^\s*MARKETING_VERSION:\s*"?([0-9]+\.[0-9]+\.[0-9]+)"?\s*$"#)
        let notes = try Self.text("docs", "releases", "v\(marketingVersion).md")

        #expect(workflow.contains("notes=\"docs/releases/${GITHUB_REF_NAME}.md\""))
        #expect(workflow.contains("body_path: docs/releases/${{ github.ref_name }}.md"))
        #expect(workflow.contains("fail_on_unmatched_files: true"))
        #expect(!workflow.contains("generate_release_notes: true"))
        #expect(notes.hasPrefix("# Gancho v\(marketingVersion)"))
        #expect(notes.contains("## Highlights"))
        #expect(notes.contains("## Install or update"))
        #expect(notes.contains("## Availability"))
        #expect(notes.contains("## Release verification"))
    }

    @Test func releaseWorkflowPublishesTheSignedAppcast() throws {
        let workflow = try Self.text(".github", "workflows", "release.yml")

        // The appcast (the SUFeedURL the installed base polls) is signed over the
        // exact released DMG and deployed to GitHub Pages + a redirect stub to
        // the canonical Cloudflare domain — all on the release tag.
        #expect(workflow.contains("make appcast"))
        #expect(workflow.contains("SPARKLE_EDDSA_PRIVATE_KEY"))
        #expect(workflow.contains("actions/deploy-pages"))
        #expect(workflow.contains("scripts/stage-appcast-pages.sh site/appcast.xml _site"))
        #expect(workflow.contains("path: _site"))
        #expect(try Self.text("scripts", "stage-appcast-pages.sh").contains("https://gancho.app/"))
    }

    @Test func appcastRedeployShipsTheLatestPublishedFeed() throws {
        let workflow = try Self.text(".github", "workflows", "appcast-redeploy.yml")

        // It redeploys the published, signed appcast; an older tag would roll the feed back.
        #expect(workflow.contains("gh release download \"${TAG}\" --pattern appcast.xml"))
        #expect(workflow.contains("is not the latest release"))
        #expect(workflow.contains("scripts/stage-appcast-pages.sh release-asset/appcast.xml _site"))
        #expect(workflow.contains("actions/deploy-pages"))
        #expect(!workflow.contains("make appcast"))
    }

    @Test func pagesWorkflowDeploysTheLandingToCloudflare() throws {
        let workflow = try Self.text(".github", "workflows", "pages.yml")
        let index = try Self.text("site", "index.html")

        // The Website workflow deploys ONLY the marketing landing to Cloudflare
        // Pages; the appcast is published by the Release workflow (above).
        #expect(workflow.contains("wrangler@4 pages deploy"))
        #expect(workflow.contains("--project-name=gancho-web"))
        #expect(index.contains("private by design"))
        #expect(index.contains("CHANGELOG.md"))
    }

    @Test func publishedCaskMatchesReleaseMetadata() throws {
        let readme = try Self.text("README.md")
        let version = try Self.firstCapture(
            in: readme, pattern: #"\*\*Status: public v([0-9]+\.[0-9]+\.[0-9]+);"#)
        let notes = try Self.text("docs", "releases", "v\(version).md")
        let checksum = try Self.firstCapture(in: notes, pattern: #"SHA-256: `([a-f0-9]{64})`"#)
        let source = try Self.firstCapture(
            in: try Self.text("project.yml"),
            pattern: #"MARKETING_VERSION: "([0-9.]+)""#)
        let sourceNotes = try Self.text("docs", "releases", "v\(source).md")
        let floor = try Self.firstCapture(
            in: sourceNotes, pattern: #"Gancho requires macOS ([0-9.]+) or later"#)
        let cask = try Self.text("packaging", "Casks", "gancho.rb")
        #expect(cask.contains("version \"\(version)\""))
        #expect(cask.contains("sha256 \"\(checksum)\""))
        // A tag regenerates the tap cask from this template, changing only version
        // and checksum, so its requirements must already describe the source version.
        if floor == "15" || floor.hasPrefix("15.") {
            #expect(cask.contains("depends_on macos: :sequoia"))
            #expect(cask.contains("depends_on arch: :arm64"))
            if floor != "15" && floor != "15.0" {
                #expect(cask.contains("Gancho requires macOS \(floor) or later."))
            }
        } else {
            #expect(cask.contains("depends_on macos: :tahoe"))
            #expect(cask.contains("depends_on arch: :arm64"))
            #expect(!cask.contains("macOS 15"))
        }
        let feed = try Self.text("site", "appcast.xml")
        #expect(
            feed.contains("<sparkle:shortVersionString>\(version)</sparkle:shortVersionString>"))
    }

    @Test func publicProductTruthMatchesSourceContracts() throws {
        let project = try Self.text("project.yml")
        let package = try Self.text("Packages", "GanchoKit", "Package.swift")
        let readme = try Self.text("README.md")
        let site = try Self.text("site", "index.html")
        let security = try Self.text("docs", "SECURITY-MODEL.md")
        let truth = try Self.text("docs", "PRODUCT-TRUTH.md")

        let marketingVersion = try Self.firstCapture(
            in: project,
            pattern: #"(?m)^\s*MARKETING_VERSION:\s*"?([0-9]+\.[0-9]+\.[0-9]+)"?\s*$"#)

        #expect(project.contains("macOS: \"15.0\""))
        #expect(project.contains("iOS: \"26.0\""))
        let publishedVersion = try Self.firstCapture(
            in: readme, pattern: #"\*\*Status: public v([0-9]+\.[0-9]+\.[0-9]+);"#)
        let publishedNotes = try Self.text("docs", "releases", "v\(publishedVersion).md")
        let publishedFloor = try Self.firstCapture(
            in: publishedNotes, pattern: #"Gancho requires macOS ([0-9.]+) or later"#)
        let escapedFloor = NSRegularExpression.escapedPattern(for: publishedFloor)
        let platform = "macOS \(escapedFloor)\\+ · iOS/iPadOS: "
        #expect(try Self.matchCount(in: site, pattern: platform + "aún no disponible") == 1)
        #expect(try Self.matchCount(in: site, pattern: platform + "not yet available") == 1)
        #expect(readme.contains("**Source version: v\(marketingVersion)"))
        #expect(truth.contains("GitHub release `v\(publishedVersion)`"))
        if publishedVersion != marketingVersion {
            let candidate = try Self.text("docs", "releases", "v\(marketingVersion).md")
            #expect(readme.contains("(unreleased)"))
            #expect(candidate.contains("## Release verification"))
            #expect(site.contains("In preparation · v\(marketingVersion)"))
            #expect(!readme.contains("published v\(marketingVersion) DMG"))
        } else {
            #expect(!readme.contains("(unreleased)"))
            #expect(site.contains("Available now · v\(publishedVersion)"))
            #expect(site.contains("Disponible · v\(publishedVersion)"))
        }
        #expect(try Self.matchCount(in: package, pattern: #"(?m)^\s*\.library\(name:"#) == 7)
        #expect(try Self.matchCount(in: package, pattern: #"(?m)^\s*\.executable\(name:"#) == 1)
        #expect(readme.contains("seven library products + a CLI"))
        #expect(readme.contains("No analytics SDK and no usage events"))
        #expect(security.contains("Gancho links no analytics SDK"))
        #expect(site.contains("releases/latest"))
        #expect(truth.contains("v\(marketingVersion)"))
        #expect(site.contains("v\(marketingVersion)"))
    }

    private static func upstreamPinLines() throws -> [String] {
        try String(
            contentsOf: repositoryRoot.appendingPathComponent("scripts/upstream-pins.env"),
            encoding: .utf8
        )
        .split(separator: "\n")
        .map(String.init)
        .filter { !$0.hasPrefix("#") && $0.contains("=") }
    }

    /// Runs the canary offline: `latest` replaces the releases API and `pins`, when
    /// given, replaces scripts/upstream-pins.env.
    private static func runCanary(
        latest: [String], pins: [String]? = nil
    ) throws -> (status: Int32, output: String) {
        func fixture(_ lines: [String]) throws -> URL {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("canary-\(UUID().uuidString).env")
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return url
        }
        let latestURL = try fixture(latest)
        let pinsURL = try pins.map(fixture)
        defer {
            try? FileManager.default.removeItem(at: latestURL)
            if let pinsURL { try? FileManager.default.removeItem(at: pinsURL) }
        }
        let process = Process()
        process.executableURL = repositoryRoot.appendingPathComponent(
            "scripts/check-upstream-deps.sh")
        process.arguments =
            ["--latest", latestURL.path] + (pinsURL.map { ["--pins", $0.path] } ?? [])
        process.currentDirectoryURL = repositoryRoot
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (process.terminationStatus, String(bytes: data, encoding: .utf8) ?? "")
    }

    /// The upstream canary must (a) pass when the latest releases match the
    /// pins and (b) DETECT a deliberately advanced upstream with its own exit
    /// code — both proven offline via fixture files built from the real pins,
    /// no source edits.
    @Test func upstreamCanaryDetectsAdvancedUpstreams() throws {
        let pinLines = try Self.upstreamPinLines()
        #expect(pinLines.count == 5, "the canary tracks exactly five upstreams")

        let current = try Self.runCanary(latest: pinLines)
        #expect(current.status == 0, Comment(rawValue: current.output))

        let advanced = pinLines.map {
            $0.hasPrefix("GRDB=") ? "GRDB=99.0.0" : $0
        }
        let stale = try Self.runCanary(latest: advanced)
        #expect(stale.status == 3, "an advanced upstream must report with its own exit code")
        #expect(stale.output.contains("UPSTREAM ADVANCED: GRDB"), Comment(rawValue: stale.output))

        let advancedShortcuts = pinLines.map {
            $0.hasPrefix("KEYBOARDSHORTCUTS=") ? "KEYBOARDSHORTCUTS=99.0.0" : $0
        }
        let staleShortcuts = try Self.runCanary(latest: advancedShortcuts)
        #expect(
            staleShortcuts.status == 3,
            "a held shortcut dependency must still report newer releases")
        #expect(
            staleShortcuts.output.contains("UPSTREAM ADVANCED: KEYBOARDSHORTCUTS"),
            Comment(rawValue: staleShortcuts.output))

        // A pin AHEAD of the latest release (pre-release, fork tag, rollback)
        // is deliberate state, not drift — reported, never a failure.
        let behind = pinLines.map {
            $0.hasPrefix("GRDB=") ? "GRDB=1.0.0" : $0
        }
        let pinnedAhead = try Self.runCanary(latest: behind)
        #expect(pinnedAhead.status == 0, Comment(rawValue: pinnedAhead.output))
        #expect(
            pinnedAhead.output.contains("pinned ahead"), Comment(rawValue: pinnedAhead.output))
    }

    /// The weekly run reports an advanced upstream and stays green; a pin that
    /// disagrees with what the repo builds is a defect here and must stay red.
    @Test func upstreamCanaryWorkflowReportsOnlyAnAdvancedUpstream() throws {
        let pinLines = try Self.upstreamPinLines()
        let advanced = try Self.runCanary(
            latest: pinLines.map { $0.hasPrefix("GRDB=") ? "GRDB=99.0.0" : $0 })
        let brokenPins = pinLines.map { $0.hasPrefix("SPARKLE=") ? "SPARKLE=0.0.1" : $0 }
        let broken = try Self.runCanary(latest: brokenPins, pins: brokenPins)
        #expect(broken.status == 1, Comment(rawValue: broken.output))
        #expect(broken.output.contains("pin drift: SPARKLE"), Comment(rawValue: broken.output))
        #expect(advanced.status != broken.status)

        let workflow = try Self.text(".github/workflows/upstream-canary.yml")
        #expect(workflow.contains("if [ \"$status\" -eq \(advanced.status) ]; then"))
        #expect(workflow.contains("if: steps.canary.outputs.status == '\(advanced.status)'"))
        #expect(!workflow.contains("if: failure()"), "a broken pin must not open a drift issue")
    }

    /// Dependabot may never touch the encrypted-store fork: the automation's
    /// scope is part of the security model, so its exclusions are pinned here.
    @Test func dependabotExcludesTheEncryptedStoreFork() throws {
        let config = try String(
            contentsOf: Self.repositoryRoot.appendingPathComponent(".github/dependabot.yml"),
            encoding: .utf8)
        #expect(config.contains("- dependency-name: \"GRDB.swift\""))
        #expect(config.contains("- dependency-name: \"SQLCipher.swift\""))
        #expect(
            !FileManager.default.fileExists(
                atPath: Self.repositoryRoot
                    .appendingPathComponent(".github/workflows/auto-merge.yml").path),
            "no auto-merge workflow may exist")
    }

    @Test func productTruthGatePassesAgainstTrackedFiles() throws {
        let process = Process()
        process.executableURL = Self.repositoryRoot
            .appendingPathComponent("scripts/check-product-truth.sh")
        process.currentDirectoryURL = Self.repositoryRoot
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output

        try process.run()
        process.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let message = String(bytes: data, encoding: .utf8) ?? "Product truth gate failed"
        #expect(process.terminationStatus == 0, Comment(rawValue: message))
    }

    @Test func buildWarningClassifierRejectsSeededWarnings() throws {
        let process = Process()
        process.executableURL = Self.repositoryRoot
            .appendingPathComponent("scripts/check-build-warnings.sh")
        process.arguments = ["--self-test"]
        process.currentDirectoryURL = Self.repositoryRoot
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output

        try process.run()
        process.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let message = String(bytes: data, encoding: .utf8) ?? "Warning classifier self-test failed"
        #expect(process.terminationStatus == 0, Comment(rawValue: message))
    }

    @Test func storeKitProductMatchesCurrentPriceAndShippedSync() throws {
        let storeKit = try Self.text("Apps", "GanchoMac", "Gancho.storekit")

        #expect(storeKit.contains(#""displayPrice": "19.99""#))
        #expect(!storeKit.localizedCaseInsensitiveContains("coming soon"))
        #expect(storeKit.contains("encrypted iCloud sync"))
    }
}
