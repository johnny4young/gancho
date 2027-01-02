import GanchoAppCore
import GanchoDesign
import KeyboardShortcuts
import SwiftUI

/// Modal keyboard reference for the panel. It is intentionally a standalone
/// presentation component so the main panel owns only whether it is visible,
/// not the reference card's layout or dismissal affordances.
struct PanelShortcutsOverlay: View {
    @Binding var isPresented: Bool

    var body: some View {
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
                ScrollView { shortcutRows }.scrollBounceBehavior(.basedOnSize)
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
    }

    private var shortcutRows: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.md) {
            section("Global") {
                globalLine(.togglePanel, "Open Gancho panel")
                globalLine(.quickPaste, "Quick Paste")
                globalLine(.cyclicPaste, "Cyclic paste")
                globalLine(.pasteFromStack, "Paste from stack")
                globalLine(.pasteStackSkip, "Skip in stack")
                globalLine(.pasteStackBack, "Back in stack")
                globalLine(.pasteWithLastTransform, "Paste through last transform")
                globalLine(.copyScreenText, "Copy text from screen")
                globalLine(.togglePrivateMode, "Toggle Private Mode")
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

    /// Read on every opening, so the row shows what the person recorded.
    private func globalLine(
        _ name: KeyboardShortcuts.Name, _ label: LocalizedStringKey
    ) -> some View {
        let recorded = KeyboardShortcuts.getShortcut(for: name)?.description ?? ""
        return shortcutLine(PanelFirstRunStage.keycaps(for: recorded), label)
    }

    private func shortcutLine(_ caps: [String], _ label: LocalizedStringKey) -> some View {
        HStack(spacing: GanchoTokens.Spacing.xs) {
            HStack(spacing: 3) {
                ForEach(caps, id: \.self) { KeyCap($0) }
                if caps.isEmpty {
                    Text("Not set").panelFont(.caption).foregroundStyle(GanchoTokens.Palette.ink3)
                }
            }
            .frame(minWidth: 86, alignment: .leading)
            Text(label).panelFont(.callout)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(caps.isEmpty ? Text("Not set") : Text(verbatim: SpokenKeys.text(caps)))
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
