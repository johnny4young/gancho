import GanchoAppCore
import GanchoDesign
import KeyboardShortcuts
import SwiftUI

/// Modal keyboard reference for the panel. It is intentionally a standalone
/// presentation component so the main panel owns only whether it is visible,
/// not the reference card's layout or dismissal affordances.
struct PanelShortcutsOverlay: View {
    @Binding var isPresented: Bool
    @FocusState private var hasKeyboard: Bool
    @State private var position = ScrollPosition(edge: .top)
    @State private var visible = CGRect.zero

    /// The rows that have keys recorded; Settings lists them all.
    private static let globalShortcuts:
        [(name: KeyboardShortcuts.Name, label: LocalizedStringKey)] =
            [
                (.togglePanel, "Open Gancho panel"),
                (.quickPaste, "Quick Paste"),
                (.cyclicPaste, "Cyclic paste"),
                (.pasteFromStack, "Paste from stack"),
                (.pasteStackSkip, "Skip in stack"),
                (.pasteStackBack, "Back in stack"),
                (.pasteWithLastTransform, "Paste through last transform"),
                (.copyScreenText, "Copy text from screen"),
                (.togglePrivateMode, "Toggle Private Mode")
            ]

    var body: some View {
        // Reset from outside the card: one reopened mid-fade is the same view, still scrolled.
        ZStack { layer }
            .onChange(of: isPresented) { if isPresented { scroll(.home) } }
    }

    @ViewBuilder private var layer: some View {
        if isPresented {
            ZStack {
                Color.black.opacity(0.18)
                    .contentShape(Rectangle())
                    .onTapGesture { isPresented = false }
                shortcutsCard
            }
            .transition(.opacity)
        }
    }

    private var shortcutsCard: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
            HStack {
                Text("Keyboard shortcuts").panelFont(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                IconActionButton(
                    "Close", systemImage: "xmark.circle.fill",
                    identifier: "panel-shortcuts-close-button"
                ) {
                    isPresented = false
                }
                .foregroundStyle(.secondary)
            }
            // A short panel scrolls the list; the header and its Close stay put.
            ViewThatFits(in: .vertical) {
                shortcutRows
                ScrollView { shortcutRows }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollPosition($position)
                    .onScrollGeometryChange(for: CGRect.self) {
                        $0.visibleRect
                    } action: {
                        visible = $1
                    }
            }
        }
        .padding(GanchoTokens.Spacing.md)
        .frame(width: 320)
        .ganchoSurface(radius: GanchoTokens.Radius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: GanchoTokens.Radius.lg, style: .continuous)
                .strokeBorder(.separator, lineWidth: GanchoTokens.Stroke.hairline)
        )
        .ganchoElevation(.overlay, cornerRadius: GanchoTokens.Radius.lg)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("panel-shortcuts")
        .padding(.vertical, GanchoTokens.Spacing.md)
        // The card holds the keyboard until it closes: the peek's keys paste and delete.
        .focusable()
        .focusEffectDisabled()
        .focused($hasKeyboard)
        .task(id: hasKeyboard) {
            while isPresented, !hasKeyboard, !Task.isCancelled {
                hasKeyboard = true
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        .onKeyPress(
            keys: [.upArrow, .downArrow, .pageUp, .pageDown, .home, .end], phases: [.down, .repeat]
        ) {
            scroll($0.key)
            return .handled
        }
        // ⇧Tab arrives as a back-tab, which `.tab` does not match.
        .onKeyPress(keys: [.tab, "\u{19}"]) { _ in .handled }
        .onKeyPress(.escape) {
            isPresented = false
            return .handled
        }
    }

    private func scroll(_ key: KeyEquivalent) {
        switch key {
        case .home: position.scrollTo(edge: .top)
        case .end: position.scrollTo(edge: .bottom)
        case .upArrow: position.scrollTo(y: max(0, visible.minY - 40))
        case .downArrow: position.scrollTo(y: visible.minY + 40)
        case .pageUp: position.scrollTo(y: max(0, visible.minY - visible.height))
        default: position.scrollTo(y: visible.minY + visible.height)
        }
    }

    private var shortcutRows: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.md) {
            let recorded = Self.globalShortcuts.filter {
                KeyboardShortcuts.getShortcut(for: $0.name) != nil
            }
            if !recorded.isEmpty {
                section("Global") {
                    ForEach(recorded, id: \.name.rawValue) { name, label in
                        let keys = KeyboardShortcuts.getShortcut(for: name)?.description ?? ""
                        shortcutLine(PanelFirstRunStage.keycaps(for: keys), label)
                    }
                }
            }
            section("Paste & Stack") {
                shortcutLine(["↩"], "Paste")
                shortcutLine(["⌥", "↩"], "Paste without formatting")
                shortcutLine(["⌘", "V"], "Paste the selection")
                shortcutLine(["⌥", "⌘", "V"], "Paste the selection without formatting")
                shortcutLine(["⌘", "1–9"], "Paste that numbered clip")
                shortcutLine(["⌘", "↩"], "Paste the Up next clip")
                shortcutLine(["⌥", "⌘", "↩"], "Add to paste stack")
                shortcutLine(["1–9"], "Paste (in Quick Paste)")
                shortcutLine(["⌥", "1–9"], "Paste without formatting (in Quick Paste)")
            }
            section("Recall") {
                shortcutLine(["↑", "↓"], "Move selection")
                shortcutLine(["⇧", "↑", "↓"], "Extend selection")
                shortcutLine(["⌘"], "Click to select several clips")
                shortcutLine(["⌘", "↑", "↓"], "Recall recent searches")
                shortcutLine(["⌘", "A"], "Select all in search")
                shortcutLine(["⇥"], "Complete a filter or focus boards")
                shortcutLine(["⌘", "F"], "Open filters")
                shortcutLine(["⇧", "⌘", "F"], "Cycle type filter")
                shortcutLine(["⇧", "⌘", "M"], "Cycle search mode")
                shortcutLine(["⇧", "⌘", "S"], "Save search as a filter")
                shortcutLine(["⌘", "J"], "Show the clips copied around it")
            }
            section("Peek & Transforms") {
                shortcutLine(["→"], "Open actions")
                shortcutLine(["←"], "Back to list")
                shortcutLine(["⌘", "K"], "All actions")
                shortcutLine(["⌘", "Y"], "Preview")
                shortcutLine(["⌘", "O"], "Pop out peek window")
                shortcutLine(["⇧", "⌘", "O"], "Open in browser")
                shortcutLine(["⇧", "⌘", "R"], "Reveal in Finder")
                shortcutLine(["⇧", "↩"], "Convert a color or paste the result (in actions)")
                shortcutLine(["I"], "Pick a color from an image (in actions)")
                shortcutLine(["⌫"], "Delete (in actions)")
            }
            section("Library & Boards") {
                shortcutLine(["⌘", "P"], "Pin or unpin")
                shortcutLine(["⌘", "S"], "Save as snippet")
                shortcutLine(["⌘", "B"], "Add to board")
                shortcutLine(["⇧", "⌘", "B"], "Add to last board")
                shortcutLine(["⌘", "[", "]"], "Switch board")
            }
            section("OCR & Privacy") {
                shortcutLine(["⇧", "⌘", "C"], "Copy text from image")
                shortcutLine(["⌘", "R"], "Reveal a secret for 10 s")
            }
            section("General") {
                shortcutLine(["⌘", "Z"], "Undo")
                shortcutLine(["⌘", "G"], "List or gallery")
                shortcutLine(["⌘", "D"], "Compact or standard list")
                shortcutLine(["⌘", "+/−"], "Resize text")
                shortcutLine(["⌘", "0"], "Reset text size")
                shortcutLine(["⌘", ","], "Settings")
                shortcutLine(["esc"], "Close")
                shortcutLine(["⌘", "/"], "Show this list")
            }
        }
    }

    private func section(
        _ title: LocalizedStringKey, @ViewBuilder rows: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
            Text(title).peekCaps().accessibilityAddTraits(.isHeader)
            rows()
        }
    }

    private func shortcutLine(_ caps: [String], _ label: LocalizedStringKey) -> some View {
        HStack(spacing: GanchoTokens.Spacing.xs) {
            HStack(spacing: 3) { ForEach(caps, id: \.self) { KeyCap($0) } }
                .frame(minWidth: 86, alignment: .leading)
            Text(label).panelFont(.callout)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(verbatim: SpokenKeys.text(caps)))
    }
}

/// Keycap glyphs by name, since VoiceOver skips or misreads many of them.
enum SpokenKeys {
    private static let names = [
        "⌃": "Control", "⌥": "Option", "⇧": "Shift", "⌘": "Command",
        "↩": "Return", "esc": "Escape", "⇥": "Tab", "⌫": "Delete key",
        "↑": "Up Arrow", "↓": "Down Arrow", "←": "Left Arrow", "→": "Right Arrow",
        "[": "Left Bracket", "]": "Right Bracket", ",": "Comma", "/": "Slash",
        "+/−": "Plus or minus"
    ]

    /// "⇧⌘V" read aloud as "Shift-Command-V".
    static func text(_ caps: [String]) -> String {
        caps.map { names[$0].map { AppLanguage.localizedString($0) } ?? $0 }
            .joined(separator: "-")
    }
}
