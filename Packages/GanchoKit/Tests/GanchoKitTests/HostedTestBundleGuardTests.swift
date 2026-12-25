import Foundation
import Testing

/// A test bundle hosted in an app binds the app's copy of each package module.
/// Linking the same products into the bundle makes Xcode rebuild them as
/// dynamic frameworks for every test build; the binary SQLCipher framework
/// then sits on two search paths and the explicit module build breaks.
@Suite("Hosted test bundles reuse their host's packages")
struct HostedTestBundleGuardTests {
    private static var projectSpec: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // GanchoKitTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // GanchoKit
            .deletingLastPathComponent()  // Packages
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent("project.yml")
    }

    /// Each target's lines from `project.yml`, comments dropped.
    private static func targetBlocks() throws -> [String: [String]] {
        let lines = try String(contentsOf: projectSpec, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        var blocks: [String: [String]] = [:]
        var inTargets = false
        var current: String?
        for line in lines {
            if !line.hasPrefix(" ") && !line.isEmpty {
                inTargets = line == "targets:"
                current = nil
                continue
            }
            guard inTargets else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if line.hasPrefix("  ") && !line.hasPrefix("   ") && trimmed.hasSuffix(":") {
                current = String(trimmed.dropLast())
                blocks[current ?? ""] = []
            } else if let current {
                blocks[current, default: []].append(trimmed)
            }
        }
        return blocks
    }

    private static func hostName(in block: [String]) -> String? {
        let prefix = "TEST_HOST: $(BUILT_PRODUCTS_DIR)/"
        guard let line = block.first(where: { $0.hasPrefix(prefix) }),
            let end = line.range(of: ".app/")
        else { return nil }
        return String(line[line.index(line.startIndex, offsetBy: prefix.count)..<end.lowerBound])
    }

    private static func linksPackages(_ block: [String]) -> Bool {
        block.contains { $0.hasPrefix("- package:") }
    }

    @Test("A bundle hosted in an app that links packages declares none itself")
    func hostedBundlesDeclareNoPackageProducts() throws {
        let targets = try Self.targetBlocks()
        var checked = 0
        for (name, block) in targets {
            guard let host = Self.hostName(in: block) else { continue }
            let hostBlock = try #require(targets[host], "\(name) names an unknown host \(host)")
            guard Self.linksPackages(hostBlock) else { continue }
            checked += 1
            #expect(
                !Self.linksPackages(block),
                "\(name) must bind package modules from \(host) instead of linking them again")
        }
        #expect(checked > 0, "no hosted bundle was checked: the project.yml parser drifted")
    }
}
