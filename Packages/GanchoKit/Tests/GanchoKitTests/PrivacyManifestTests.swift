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

    /// Each entitlements file sits next to the manifest it ships with.
    @Test(
        "Manifests declare the required reasons their entitlements imply",
        arguments: [
            "GanchoMac/Gancho", "GanchoMac/Gancho-DirectDownload", "GanchoiOS/Gancho",
            "GanchoShare/GanchoShare", "GanchoWidgets/GanchoWidgets",
            "GanchoKeyboard/GanchoKeyboard"
        ])
    func requiredReasons(entitlements: String) throws {
        func plist(_ path: String) throws -> NSDictionary {
            let url = Self.repoRoot.appendingPathComponent("Apps/\(path)")
            return try NSDictionary(contentsOf: url, error: ())
        }
        let manifest = (entitlements as NSString).deletingLastPathComponent
        let types = try #require(
            plist("\(manifest)/PrivacyInfo.xcprivacy")["NSPrivacyAccessedAPITypes"]
                as? [[String: Any]])
        let declared = Dictionary(
            types.map {
                (
                    $0["NSPrivacyAccessedAPIType"] as? String ?? "",
                    $0["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? []
                )
            }, uniquingKeysWith: +)
        let groups = try plist("\(entitlements).entitlements")[
            "com.apple.security.application-groups"]
        #expect(
            declared == [
                "NSPrivacyAccessedAPICategoryUserDefaults":
                    groups == nil ? ["CA92.1"] : ["CA92.1", "1C8F.1"],
                "NSPrivacyAccessedAPICategoryFileTimestamp": ["C617.1"]
            ])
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
