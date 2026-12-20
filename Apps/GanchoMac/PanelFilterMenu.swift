import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// Single toolbar filter dropdown replacing the old multi-icon filter, app,
/// density, and save-filter cluster. Keeps type, source app, search mode, and
/// save-filter one click away while freeing the board rail.
struct PanelFilterMenu: View {
    @Bindable var search: PanelSearchModel
    let scopeCounts: PanelScopeCounts
    let showsMeaning: Bool
    let canSaveFilter: Bool
    let railScale: CGFloat
    let onSaveFilter: () -> Void

    private var isActive: Bool {
        search.kindFilter != .all || search.selectedSourceAppBundleID != nil
    }

    private var modes: [PanelSearchMode] {
        let base: [PanelSearchMode] = [.fuzzy, .exact, .regex]
        return showsMeaning ? base + [.meaning] : base
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
    }

    var body: some View {
        Menu {
            typeItems
            if !search.sourceApps.isEmpty {
                Divider()
                sourceAppItems
            }
            Divider()
            searchModeItems
            Divider()
            Button {
                onSaveFilter()
            } label: {
                Label("Save filter", systemImage: "line.3.horizontal.decrease.circle")
            }
            .disabled(!canSaveFilter)
            .accessibilityIdentifier("filter-save")

            if isActive || search.searchMode != .fuzzy {
                Button {
                    search.kindFilter = .all
                    search.selectedSourceAppBundleID = nil
                    search.searchMode = .fuzzy
                    search.selectedIndex = 0
                } label: {
                    Label("Clear filters", systemImage: "xmark.circle")
                }
                .accessibilityIdentifier("filter-menu-clear")
            }
        } label: {
            triggerLabel
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(Text("Filter clips"))
        .accessibilityLabel(Text("Filter clips"))
        .accessibilityValue(accessibilityValueText)
        .accessibilityIdentifier("panel-filter-menu")
    }

    private var triggerLabel: some View {
        HStack(spacing: 5) {
            triggerIcon
            triggerTitle
                .lineLimit(1)
                .truncationMode(.tail)
            Image(systemName: "chevron.down")
                .panelFont(size: 9, .semibold)
                .foregroundStyle(isActive ? GanchoTokens.Palette.ink2 : GanchoTokens.Palette.ink3)
                .accessibilityHidden(true)
        }
        .panelFont(.subheadline, isActive ? .semibold : .regular)
        .padding(.horizontal, 9)
        .frame(height: 24 * railScale)
        .background(
            isActive
                ? AnyShapeStyle(GanchoTokens.Palette.selectionWash)
                : AnyShapeStyle(GanchoTokens.Palette.controlFill),
            in: shape
        )
        .foregroundStyle(isActive ? GanchoTokens.Palette.ink : GanchoTokens.Palette.ink2)
        .overlay(
            shape.strokeBorder(
                GanchoTokens.Palette.hairline, lineWidth: GanchoTokens.Stroke.hairline)
        )
        .contentShape(shape)
    }

    @ViewBuilder private var triggerIcon: some View {
        if let bundleID = search.selectedSourceAppBundleID {
            if let icon = SourceApp.icon(forBundleID: bundleID) {
                Image(nsImage: icon).resizable().frame(width: 13, height: 13)
            } else {
                Image(systemName: "app.dashed")
            }
        } else if search.kindFilter != .all {
            Image(systemName: search.kindFilter.symbolName)
        }
    }

    @ViewBuilder private var triggerTitle: some View {
        if search.kindFilter != .all {
            Text(search.kindFilter.title)
        } else if let bundleID = search.selectedSourceAppBundleID {
            Text(verbatim: SourceApp.displayName(forBundleID: bundleID))
                .frame(maxWidth: 110, alignment: .leading)
        } else {
            Text("All types")
        }
    }

    private var accessibilityValueText: Text {
        if search.kindFilter != .all, let bundleID = search.selectedSourceAppBundleID {
            return Text(
                "\(Text(search.kindFilter.title)) · \(SourceApp.displayName(forBundleID: bundleID))"
            )
        }
        if search.kindFilter != .all {
            return Text(search.kindFilter.title)
        }
        if let bundleID = search.selectedSourceAppBundleID {
            return Text(verbatim: SourceApp.displayName(forBundleID: bundleID))
        }
        return Text("All types")
    }

    // Toggles become native checkmarked menu items; a custom HStack label
    // collapses to one image and one title, dropping a trailing checkmark.
    private func choice<Value: Equatable>(
        _ value: Value, of current: Value, select: @escaping (Value) -> Void
    ) -> Binding<Bool> {
        Binding(get: { current == value }, set: { if $0 { select(value) } })
    }

    @ViewBuilder private var typeItems: some View {
        let perKind = scopeCounts.kinds(in: search.selectedBoardID)
        ForEach(ClipKindFilter.allCases) { filter in
            let title = Text(filter == .all ? LocalizedStringKey("All types") : filter.title)
            Toggle(
                isOn: choice(filter, of: search.kindFilter) {
                    search.kindFilter = $0
                    search.selectedIndex = 0
                }
            ) {
                Label {
                    if let count = perKind.map(filter.count(in:)) {
                        Text("\(title) · \(count)")
                    } else {
                        title
                    }
                } icon: {
                    Image(systemName: filter.symbolName)
                }
            }
            .accessibilityIdentifier("filter-\(filter.rawValue)")
        }
    }

    @ViewBuilder private var sourceAppItems: some View {
        let selected = search.selectedSourceAppBundleID
        Toggle(isOn: choice(nil, of: selected) { search.selectedSourceAppBundleID = $0 }) {
            Label("All apps", systemImage: "app.dashed")
        }
        .accessibilityIdentifier("source-app-all")
        ForEach(search.sourceApps) { app in
            Toggle(
                isOn: choice(app.bundleID, of: selected) { search.selectedSourceAppBundleID = $0 }
            ) {
                Text("\(SourceApp.displayName(forBundleID: app.bundleID)) · \(app.clipCount)")
            }
            .accessibilityIdentifier("source-app-\(app.bundleID)")
        }
    }

    @ViewBuilder private var searchModeItems: some View {
        ForEach(modes, id: \.self) { mode in
            Toggle(isOn: choice(mode, of: search.searchMode) { search.searchMode = $0 }) {
                Text(mode.title)
            }
            .accessibilityIdentifier("search-mode-\(mode.rawValue)")
        }
    }
}
