import Foundation
import Testing

/// The ⌘/ card and `docs/SHORTCUTS.md` are written by hand, so a key bound in the
/// panel, or a new global shortcut, must be added to both.
@Suite("Shortcut lists match the bindings")
struct ShortcutListGuardTests {
    /// Keys the card leaves out: ⌘T repeats ⌘K.
    private static let aliases: Set<String> = ["⌘T"]

    @Test func panelBindingsAreListed() throws {
        let panel = try Self.source("Apps/GanchoMac/PanelView.swift")
        let binding =
            /keyboardShortcut\("(?<key>.)", modifiers: (?<modifiers>\.command|\[[^\]]+\])\)/
        let bound = Set(
            panel.matches(of: binding).map { match in
                [("option", "⌥"), ("shift", "⇧"), ("command", "⌘")]
                    .filter { match.modifiers.contains($0.0) }.map(\.1).joined()
                    + match.key.uppercased()
            })
        #expect(bound.count > 10, "the panel's bindings moved: update this scan")

        let card = try Self.source("Apps/GanchoMac/PanelShortcutsOverlay.swift")
            .replacing("\", \"", with: "")
            .replacing("\"⌘[]\"", with: "\"⌘[\" \"⌘]\"")
        let missing = bound.subtracting(Self.aliases).filter { !card.contains("\"\($0)\"") }
        #expect(missing.isEmpty, "not on the ⌘/ card: \(missing.sorted())")

        let document = try Self.source("docs/SHORTCUTS.md")
        let undocumented = bound.filter { !document.contains("`\($0)`") }
        #expect(undocumented.isEmpty, "not in docs/SHORTCUTS.md: \(undocumented.sorted())")
    }

    @Test func globalShortcutsAreListed() throws {
        let names = try Self.source("Apps/GanchoMac/GlobalShortcuts.swift")
            .matches(of: /static let (?<name>\w+) = Self\(/).map { String($0.name) }
        #expect(!names.isEmpty)
        let card = try Self.source("Apps/GanchoMac/PanelShortcutsOverlay.swift")
        let missing = names.filter { !card.contains("globalLine(.\($0),") }
        #expect(missing.isEmpty, "not on the ⌘/ card: \(missing)")
    }

    private static func source(_ path: String) throws -> String {
        try String(
            contentsOf: LocalizationTests.repoRoot.appendingPathComponent(path), encoding: .utf8)
    }
}
