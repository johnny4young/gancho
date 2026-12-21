import Foundation
import GanchoKit

/// Pure selection, over-fetch, and keyboard-mapping rules for the cursor-anchored
/// Quick Paste mini-list. Kept in `GanchoAppCore` so every edge case runs under
/// `swift test` without AppKit windows.
public enum QuickPasteSelection {
    public static let maxItems = 9

    /// Requests enough rows to survive clips hidden inside an active Undo window.
    public static func fetchLimit(pendingDeletionCount: Int) -> Int {
        maxItems + max(0, pendingDeletionCount)
    }

    /// Excludes clips currently in the Undo window and caps at `maxItems`.
    public static func visibleItems(
        from fetched: [ClipItem], pendingDeletionIDs: Set<UUID>
    ) -> [ClipItem] {
        Array(fetched.lazy.filter { !pendingDeletionIDs.contains($0.id) }.prefix(maxItems))
    }

    /// Moves the selection by `delta`, clamped to `0..<count`.
    public static func movedIndex(_ index: Int, by delta: Int, count: Int) -> Int {
        clampedIndex(index + delta, count: count)
    }

    /// Clamps `index` into `0..<count` (or `0` when empty).
    public static func clampedIndex(_ index: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(index, 0), count - 1)
    }

    /// The row to select once the list was replaced: the same clip when it
    /// survived, otherwise the previous position clamped into the new list.
    public static func reconciledIndex(
        selectedID: UUID?, previousIndex: Int, in items: [ClipItem]
    ) -> Int {
        if let selectedID, let index = items.firstIndex(where: { $0.id == selectedID }) {
            return index
        }
        return clampedIndex(previousIndex, count: items.count)
    }

    /// The open list after a store change: rows that still exist, updated in
    /// place, in their current order. Clips that arrived meanwhile are never
    /// added, so a digit keeps meaning what the user just read.
    public static func reconciledRows(current: [ClipItem], latest: [ClipItem]) -> [ClipItem] {
        let latestByID = Dictionary(
            latest.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return current.compactMap { latestByID[$0.id] }
    }

    /// Whether a store-change batch can remove or alter a visible row. A capture
    /// alone only adds one, which an open list ignores.
    public static func refreshes(on batch: StoreChangeBatch) -> Bool {
        !batch.isEmpty && batch != [.captured]
    }
}

/// Keyboard commands supported inside the Quick Paste mini-list.
public enum QuickPasteKeyCommand: Equatable, Sendable {
    case moveSelection(Int)
    case pasteSelected(asPlainText: Bool)
    case pasteNumber(Int, asPlainText: Bool)
    case dismiss

    // Carbon HIToolbox hardware key codes (`<HIToolbox/Events.h>`).
    private static let keyEscape: UInt16 = 53
    private static let keyReturn: UInt16 = 36
    private static let keyKeypadEnter: UInt16 = 76
    private static let keyUpArrow: UInt16 = 126
    private static let keyDownArrow: UInt16 = 125

    private static let digitByKeyCode: [UInt16: Int] = [
        18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9,
        83: 1, 84: 2, 85: 3, 86: 4, 87: 5, 88: 6, 89: 7, 91: 8, 92: 9
    ]

    /// Maps a key event into a Quick Paste command. Checks `charactersIgnoringModifiers`
    /// first and falls back to Carbon ANSI + keypad key codes so `⌥1`–`⌥9` works on
    /// US, AZERTY, and international layouts where Option or unshifted digits produce symbols.
    public static func resolve(
        charactersIgnoringModifiers chars: String?,
        keyCode: UInt16,
        option: Bool,
        command: Bool,
        control: Bool
    ) -> Self? {
        guard !command, !control else { return nil }
        switch keyCode {
        case keyEscape: return .dismiss
        case keyUpArrow: return .moveSelection(-1)
        case keyDownArrow: return .moveSelection(1)
        case keyReturn, keyKeypadEnter: return .pasteSelected(asPlainText: option)
        default: break
        }
        if let number = digit(from: chars, keyCode: keyCode) {
            return .pasteNumber(number, asPlainText: option)
        }
        return nil
    }

    private static func digit(from chars: String?, keyCode: UInt16) -> Int? {
        if let chars, chars.count == 1, let scalar = chars.unicodeScalars.first,
            scalar.value >= 0x31, scalar.value <= 0x39
        {
            return Int(scalar.value - 0x30)
        }
        return digitByKeyCode[keyCode]
    }
}

/// Hotkey modifiers still down when the list opens. Each is ignored until it is
/// released once, so `⌥⌘V` then `2` pastes clip 2 with formatting, not as `⌥2`.
public struct QuickPasteHeldModifiers: Equatable, Sendable {
    public struct Pressed: Equatable, Sendable {
        public let option: Bool
        public let command: Bool
        public let control: Bool
    }

    private var option: Bool
    private var command: Bool
    private var control: Bool

    public init(option: Bool = false, command: Bool = false, control: Bool = false) {
        self.option = option
        self.command = command
        self.control = control
    }

    /// Forgets held modifiers that are now up and returns the ones pressed since.
    public mutating func fresh(option: Bool, command: Bool, control: Bool) -> Pressed {
        self.option = self.option && option
        self.command = self.command && command
        self.control = self.control && control
        return Pressed(
            option: option && !self.option, command: command && !self.command,
            control: control && !self.control)
    }
}
