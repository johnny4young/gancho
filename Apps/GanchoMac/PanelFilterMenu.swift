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

    @ViewBuilder private var typeItems: some View {
        let perKind = scopeCounts.kinds(in: search.selectedBoardID)
        ForEach(ClipKindFilter.allCases) { filter in
            let isSelected = search.kindFilter == filter
            let count = perKind.map(filter.count(in:))
            Button {
                search.kindFilter = filter
                search.selectedIndex = 0
            } label: {
                HStack {
                    Image(systemName: filter.symbolName)
                    Text(filter == .all ? LocalizedStringKey("All types") : filter.title)
                    Spacer()
                    if let count {
                        Text(verbatim: "\(count)")
                    }
                    if isSelected {
                        Image(systemName: "checkmark")
                    }
                }
            }
            .accessibilityIdentifier("filter-\(filter.rawValue)")
        }
    }

    @ViewBuilder private var sourceAppItems: some View {
        let selectedBundleID = search.selectedSourceAppBundleID
        Button {
            search.selectedSourceAppBundleID = nil
        } label: {
            HStack {
                Image(systemName: "app.dashed")
                Text("All apps")
                Spacer()
                if selectedBundleID == nil {
                    Image(systemName: "checkmark")
                }
            }
        }
        .accessibilityIdentifier("source-app-all")
        ForEach(search.sourceApps) { app in
            Button {
                search.selectedSourceAppBundleID = app.bundleID
            } label: {
                HStack {
                    Text(verbatim: SourceApp.displayName(forBundleID: app.bundleID))
                    Spacer()
                    Text(verbatim: "\(app.clipCount)")
                    if selectedBundleID == app.bundleID {
                        Image(systemName: "checkmark")
                    }
                }
            }
            .accessibilityIdentifier("source-app-\(app.bundleID)")
        }
    }

    @ViewBuilder private var searchModeItems: some View {
        ForEach(modes, id: \.self) { mode in
            let isSelected = search.searchMode == mode
            Button {
                search.searchMode = mode
            } label: {
                HStack {
                    Text(mode.title)
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark")
                    }
                }
            }
            .accessibilityIdentifier("search-mode-\(mode.rawValue)")
        }
    }
}
