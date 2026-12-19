import Foundation
import Testing

/// The native shortcut fixtures compile a few app files on their own, linked only
/// against KeyboardShortcuts and the system frameworks. CI never builds them, so an
/// unguarded app-module import there breaks `make test-shortcuts-*` unnoticed.
@Suite("Native shortcut fixture sources stay self-contained")
struct NativeShortcutFixtureGuardTests {
    static let fixtureModules: Set = [
        "AppKit", "Carbon", "Combine", "Foundation", "KeyboardShortcuts", "SwiftUI", "os"
    ]

    @Test func fixtureSourcesImportOnlyWhatTheFixtureLinks() throws {
        let root = LocalizationTests.repoRoot
        let prepare = try String(
            contentsOf: root.appendingPathComponent("Tests/KeyboardShortcutsAcceptance/prepare.py"),
            encoding: .utf8)
        let sources = Set(
            prepare.matches(of: #/repo / "([^"]+\.swift)"/#).map { String($0.output.1) })
        #expect(!sources.isEmpty, "prepare.py no longer lists the app sources it compiles")

        var offenders: [String] = []
        for path in sources.sorted() {
            let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            for module in Self.unconditionalImports(in: text)
            where !Self.fixtureModules.contains(module) {
                offenders.append("\(path): import \(module)")
            }
        }
        #expect(offenders.isEmpty, "guard with #if canImport or pass the value in: \(offenders)")
    }

    /// Imports outside any `#if` block, which the fixture cannot skip.
    static func unconditionalImports(in source: String) -> [String] {
        var depth = 0
        var modules: [String] = []
        for raw in source.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#if") {
                depth += 1
            } else if line.hasPrefix("#endif") {
                depth -= 1
            } else if depth == 0,
                let match = line.firstMatch(of: #/^(?:@\w+ )*import (?:\w+ )?(\w+)/#)
            {
                modules.append(String(match.output.1))
            }
        }
        return modules
    }
}
