import Foundation
import Testing

/// Compliance gate: every app/extension target ships a privacy manifest
/// that matches the threat model — no tracking, no collected data — and no
/// analytics SDK or module is linked.
@Suite("Privacy manifests — match the threat model")
struct PrivacyManifestTests {
    struct ManifestTarget: Sendable, CustomTestStringConvertible {
        let name: String
        let manifestPath: String
        let entitlementPaths: [String]

        var testDescription: String { name }
    }

    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    static let targets: [ManifestTarget] = [
        ManifestTarget(
            name: "GanchoMac",
            manifestPath: "Apps/GanchoMac/PrivacyInfo.xcprivacy",
            entitlementPaths: [
                "Apps/GanchoMac/Gancho.entitlements",
                "Apps/GanchoMac/Gancho-DirectDownload.entitlements"
            ]),
        ManifestTarget(
            name: "GanchoiOS",
            manifestPath: "Apps/GanchoiOS/PrivacyInfo.xcprivacy",
            entitlementPaths: ["Apps/GanchoiOS/Gancho.entitlements"]),
        ManifestTarget(
            name: "GanchoShare",
            manifestPath: "Apps/GanchoShare/PrivacyInfo.xcprivacy",
            entitlementPaths: ["Apps/GanchoShare/GanchoShare.entitlements"]),
        ManifestTarget(
            name: "GanchoWidgets",
            manifestPath: "Apps/GanchoWidgets/PrivacyInfo.xcprivacy",
            entitlementPaths: ["Apps/GanchoWidgets/GanchoWidgets.entitlements"]),
        ManifestTarget(
            name: "GanchoKeyboard",
            manifestPath: "Apps/GanchoKeyboard/PrivacyInfo.xcprivacy",
            entitlementPaths: ["Apps/GanchoKeyboard/GanchoKeyboard.entitlements"])
    ]

    static let manifests = targets.map(\.manifestPath)

    private static func loadPlist(at relativePath: String) throws -> [String: Any] {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent(relativePath))
        return try #require(
            try PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any],
            "\(relativePath)")
    }

    @Test("Manifests declare no tracking and no collected data", arguments: Self.manifests)
    func manifestHolds(path: String) throws {
        let plist = try Self.loadPlist(at: path)

        #expect(plist["NSPrivacyTracking"] as? Bool == false, "\(path)")
        #expect((plist["NSPrivacyTrackingDomains"] as? [Any])?.isEmpty == true, "\(path)")
        #expect((plist["NSPrivacyCollectedDataTypes"] as? [Any])?.isEmpty == true, "\(path)")
    }

    @Test(
        "Manifests declare required-reason API codes matching entitlements",
        arguments: Self.targets)
    func requiredReasonAPICodes(target: ManifestTarget) throws {
        let plist = try Self.loadPlist(at: target.manifestPath)
        let entries = try #require(
            plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]],
            "\(target.manifestPath)")

        var reasonsByType: [String: Set<String>] = [:]
        for entry in entries {
            let apiType = try #require(
                entry["NSPrivacyAccessedAPIType"] as? String,
                "\(target.manifestPath)")
            let reasons = try #require(
                entry["NSPrivacyAccessedAPITypeReasons"] as? [String],
                "\(target.manifestPath)")
            #expect(reasonsByType[apiType] == nil, "\(target.manifestPath): duplicate \(apiType)")
            reasonsByType[apiType] = Set(reasons)
        }
        #expect(reasonsByType.count == entries.count, "\(target.manifestPath)")

        let usesAppGroup = try target.entitlementPaths.contains { path in
            let entitlements = try Self.loadPlist(at: path)
            let groups = entitlements["com.apple.security.application-groups"] as? [String]
            return groups?.isEmpty == false
        }

        let expectedUserDefaults: Set<String> = usesAppGroup ? ["CA92.1", "1C8F.1"] : ["CA92.1"]
        #expect(
            reasonsByType["NSPrivacyAccessedAPICategoryUserDefaults"] == expectedUserDefaults,
            "\(target.name)")
        #expect(
            reasonsByType["NSPrivacyAccessedAPICategoryFileTimestamp"] == ["C617.1"],
            "\(target.name)")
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
