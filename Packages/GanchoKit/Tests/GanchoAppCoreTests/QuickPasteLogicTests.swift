import Foundation
import GanchoAppCore
import GanchoKit
import Testing

@Suite("Quick Paste selection, keyboard mapping, and dismiss coordination")
struct QuickPasteLogicTests {
    @Test("Over-fetching survives pending Undo deletions and caps at nine items")
    func selectionOverFetchAndPendingDeletions() {
        #expect(QuickPasteSelection.fetchLimit(pendingDeletionCount: 0) == 9)
        #expect(QuickPasteSelection.fetchLimit(pendingDeletionCount: 3) == 12)
        #expect(QuickPasteSelection.fetchLimit(pendingDeletionCount: -2) == 9)

        let allItems = (0..<12).map { index in
            ClipItem(preview: "clip-\(index)", contentHash: "hash-\(index)")
        }
        let pending: Set<UUID> = [allItems[1].id, allItems[4].id, allItems[7].id]

        let visible = QuickPasteSelection.visibleItems(from: allItems, pendingDeletionIDs: pending)
        #expect(visible.count == 9)
        #expect(visible.allSatisfy { !pending.contains($0.id) })
        #expect(
            visible.map(\.preview) == [
                "clip-0", "clip-2", "clip-3", "clip-5", "clip-6", "clip-8", "clip-9", "clip-10",
                "clip-11"
            ])
    }

    @Test("Selection movement clamps cleanly at list boundaries and empty lists")
    func selectionClamping() {
        #expect(QuickPasteSelection.clampedIndex(-1, count: 5) == 0)
        #expect(QuickPasteSelection.clampedIndex(9, count: 5) == 4)
        #expect(QuickPasteSelection.clampedIndex(2, count: 0) == 0)

        #expect(QuickPasteSelection.movedIndex(0, by: -1, count: 4) == 0)
        #expect(QuickPasteSelection.movedIndex(0, by: 1, count: 4) == 1)
        #expect(QuickPasteSelection.movedIndex(3, by: 1, count: 4) == 3)
        #expect(QuickPasteSelection.movedIndex(0, by: 1, count: 0) == 0)
    }

    @Test("Digits 1-9 and Option+1-9 resolve from characters, ANSI key codes, and keypad")
    func keyCommandResolution() {
        // Direct character resolution.
        for number in 1...9 {
            #expect(
                QuickPasteKeyCommand.resolve(
                    charactersIgnoringModifiers: "\(number)", keyCode: 0,
                    option: false, command: false, control: false)
                    == .pasteNumber(number, asPlainText: false))
            #expect(
                QuickPasteKeyCommand.resolve(
                    charactersIgnoringModifiers: "\(number)", keyCode: 0,
                    option: true, command: false, control: false)
                    == .pasteNumber(number, asPlainText: true))
        }

        // ANSI top-row fallback when AZERTY / Option layout yields a symbol instead of ASCII digit.
        let ansiCodes: [(UInt16, Int)] = [
            (18, 1), (19, 2), (20, 3), (21, 4), (23, 5), (22, 6), (26, 7), (28, 8), (25, 9)
        ]
        for (code, expected) in ansiCodes {
            #expect(
                QuickPasteKeyCommand.resolve(
                    charactersIgnoringModifiers: "&", keyCode: code,
                    option: false, command: false, control: false)
                    == .pasteNumber(expected, asPlainText: false))
            #expect(
                QuickPasteKeyCommand.resolve(
                    charactersIgnoringModifiers: "¡", keyCode: code,
                    option: true, command: false, control: false)
                    == .pasteNumber(expected, asPlainText: true))
        }

        // Keypad 1-9 fallback.
        let keypadCodes: [(UInt16, Int)] = [
            (83, 1), (84, 2), (85, 3), (86, 4), (87, 5), (88, 6), (89, 7), (91, 8), (92, 9)
        ]
        for (code, expected) in keypadCodes {
            #expect(
                QuickPasteKeyCommand.resolve(
                    charactersIgnoringModifiers: nil, keyCode: code,
                    option: true, command: false, control: false)
                    == .pasteNumber(expected, asPlainText: true))
        }
    }

    @Test("Navigation, Return/Option+Return, Escape, and ignored modifier keys")
    func navigationAndModifierKeyResolution() {
        #expect(
            QuickPasteKeyCommand.resolve(
                charactersIgnoringModifiers: nil, keyCode: 126,
                option: false, command: false, control: false) == .moveSelection(-1))
        #expect(
            QuickPasteKeyCommand.resolve(
                charactersIgnoringModifiers: nil, keyCode: 125,
                option: false, command: false, control: false) == .moveSelection(1))
        #expect(
            QuickPasteKeyCommand.resolve(
                charactersIgnoringModifiers: "\r", keyCode: 36,
                option: false, command: false, control: false)
                == .pasteSelected(asPlainText: false))
        #expect(
            QuickPasteKeyCommand.resolve(
                charactersIgnoringModifiers: "\r", keyCode: 76,
                option: true, command: false, control: false)
                == .pasteSelected(asPlainText: true))
        #expect(
            QuickPasteKeyCommand.resolve(
                charactersIgnoringModifiers: "\u{1B}", keyCode: 53,
                option: false, command: false, control: false) == .dismiss)
        #expect(
            QuickPasteKeyCommand.resolve(
                charactersIgnoringModifiers: "1", keyCode: 18,
                option: false, command: true, control: false) == nil)
        #expect(
            QuickPasteKeyCommand.resolve(
                charactersIgnoringModifiers: "1", keyCode: 18,
                option: false, command: false, control: true) == nil)
        #expect(
            QuickPasteKeyCommand.resolve(
                charactersIgnoringModifiers: "0", keyCode: 29,
                option: false, command: false, control: false) == nil)
    }

    @Test("Dismiss coordinator hides Quick Paste first and only marks main panel when visible")
    @MainActor
    func dismissCoordinatorOrderingAndVisibilityGuard() {
        var events: [String] = []
        let quickPasteOnly = PanelDismissCoordinator(
            effects: .init(
                hideQuickPaste: { events.append("hide-quick-paste") },
                isMainPanelVisible: { false },
                noteMainPanelCompletedAction: { events.append("note-main-completed") },
                hideMainPanel: { events.append("hide-main") },
                yieldDetachedPeekFocus: { events.append("yield-detached") }))
        quickPasteOnly.dismissBeforePaste()
        #expect(events == ["hide-quick-paste", "hide-main", "yield-detached"])

        events.removeAll()
        let mainVisible = PanelDismissCoordinator(
            effects: .init(
                hideQuickPaste: { events.append("hide-quick-paste") },
                isMainPanelVisible: { true },
                noteMainPanelCompletedAction: { events.append("note-main-completed") },
                hideMainPanel: { events.append("hide-main") },
                yieldDetachedPeekFocus: { events.append("yield-detached") }))
        mainVisible.dismissBeforePaste()
        #expect(
            events == [
                "hide-quick-paste", "note-main-completed", "hide-main", "yield-detached"
            ])
    }
}
