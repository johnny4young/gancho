import Foundation

/// App-neutral identifiers for the nine configurable global shortcuts.
/// Raw persistence names match `Apps/GanchoMac/GlobalShortcuts.swift`.
public enum GlobalShortcutSlot: String, CaseIterable, Sendable {
    case togglePanel
    case togglePrivateMode
    case quickPaste
    case cyclicPaste
    case pasteFromStack
    case pasteStackSkip
    case pasteStackBack
    case pasteWithLastTransform
    case copyScreenText

    public var persistenceName: String {
        switch self {
        case .togglePanel: "toggle-panel"
        case .togglePrivateMode: "toggle-private-mode"
        case .quickPaste: "quick-paste"
        case .cyclicPaste: "cyclic-paste"
        case .pasteFromStack: "paste-from-stack"
        case .pasteStackSkip: "paste-stack-skip"
        case .pasteStackBack: "paste-stack-back"
        case .pasteWithLastTransform: "paste-with-last-transform"
        case .copyScreenText: "copy-screen-text"
        }
    }

    public var labelKey: String {
        switch self {
        case .togglePanel: "Open panel"
        case .togglePrivateMode: "Private mode"
        case .quickPaste: "Quick Paste"
        case .cyclicPaste: "Cyclic paste"
        case .pasteFromStack: "Paste from stack"
        case .pasteStackSkip: "Skip in stack"
        case .pasteStackBack: "Back in stack"
        case .pasteWithLastTransform: "Paste with last transform"
        case .copyScreenText: "Copy text from screen"
        }
    }
}

public enum PanelShortcutsSectionID: String, CaseIterable, Sendable {
    case global
    case recall
    case pasteAndStack
    case peekAndTransforms
    case libraryAndBoards
    case ocrAndPrivacy

    public var titleKey: String {
        switch self {
        case .global: "Global"
        case .recall: "Recall"
        case .pasteAndStack: "Paste & Stack"
        case .peekAndTransforms: "Peek & Transforms"
        case .libraryAndBoards: "Library & Boards"
        case .ocrAndPrivacy: "OCR & Privacy"
        }
    }
}

public struct PanelShortcutRow: Equatable, Sendable, Identifiable {
    public let id: String
    public let keycaps: [String]
    public let labelKey: String
    public let isConfigured: Bool

    public init(id: String, keycaps: [String], labelKey: String, isConfigured: Bool = true) {
        self.id = id
        self.keycaps = keycaps
        self.labelKey = labelKey
        self.isConfigured = isConfigured
    }
}

public struct PanelShortcutSection: Equatable, Sendable, Identifiable {
    public let id: PanelShortcutsSectionID
    public let titleKey: String
    public let rows: [PanelShortcutRow]

    public init(id: PanelShortcutsSectionID, rows: [PanelShortcutRow]) {
        self.id = id
        titleKey = id.titleKey
        self.rows = rows
    }
}

/// Platform-neutral catalog backing the macOS `⌘/` keyboard cheat sheet.
public enum PanelShortcutsCatalog {
    public enum SpokenKeyToken: Equatable, Hashable, Sendable {
        case control
        case option
        case shift
        case command
        case returnKey
        case escape
        case tab
        case delete
        case upArrow
        case downArrow
        case leftArrow
        case rightArrow
        case space
        case comma
        case plusOrMinus
        case oneThroughNine
        case literal(String)
    }

    /// Reuses `PanelFirstRunStage.keycaps(for:)` while dropping whitespace-only values.
    public static func keycaps(for shortcut: String) -> [String] {
        let trimmed = shortcut.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return PanelFirstRunStage.keycaps(for: trimmed)
    }

    private static let spokenTokenMap: [String: SpokenKeyToken] = [
        "⌃": .control,
        "⌥": .option,
        "⇧": .shift,
        "⌘": .command,
        "↩": .returnKey,
        "⏎": .returnKey,
        "esc": .escape,
        "⎋": .escape,
        "⇥": .tab,
        "⌫": .delete,
        "↑": .upArrow,
        "↓": .downArrow,
        "←": .leftArrow,
        "→": .rightArrow,
        "Space": .space,
        "␣": .space,
        ",": .comma,
        "+/−": .plusOrMinus,
        "1–9": .oneThroughNine
    ]

    public static func spokenTokens(for keycaps: [String]) -> [SpokenKeyToken] {
        keycaps.map { spokenTokenMap[$0] ?? .literal($0) }
    }

    public static func spokenDescription(
        for keycaps: [String],
        localize: (SpokenKeyToken) -> String
    ) -> String {
        spokenTokens(for: keycaps).map(localize).joined(separator: "-")
    }

    public static func sections(
        globalShortcuts: [GlobalShortcutSlot: String]
    ) -> [PanelShortcutSection] {
        [
            globalSection(globalShortcuts: globalShortcuts),
            recallSection,
            pasteAndStackSection,
            peekAndTransformsSection,
            libraryAndBoardsSection,
            ocrAndPrivacySection
        ]
    }

    private static func globalSection(
        globalShortcuts: [GlobalShortcutSlot: String]
    ) -> PanelShortcutSection {
        let rows = GlobalShortcutSlot.allCases.map { slot in
            let caps = globalShortcuts[slot].map(keycaps(for:)) ?? []
            return PanelShortcutRow(
                id: "global.\(slot.rawValue)",
                keycaps: caps,
                labelKey: slot.labelKey,
                isConfigured: !caps.isEmpty)
        }
        return PanelShortcutSection(id: .global, rows: rows)
    }

    private static let recallSection = PanelShortcutSection(
        id: .recall,
        rows: [
            row("recall.move", ["↑", "↓"], "Move selection"),
            row("recall.extend", ["⇧", "↑", "↓"], "Extend selection"),
            row("recall.multi-select", ["⌘"], "Click to select several clips"),
            row("recall.search-older", ["⌘", "↑"], "Recall recent searches"),
            row("recall.search-newer", ["⌘", "↓"], "Recall newer search"),
            row("recall.cycle-kind", ["⇧", "⌘", "F"], "Cycle type filter"),
            row("recall.cycle-mode", ["⇧", "⌘", "M"], "Cycle search mode"),
            row("recall.complete-filter", ["⇥"], "Complete a filter"),
            row("recall.toggle-chip", ["Space"], "Toggle focused rail chip"),
            row("recall.select-all", ["⌘", "A"], "Select all in search"),
            row("recall.toggle-layout", ["⌘", "G"], "List or gallery"),
            row("recall.toggle-density", ["⌘", "D"], "Compact or standard list"),
            row("recall.zoom", ["⌘", "+/−"], "Resize text"),
            row("recall.zoom-reset", ["⌘", "0"], "Reset text size"),
            row("recall.context", ["⌘", "J"], "Show the clips copied around it")
        ])

    private static let pasteAndStackSection = PanelShortcutSection(
        id: .pasteAndStack,
        rows: [
            row("paste.default", ["↩"], "Paste"),
            row("paste.plain", ["⌥", "↩"], "Paste without formatting"),
            row("paste.selected", ["⌘", "V"], "Paste selected"),
            row("paste.selected-plain", ["⌥", "⌘", "V"], "Paste selected without formatting"),
            row("paste.numbered", ["⌘", "1–9"], "Paste that numbered clip"),
            row("paste.add-stack", ["⌥", "⌘", "↩"], "Add to paste stack"),
            row("paste.undo", ["⌘", "Z"], "Undo last action"),
            row("paste.quick-number", ["1–9"], "Paste clip (in Quick Paste)"),
            row("paste.quick-number-plain", ["⌥", "1–9"], "Paste plain (in Quick Paste)")
        ])

    private static let peekAndTransformsSection = PanelShortcutSection(
        id: .peekAndTransforms,
        rows: [
            row("peek.open-actions", ["→"], "Open actions"),
            row("peek.back", ["←"], "Back to list"),
            row("peek.all-actions", ["⌘", "K"], "All actions"),
            row("peek.all-actions-alias", ["⌘", "T"], "All actions (alias)"),
            row("peek.preview", ["⌘", "Y"], "Preview"),
            row("peek.pop-out", ["⌘", "O"], "Pop out peek window"),
            row("peek.open-url", ["⇧", "⌘", "O"], "Open in browser"),
            row("peek.reveal-finder", ["⇧", "⌘", "R"], "Reveal in Finder"),
            row("peek.eyedropper", ["I"], "Pick color (in peek)"),
            row("peek.delete", ["⌫"], "Delete (in actions)"),
            row("peek.close-detached", ["⌘", "W"], "Close detached peek")
        ])

    private static let libraryAndBoardsSection = PanelShortcutSection(
        id: .libraryAndBoards,
        rows: [
            row("library.pin", ["⌘", "P"], "Pin or unpin"),
            row("library.snippet", ["⌘", "S"], "Save as snippet"),
            row("library.save-filter", ["⇧", "⌘", "S"], "Save search as a filter"),
            row("library.add-board", ["⌘", "B"], "Add to board"),
            row("library.last-board", ["⇧", "⌘", "B"], "Add to last board"),
            row("library.search", ["⌘", "F"], "Search (in Library)")
        ])

    private static let ocrAndPrivacySection = PanelShortcutSection(
        id: .ocrAndPrivacy,
        rows: [
            row("privacy.image-ocr", ["⇧", "⌘", "C"], "Copy text from image"),
            row("privacy.reveal-secret", ["⌘", "R"], "Reveal a secret for 10 s"),
            row("privacy.settings", ["⌘", ","], "Settings"),
            row("privacy.close", ["esc"], "Close"),
            row("privacy.cheatsheet", ["⌘", "/"], "Show this list")
        ])

    private static func row(
        _ id: String, _ keycaps: [String], _ labelKey: String
    ) -> PanelShortcutRow {
        PanelShortcutRow(id: id, keycaps: keycaps, labelKey: labelKey)
    }
}
