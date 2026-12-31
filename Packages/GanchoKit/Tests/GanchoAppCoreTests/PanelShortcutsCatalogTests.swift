import Foundation
import Testing

@testable import GanchoAppCore

@Suite("Panel shortcuts catalog — workflow grouping, live globals, and spoken keys")
struct PanelShortcutsCatalogTests {
    @Test("All six workflow sections and all nine global shortcut slots are present")
    func sectionsAndGlobalSlots() {
        let sections = PanelShortcutsCatalog.sections(globalShortcuts: [:])
        #expect(
            sections.map(\.id) == [
                .global, .recall, .pasteAndStack, .peekAndTransforms, .libraryAndBoards,
                .ocrAndPrivacy
            ])

        let globalRows = sections[0].rows
        #expect(globalRows.count == GlobalShortcutSlot.allCases.count)
        #expect(globalRows.map(\.id) == GlobalShortcutSlot.allCases.map { "global.\($0.rawValue)" })
        #expect(globalRows.allSatisfy { !$0.isConfigured && $0.keycaps.isEmpty })
    }

    @Test("Configured global shortcuts render live keycaps while unset slots stay unconfigured")
    func liveGlobalShortcutInjection() {
        let sections = PanelShortcutsCatalog.sections(globalShortcuts: [
            .togglePanel: "⇧⌘V",
            .quickPaste: "⌥Space",
            .copyScreenText: "   "
        ])
        let byID = Dictionary(uniqueKeysWithValues: sections[0].rows.map { ($0.id, $0) })

        #expect(byID["global.togglePanel"]?.isConfigured == true)
        #expect(byID["global.togglePanel"]?.keycaps == ["⇧", "⌘", "V"])

        #expect(byID["global.quickPaste"]?.isConfigured == true)
        #expect(byID["global.quickPaste"]?.keycaps == ["⌥", "Space"])

        #expect(byID["global.copyScreenText"]?.isConfigured == false)
        #expect(byID["global.copyScreenText"]?.keycaps.isEmpty == true)

        #expect(byID["global.togglePrivateMode"]?.isConfigured == false)
    }

    @Test("Duplicate keycaps preserve exact order without deduplicating")
    func duplicateKeycapsPreserved() {
        let caps = PanelShortcutsCatalog.keycaps(for: "⌘⌘K")
        #expect(caps == ["⌘", "⌘", "K"])
    }

    @Test("Spoken tokens expand modifiers, control keys, and arrows cleanly")
    func spokenTokenMapping() {
        let tokens = PanelShortcutsCatalog.spokenTokens(
            for: [
                "⌃", "⌥", "⇧", "⌘", "↩", "esc", "⎋", "⇥", "⌫", "↑", "↓", "←", "→", "Space",
                "␣", ",", "+/−", "1–9", "K"
            ]
        )
        #expect(
            tokens == [
                .control, .option, .shift, .command, .returnKey, .escape, .escape, .tab, .delete,
                .upArrow, .downArrow, .leftArrow, .rightArrow, .space, .space, .comma,
                .plusOrMinus, .oneThroughNine, .literal("K")
            ])

        let spoken = PanelShortcutsCatalog.spokenDescription(
            for: ["⇧", "⌘", "V"]
        ) { token in
            switch token {
            case .shift: "Shift"
            case .command: "Command"
            case .literal(let value): value
            default: ""
            }
        }
        #expect(spoken == "Shift-Command-V")

        let symbolSpoken = PanelShortcutsCatalog.spokenDescription(
            for: ["⌘", "+/−", "1–9", ",", "⎋", "␣"]
        ) { token in
            switch token {
            case .command: "Command"
            case .plusOrMinus: "Plus or minus"
            case .oneThroughNine: "1 through 9"
            case .comma: "Comma"
            case .escape: "Escape"
            case .space: "Space"
            default: ""
            }
        }
        #expect(symbolSpoken == "Command-Plus or minus-1 through 9-Comma-Escape-Space")
    }

    @Test("Built-in sections include newly surfaced shipped shortcuts")
    func includesPreviouslyMissingShippedShortcuts() {
        let sections = PanelShortcutsCatalog.sections(globalShortcuts: [:])
        let allRows = sections.flatMap(\.rows)
        let keycapSets = Set(allRows.map(\.keycaps))

        #expect(keycapSets.contains(["⌘", "V"]))
        #expect(keycapSets.contains(["⌥", "⌘", "V"]))
        #expect(keycapSets.contains(["⌘", "↓"]))
        #expect(keycapSets.contains(["Space"]))
        #expect(keycapSets.contains(["⌘", "T"]))
        #expect(keycapSets.contains(["I"]))
        #expect(keycapSets.contains(["⌘", "Z"]))
        #expect(keycapSets.contains(["1–9"]))
        #expect(keycapSets.contains(["⌥", "1–9"]))
        #expect(keycapSets.contains(["⌘", "W"]))
        #expect(keycapSets.contains(["⌘", "F"]))
    }

    @Test("Every row across all sections has a unique identifier")
    func uniqueRowIdentifiers() {
        let rows = PanelShortcutsCatalog.sections(globalShortcuts: [.togglePanel: "⇧⌘V"])
            .flatMap(\.rows)
        #expect(Set(rows.map(\.id)).count == rows.count)
    }

    @Test("Global shortcut persistence names match the app's stable contract")
    func globalPersistenceNames() {
        #expect(GlobalShortcutSlot.togglePanel.persistenceName == "toggle-panel")
        #expect(GlobalShortcutSlot.togglePrivateMode.persistenceName == "toggle-private-mode")
        #expect(GlobalShortcutSlot.quickPaste.persistenceName == "quick-paste")
        #expect(GlobalShortcutSlot.cyclicPaste.persistenceName == "cyclic-paste")
        #expect(GlobalShortcutSlot.pasteFromStack.persistenceName == "paste-from-stack")
        #expect(GlobalShortcutSlot.pasteStackSkip.persistenceName == "paste-stack-skip")
        #expect(GlobalShortcutSlot.pasteStackBack.persistenceName == "paste-stack-back")
        #expect(
            GlobalShortcutSlot.pasteWithLastTransform.persistenceName
                == "paste-with-last-transform")
        #expect(GlobalShortcutSlot.copyScreenText.persistenceName == "copy-screen-text")
    }
}
