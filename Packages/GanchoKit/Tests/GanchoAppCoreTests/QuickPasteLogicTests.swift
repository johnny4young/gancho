import Foundation
import GanchoAppCore
import GanchoKit
import Testing

@Suite("Quick Paste selection and keyboard mapping")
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

    @Test("A refreshed list keeps the selection on the same clip, else clamps")
    func reconciledSelection() {
        let clips = (0..<5).map { ClipItem(preview: "clip-\($0)", contentHash: "hash-\($0)") }

        // The selected clip moved up because rows above it disappeared.
        let withoutFirstTwo = Array(clips.dropFirst(2))
        #expect(
            QuickPasteSelection.reconciledIndex(
                selectedID: clips[3].id, previousIndex: 3, in: withoutFirstTwo) == 1)

        // The selected clip itself vanished: clamp the old position into the new list.
        let withoutLast = Array(clips.prefix(4))
        #expect(
            QuickPasteSelection.reconciledIndex(
                selectedID: clips[4].id, previousIndex: 4, in: withoutLast) == 3)
        #expect(
            QuickPasteSelection.reconciledIndex(
                selectedID: clips[1].id, previousIndex: 1, in: [clips[0], clips[2]]) == 1)

        // Nothing selected, or nothing left.
        #expect(
            QuickPasteSelection.reconciledIndex(selectedID: nil, previousIndex: 2, in: clips) == 2)
        #expect(
            QuickPasteSelection.reconciledIndex(
                selectedID: clips[0].id, previousIndex: 0, in: []) == 0)
    }

    @Test("A refresh drops vanished rows and never adds or reorders")
    func reconciledRows() {
        let clips = (0..<5).map { ClipItem(preview: "clip-\($0)", contentHash: "hash-\($0)") }
        let current = Array(clips[0..<3])

        // A sync brings a newer clip: the store now lists it first, the rows stay put.
        let arrived = ClipItem(preview: "arrived", contentHash: "hash-arrived")
        let afterSync = QuickPasteSelection.reconciledRows(
            current: current, latest: [arrived] + current)
        #expect(afterSync.map(\.id) == current.map(\.id))

        // A visible clip was removed: only it goes.
        let afterRemoval = QuickPasteSelection.reconciledRows(
            current: current, latest: [clips[2], clips[0], clips[3]])
        #expect(afterRemoval.map(\.id) == [clips[0].id, clips[2].id])

        // A changed clip is refreshed in place.
        var edited = clips[1]
        edited.preview = "edited"
        let afterEdit = QuickPasteSelection.reconciledRows(
            current: current, latest: [edited, clips[0], clips[2]])
        #expect(afterEdit.map(\.preview) == ["clip-0", "edited", "clip-2"])

        #expect(QuickPasteSelection.reconciledRows(current: current, latest: []).isEmpty)
    }

    @Test("Only batches that can change existing rows refresh the open list")
    func refreshTriggers() {
        #expect(!QuickPasteSelection.refreshes(on: []))
        #expect(!QuickPasteSelection.refreshes(on: [.captured]))
        #expect(QuickPasteSelection.refreshes(on: [.clips]))
        #expect(QuickPasteSelection.refreshes(on: [.captured, .clips]))
        #expect(QuickPasteSelection.refreshes(on: [.curation]))
        #expect(QuickPasteSelection.refreshes(on: Set(StoreChange.allCases)))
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

    @Test("Hotkey modifiers held at open are ignored until released once")
    func heldHotkeyModifiersNeedARelease() {
        var held = QuickPasteHeldModifiers(option: true, command: true)
        let whileHeld = held.fresh(option: true, command: true, control: false)
        #expect(!whileHeld.option && !whileHeld.command)

        _ = held.fresh(option: false, command: false, control: false)
        let pressedAgain = held.fresh(option: true, command: false, control: true)
        #expect(pressedAgain.option && pressedAgain.control && !pressedAgain.command)
    }
}
