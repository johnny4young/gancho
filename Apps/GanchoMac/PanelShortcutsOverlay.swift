import GanchoAppCore
import GanchoDesign
import KeyboardShortcuts
import SwiftUI

/// Modal keyboard reference for the panel. It is intentionally a standalone
/// presentation component so the main panel owns only whether it is visible,
/// not the reference card's layout or dismissal affordances.
struct PanelShortcutsOverlay: View {
    private enum AccessibilityTarget: Hashable { case heading }

    @Binding var isPresented: Bool
    var onDismiss: (() -> Void)?

    @Environment(\.panelTypeScale) private var typeScale
    @State private var globalShortcuts = Self.loadGlobalShortcuts()
    @AccessibilityFocusState private var accessibilityFocus: AccessibilityTarget?

    var body: some View {
        ZStack {
            if isPresented {
                GeometryReader { proxy in
                    ZStack {
                        Color.black.opacity(0.18)
                            .contentShape(Rectangle())
                            .onTapGesture { dismiss() }
                        shortcutsCard(
                            maxWidth: max(320, proxy.size.width - GanchoTokens.Spacing.xl * 2))
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .transition(.opacity)
                .onAppear { handlePresented() }
                .onReceive(
                    NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                        .receive(on: DispatchQueue.main)
                ) { _ in
                    refreshGlobalShortcuts()
                }
            }
        }
        .onChange(of: isPresented) { _, presented in
            if presented {
                handlePresented()
            } else {
                accessibilityFocus = nil
            }
        }
    }

    private func handlePresented() {
        refreshGlobalShortcuts()
        DispatchQueue.main.async {
            guard isPresented else { return }
            accessibilityFocus = .heading
        }
    }

    private func refreshGlobalShortcuts() {
        globalShortcuts = Self.loadGlobalShortcuts()
    }

    private func dismiss() {
        accessibilityFocus = nil
        isPresented = false
        onDismiss?()
    }

    private func shortcutsCard(maxWidth: CGFloat) -> some View {
        let cardWidth = min(maxWidth, max(400, 400 * typeScale))
        return VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
            HStack {
                Text("Keyboard shortcuts")
                    .panelFont(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($accessibilityFocus, equals: .heading)
                Spacer()
                IconActionButton(
                    "Close", systemImage: "xmark.circle.fill",
                    identifier: "panel-shortcuts-close-button"
                ) {
                    dismiss()
                }
                .foregroundStyle(.secondary)
            }
            // A short panel scrolls the list; the header and its Close stay put.
            ViewThatFits(in: .vertical) {
                shortcutSections
                ScrollView { shortcutSections }.scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(GanchoTokens.Spacing.md)
        .frame(width: cardWidth)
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

    private var shortcutSections: some View {
        let sections = PanelShortcutsCatalog.sections(globalShortcuts: globalShortcuts)
        let keyColumnWidth = max(88, 88 * typeScale)
        return VStack(alignment: .leading, spacing: GanchoTokens.Spacing.md) {
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
                    Text(LocalizedStringKey(section.titleKey))
                        .peekCaps()
                        .accessibilityAddTraits(.isHeader)
                    ForEach(section.rows) { row in
                        shortcutLine(row, keyColumnWidth: keyColumnWidth)
                    }
                }
            }
        }
    }

    private func shortcutLine(
        _ row: PanelShortcutRow, keyColumnWidth: CGFloat
    ) -> some View {
        let label = AppLanguage.localizedString(row.labelKey)
        let spokenValue =
            row.isConfigured
            ? PanelShortcutsCatalog.localizedSpoken(row.keycaps)
            : AppLanguage.localizedString("Not set")
        return HStack(spacing: GanchoTokens.Spacing.xs) {
            Group {
                if row.isConfigured {
                    HStack(spacing: 3) {
                        ForEach(Array(row.keycaps.enumerated()), id: \.offset) { _, cap in
                            KeyCap(cap)
                        }
                    }
                } else {
                    Text("Not set")
                        .panelFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minWidth: keyColumnWidth, alignment: .leading)
            .accessibilityHidden(true)

            Text(LocalizedStringKey(row.labelKey))
                .panelFont(.callout)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityValue(Text(verbatim: spokenValue))
    }

    private static func loadGlobalShortcuts() -> [GlobalShortcutSlot: String] {
        var result: [GlobalShortcutSlot: String] = [:]
        for slot in GlobalShortcutSlot.allCases {
            if let description = KeyboardShortcuts.getShortcut(for: shortcutName(for: slot))?
                .description
            {
                result[slot] = description
            }
        }
        return result
    }

    private static func shortcutName(for slot: GlobalShortcutSlot) -> KeyboardShortcuts.Name {
        switch slot {
        case .togglePanel: .togglePanel
        case .togglePrivateMode: .togglePrivateMode
        case .quickPaste: .quickPaste
        case .cyclicPaste: .cyclicPaste
        case .pasteFromStack: .pasteFromStack
        case .pasteStackSkip: .pasteStackSkip
        case .pasteStackBack: .pasteStackBack
        case .pasteWithLastTransform: .pasteWithLastTransform
        case .copyScreenText: .copyScreenText
        }
    }
}

extension PanelShortcutsCatalog {
    private static let spokenTokenKeys: [SpokenKeyToken: String] = [
        .control: "Control",
        .option: "Option",
        .shift: "Shift",
        .command: "Command",
        .returnKey: "Return",
        .escape: "Escape",
        .tab: "Tab",
        .delete: "Delete",
        .upArrow: "Up Arrow",
        .downArrow: "Down Arrow",
        .leftArrow: "Left Arrow",
        .rightArrow: "Right Arrow",
        .space: "Space",
        .comma: "Comma",
        .plusOrMinus: "Plus or minus",
        .oneThroughNine: "1 through 9"
    ]

    /// Localized VoiceOver description for a keycap sequence (e.g. "Shift-Command-V").
    static func localizedSpoken(_ caps: [String]) -> String {
        spokenDescription(for: caps) { token in
            if case .literal(let value) = token { return value }
            guard let key = spokenTokenKeys[token] else { return "" }
            return AppLanguage.localizedString(key)
        }
    }
}
