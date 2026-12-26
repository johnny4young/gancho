import AppKit
import GanchoAppCore
import GanchoDesign
import SwiftUI

/// Settings scene: a sidebar of sections and the selected section's form.
/// Every control binds straight into the model, so changes apply live — no
/// restart, no Apply button. The sidebar replaced a horizontal pill strip that
/// clipped its last tabs at the fixed width and left every section fighting a
/// 400 pt window.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var tab: SettingsTab = .general
    @State private var showMigrationImporter = false
    @State private var shownRestoreID: UUID?
    @State private var appliedMigrationUITestLaunch = false

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(selection: $tab)
            Divider()
            ZStack {
                VStack(alignment: .leading, spacing: 0) {
                    Text(tab.titleKey)
                        .font(GanchoType.font(.title, size: 34))
                        .accessibilityAddTraits(.isHeader)
                        .padding(.horizontal, GanchoTokens.Spacing.xl)
                        .padding(.top, GanchoTokens.Spacing.lg)
                    selectedTab
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .id(tab)
                .transition(GanchoMotion.replaceUnscaled(reduceMotion: reduceMotion))
            }
            .animation(GanchoMotion.smooth(reduceMotion: reduceMotion), value: tab)
        }
        // Form buttons are neutral; only a dialog's default action is filled.
        .buttonStyle(GanchoButtonStyle(.secondary))
        .frame(width: 760, height: 500)
        // A container, not a plain group: SwiftUI otherwise writes this
        // identifier onto every descendant (the sidebar buttons lost their
        // `settings-tab-<id>` to it).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings")
        .sheet(item: activeSheet) { sheet in
            switch sheet {
            case .migration: MigrationImportView()
            case .restore(let pending):
                BackupRestoreProtectionSheet(
                    inspection: pending.inspection,
                    onConfirm: { model.confirmBackupRestore(from: pending.url, choice: $0) },
                    onCancel: { model.cancelBackupRestore(from: pending.url) }
                )
                .onAppear { shownRestoreID = pending.id }
            }
        }
        .onAppear { showMigrationImporterForUITestIfRequested() }
    }

    /// One presenter for both sheets, so the restore question waits until the
    /// importer closes.
    private var activeSheet: Binding<SettingsSheet?> {
        Binding(
            get: {
                if showMigrationImporter { return .migration }
                return model.backupRestore.pending.map(SettingsSheet.restore)
            },
            set: {
                guard $0 == nil else { return }
                if showMigrationImporter {
                    showMigrationImporter = false
                } else if model.backupRestore.pending?.id == shownRestoreID {
                    // A late dismissal of the importer must not cancel a
                    // question nobody has seen yet.
                    model.backupRestore.cancel()
                }
            })
    }

    @ViewBuilder private var selectedTab: some View {
        switch tab {
        case .general:
            GeneralSettingsTab { showMigrationImporter = true }
        case .capture: CaptureSettingsTab()
        case .retention: RetentionSettingsTab()
        case .privacy: PrivacySettingsTab()
        case .integrations: IntegrationsSettingsTab()
        case .pro: ProSettingsTab()
        case .about: AboutSettingsTab()
        }
    }

    private func showMigrationImporterForUITestIfRequested() {
        #if DEBUG
            guard !appliedMigrationUITestLaunch,
                model.storageIsEphemeral
                    || CommandLine.arguments.contains("-use-temp-durable-store"),
                CommandLine.arguments.contains("-show-migration-importer")
            else { return }
            appliedMigrationUITestLaunch = true
            showMigrationImporter = true
        #endif
    }
}

private enum SettingsSheet: Identifiable {
    case migration
    case restore(BackupRestoreSession.Pending)

    var id: String {
        switch self {
        case .migration: "migration"
        case .restore(let pending): pending.id.uuidString
        }
    }
}

/// A form section under a mono caps header.
struct SettingsSection<Content: View>: View {
    private let title: LocalizedStringKey
    private let content: Content

    init(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        Section {
            content
        } header: {
            Text(title).ganchoCaps()
        }
    }
}

/// The Settings sections. Each one is a sidebar row with a symbol; the
/// selected row takes the selection wash.
private enum SettingsTab: String, CaseIterable, Identifiable {
    case general, capture, retention, privacy, integrations, pro, about

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .general: "General"
        case .capture: "Capture"
        case .retention: "Retention"
        case .privacy: "Privacy"
        case .integrations: "Integrations"
        case .pro: "Pro"
        case .about: "About"
        }
    }

    var symbolName: String {
        switch self {
        case .general: "gearshape"
        case .capture: "doc.on.clipboard"
        case .retention: "clock"
        case .privacy: "lock.shield"
        case .integrations: "puzzlepiece.extension"
        case .pro: "sparkles"
        case .about: "info.circle"
        }
    }
}

private struct SettingsSidebar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast
    @Binding var selection: SettingsTab
    @FocusState private var focusedTab: SettingsTab?
    @FocusState private var isTabListFocused: Bool
    @FocusState private var isPrivacyCardFocused: Bool
    @State private var hoveredTab: SettingsTab?
    @State private var isPrivacyCardHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Plain buttons take keyboard focus only with Keyboard Navigation on,
            // so the list itself is focusable and ↑/↓ move the selection.
            VStack(alignment: .leading, spacing: 2) {
                ForEach(SettingsTab.allCases) { tab in
                    sidebarRow(tab)
                }
            }
            .focusable()
            .focusEffectDisabled()
            .focused($isTabListFocused)
            .onKeyPress(.upArrow) { moveSelection(by: -1) }
            .onKeyPress(.downArrow) { moveSelection(by: 1) }
            Spacer(minLength: 0)
            privacyCenterCard
        }
        // A click does not move AppKit keyboard focus onto a plain button, so
        // the first row kept its ring while another row was selected.
        .onChange(of: selection) { _, newValue in
            if focusedTab != nil { focusedTab = newValue }
        }
        .padding(.horizontal, GanchoTokens.Spacing.sm)
        // The window's title bar is transparent and content-sized, so the
        // traffic lights sit over this column: keep the first row under them.
        .padding(.top, 38)
        .frame(width: 210)
        .frame(maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func moveSelection(by delta: Int) -> KeyPress.Result {
        let tabs = SettingsTab.allCases
        guard let index = tabs.firstIndex(of: selection), tabs.indices.contains(index + delta)
        else { return .ignored }
        selection = tabs[index + delta]
        return .handled
    }

    /// The Privacy Center sits under every pane, where its proofs are one click away.
    private var privacyCenterCard: some View {
        let shape = RoundedRectangle(cornerRadius: GanchoTokens.Radius.md, style: .continuous)
        return Button {
            model.privacyCenterWindow.show(model: model)
        } label: {
            HStack(spacing: GanchoTokens.Spacing.xs) {
                Image(systemName: "lock.shield.fill")
                    .font(.title3)
                    .foregroundStyle(GanchoTokens.Palette.ink2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Privacy Center").font(.callout.weight(.semibold))
                    Text("No content analytics · receipt · agents")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(
                isPrivacyCardHovered
                    ? GanchoTokens.Palette.selectionWash : GanchoTokens.Palette.controlFill,
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    contrast == .increased ? GanchoTokens.Palette.hairline : Color.clear,
                    lineWidth: GanchoTokens.Stroke.hairline
                )
                .allowsHitTesting(false)
            )
            .ganchoFocusRing(isPrivacyCardFocused, cornerRadius: GanchoTokens.Radius.md)
            .contentShape(RoundedRectangle(cornerRadius: GanchoTokens.Radius.md))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isPrivacyCardFocused)
        .onHover { isPrivacyCardHovered = $0 }
        .padding(.bottom, GanchoTokens.Spacing.sm)
        .accessibilityLabel(Text("Privacy Center"))
        .accessibilityHint(Text("No content analytics · receipt · agents"))
        .accessibilityIdentifier("settings-privacy-center-card")
    }

    /// Plain buttons rather than a selectable `List`: the rows stay buttons to
    /// accessibility (the UI suites click `settings-tab-<id>`), and selection
    /// is one state the window owns.
    private func sidebarRow(_ tab: SettingsTab) -> some View {
        let isActive = tab == selection
        let shape = RoundedRectangle(cornerRadius: GanchoTokens.Radius.sm, style: .continuous)
        return Button {
            selection = tab
            isTabListFocused = true
        } label: {
            Label {
                Text(tab.titleKey)
                    .font(.callout.weight(isActive ? .semibold : .regular))
            } icon: {
                Image(systemName: tab.symbolName)
                    .font(.callout)
                    .frame(width: 18)
            }
            .lineLimit(1)
            .padding(.horizontal, GanchoTokens.Spacing.sm)
            .padding(.vertical, GanchoTokens.Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                hoveredTab == tab && !isActive ? GanchoTokens.Palette.controlFill : Color.clear,
                in: shape
            )
            .ganchoTab(selected: isActive, idle: .primary, in: shape)
            .ganchoFocusRing(isTabListFocused && isActive, cornerRadius: GanchoTokens.Radius.sm)
            .overlay(
                shape.strokeBorder(
                    contrast == .increased && hoveredTab == tab && !isActive
                        ? GanchoTokens.Palette.hairline : Color.clear,
                    lineWidth: GanchoTokens.Stroke.hairline
                )
                .allowsHitTesting(false)
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focused($focusedTab, equals: tab)
        .onHover { hoveredTab = $0 ? tab : (hoveredTab == tab ? nil : hoveredTab) }
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityIdentifier("settings-tab-\(tab.rawValue)")
    }
}
