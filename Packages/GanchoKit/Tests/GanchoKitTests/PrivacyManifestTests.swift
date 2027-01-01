import Foundation
import Testing

/// Compliance gate: every app/extension target ships a privacy manifest
/// that matches the threat model — no tracking, no collected data — and no
/// analytics SDK or module is linked.
@Suite("Privacy manifests — match the threat model")
struct PrivacyManifestTests {
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    static let manifests = [
        "GanchoMac", "GanchoiOS", "GanchoShare", "GanchoWidgets", "GanchoKeyboard"
    ]
    .map { "Apps/\($0)/PrivacyInfo.xcprivacy" }

    @Test("Manifests declare no tracking and no collected data", arguments: Self.manifests)
    func manifestHolds(path: String) throws {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent(path))
        let plist = try #require(
            try PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any])

        #expect(plist["NSPrivacyTracking"] as? Bool == false, "\(path)")
        #expect((plist["NSPrivacyTrackingDomains"] as? [Any])?.isEmpty == true, "\(path)")
        #expect((plist["NSPrivacyCollectedDataTypes"] as? [Any])?.isEmpty == true, "\(path)")
    }

    @Test(
        "No analytics SDK or module is declared or resolved",
        arguments: [
            "project.yml", "Packages/GanchoKit/Package.swift",
            "Packages/GanchoKit/Package.resolved", "Dependencies/Package.resolved",
            "Tests/DesignSnapshots/Package.swift", "Tests/DesignSnapshots/Package.resolved"
        ])
    func noAnalyticsDependency(path: String) throws {
        let source = try String(
            contentsOf: Self.repoRoot.appendingPathComponent(path), encoding: .utf8)
        let match = source.firstMatch(
            of: /telemetry|analytics|mixpanel|amplitude|firebase|posthog|aptabase|sentry/
                .ignoresCase())
        #expect(match == nil, "\(path): \(match.map { String($0.output) } ?? "")")
    }
}
