import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// Custom Gancho-styled filter popover anchored under the toolbar trigger.
/// Supports full keyboard navigation (↑↓ rows, ←→ search mode, ↩/Space apply,
/// esc/⌘F close) and matches the panel's graphite surface and typography.
struct PanelFilterPopover: View {
    @Bindable var search: PanelSearchModel
    let scopeCounts: PanelScopeCounts
    let showsMeaning: Bool
    let canSaveFilter: Bool
    let onSaveFilter: () -> Void
    let onClose: () -> Void

    @State private var highlightedIndex = 0
    @FocusState private var popoverFocused: Bool
    @Environment(\.panelTypeScale) private var typeScale

    private var hasActiveFilter: Bool {
        search.kindFilter != .all || search.selectedSourceAppBundleID != nil
    }

    private var canClearFilters: Bool {
        hasActiveFilter || search.searchMode != .fuzzy
    }

    private var modes: [PanelSearchMode] {
        PanelFilterNavigation.modes(showsMeaning: showsMeaning)
    }

    private var entries: [PanelFilterEntry] {
        PanelFilterNavigation.entries(
            sourceAppBundleIDs: search.sourceApps.map(\.bundleID),
            canSaveFilter: canSaveFilter,
            canClearFilters: canClearFilters)
    }

    private var highlightedEntry: PanelFilterEntry? {
        let rows = entries
        return rows.indices.contains(highlightedIndex) ? rows[highlightedIndex] : nil
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: GanchoTokens.Radius.lg, style: .continuous)
        let rows = entries
        VStack(alignment: .leading, spacing: 0) {
            modeSection
            Divider()
            scrollableFilters(rows)
            Divider()
            footer
        }
        .frame(width: 284 * max(1, min(typeScale, 1.15)))
        .background(GanchoTokens.Palette.surface(.panel), in: shape)
        .overlay {
            shape.strokeBorder(
                GanchoTokens.Palette.hairline2, lineWidth: GanchoTokens.Stroke.hairline
            )
            .allowsHitTesting(false)
        }
        .clipShape(shape)
        .ganchoElevation(.overlay, cornerRadius: GanchoTokens.Radius.lg)
        .focusable()
        .focusEffectDisabled()
        .focused($popoverFocused)
        .onKeyPress(.downArrow, phases: [.down, .repeat]) { press in
            guard isUnmodified(press) else { return .ignored }
            highlightedIndex = PanelFilterNavigation.moveHighlight(
                highlightedIndex, by: 1, count: rows.count)
            return .handled
        }
        .onKeyPress(.upArrow, phases: [.down, .repeat]) { press in
            guard isUnmodified(press) else { return .ignored }
            highlightedIndex = PanelFilterNavigation.moveHighlight(
                highlightedIndex, by: -1, count: rows.count)
            return .handled
        }
        .onKeyPress(.leftArrow, phases: [.down, .repeat]) { press in
            guard isUnmodified(press) else { return .ignored }
            guard highlightedEntry == .mode else { return .handled }
            search.searchMode = PanelFilterNavigation.stepMode(
                search.searchMode, by: -1, showsMeaning: showsMeaning)
            return .handled
        }
        .onKeyPress(.rightArrow, phases: [.down, .repeat]) { press in
            guard isUnmodified(press) else { return .ignored }
            guard highlightedEntry == .mode else { return .handled }
            search.searchMode = PanelFilterNavigation.stepMode(
                search.searchMode, by: 1, showsMeaning: showsMeaning)
            return .handled
        }
        .onKeyPress(.return, phases: .down) { press in
            guard isUnmodified(press) else { return .ignored }
            activateHighlighted(in: rows)
            return .handled
        }
        .onKeyPress(.space, phases: .down) { press in
            guard isUnmodified(press) else { return .ignored }
            activateHighlighted(in: rows)
            return .handled
        }
        .onKeyPress(.tab, phases: .down) { _ in .handled }
        .onKeyPress(.escape, phases: .down) { _ in
            closeDeferred()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "fF"), phases: .down) { press in
            guard press.modifiers.intersection([.command, .shift, .option, .control]) == .command
            else {
                return .ignored
            }
            closeDeferred()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "sS"), phases: .down) { press in
            guard canSaveFilter,
                press.modifiers.intersection([.command, .shift, .option, .control])
                    == [.command, .shift]
            else { return .ignored }
            onClose()
            onSaveFilter()
            return .handled
        }
        .onChange(of: rows.count) { _, count in
            if count == 0 {
                highlightedIndex = 0
            } else if highlightedIndex >= count {
                highlightedIndex = count - 1
            }
        }
        .task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            popoverFocused = true
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Filter clips"))
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("panel-filter-popover")
    }

    private func isUnmodified(_ press: KeyPress) -> Bool {
        press.modifiers.isDisjoint(with: [.command, .option, .control])
    }
}

extension PanelFilterPopover {
    // MARK: - Search mode

    private var modeSection: some View {
        let isHighlighted = highlightedEntry == .mode
        return VStack(alignment: .leading, spacing: 6) {
            Text("Search mode")
                .peekCaps()
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 2) {
                ForEach(modes, id: \.self) { mode in
                    modeSegment(mode)
                }
            }
            .padding(2)
            .background(
                GanchoTokens.Palette.controlFill,
                in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.sm + 2, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: GanchoTokens.Radius.sm + 2, style: .continuous)
                    .strokeBorder(
                        isHighlighted
                            ? AnyShapeStyle(GanchoTokens.Palette.ink2)
                            : AnyShapeStyle(GanchoTokens.Palette.hairline),
                        lineWidth: isHighlighted
                            ? GanchoTokens.Stroke.focus : GanchoTokens.Stroke.hairline
                    )
                    .allowsHitTesting(false)
            }
            Text(modeHint(search.searchMode))
                .panelFont(.caption2)
                .foregroundStyle(GanchoTokens.Palette.ink3)
                .lineLimit(1)
        }
        .padding(.horizontal, GanchoTokens.Spacing.sm)
        .padding(.top, GanchoTokens.Spacing.sm)
        .padding(.bottom, 10)
    }

    private func modeSegment(_ mode: PanelSearchMode) -> some View {
        let selected = search.searchMode == mode
        let segmentShape = RoundedRectangle(
            cornerRadius: GanchoTokens.Radius.sm, style: .continuous)
        return Button {
            search.searchMode = mode
            closeDeferred()
        } label: {
            Text(mode.title)
                .panelFont(.caption, selected ? .medium : .regular)
                .foregroundStyle(selected ? GanchoTokens.Palette.ink : GanchoTokens.Palette.ink2)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 24 * typeScale)
                .background(
                    selected
                        ? AnyShapeStyle(GanchoTokens.Palette.surface(.card))
                        : AnyShapeStyle(.clear),
                    in: segmentShape
                )
                .overlay {
                    if selected {
                        segmentShape.strokeBorder(
                            GanchoTokens.Palette.hairline,
                            lineWidth: GanchoTokens.Stroke.hairline
                        )
                        .allowsHitTesting(false)
                    }
                }
                .contentShape(segmentShape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(selected ? Text("Selected") : Text("Not selected"))
        .accessibilityIdentifier("search-mode-\(mode.rawValue)")
    }

    private func modeHint(_ mode: PanelSearchMode) -> LocalizedStringKey {
        switch mode {
        case .fuzzy: "Matches typos and partial words"
        case .exact: "Matches exact words as typed"
        case .regex: "Regular expression pattern"
        case .meaning: "Finds clips by meaning on your Mac"
        }
    }

    // MARK: - Type & App rows

    private func scrollableFilters(_ rows: [PanelFilterEntry]) -> some View {
        let perKind = scopeCounts.kinds(in: search.selectedBoardID)
        let current = highlightedEntry
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    sectionHeader(Text("Type"))
                    ForEach(ClipKindFilter.allCases) { filter in
                        let entry = PanelFilterEntry.kind(filter)
                        typeRow(
                            filter, count: perKind.map(filter.count(in:)),
                            isHighlighted: current == entry
                        )
                        .id(entry.id)
                    }
                    if !search.sourceApps.isEmpty {
                        Divider()
                            .padding(.vertical, 6)
                            .padding(.horizontal, GanchoTokens.Spacing.xs)
                        sectionHeader(Text("App"))
                        allAppsRow(isHighlighted: current == .sourceApp(nil))
                            .id(PanelFilterEntry.sourceApp(nil).id)
                        ForEach(search.sourceApps) { app in
                            let entry = PanelFilterEntry.sourceApp(app.bundleID)
                            sourceAppRow(app, isHighlighted: current == entry)
                                .id(entry.id)
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }
            .frame(maxHeight: 280)
            .onChange(of: highlightedIndex) { _, index in
                guard rows.indices.contains(index) else { return }
                proxy.scrollTo(rows[index].id)
            }
        }
    }

    private func sectionHeader(_ title: Text) -> some View {
        title
            .peekCaps()
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, GanchoTokens.Spacing.xs)
            .padding(.top, 2)
            .padding(.bottom, 4)
    }

    private func typeRow(
        _ filter: ClipKindFilter, count: Int?, isHighlighted: Bool
    ) -> some View {
        let selected = search.kindFilter == filter
        let title = filter == .all ? LocalizedStringKey("All types") : filter.title
        return FilterPopoverRow(
            isSelected: selected, isHighlighted: isHighlighted, count: count,
            identifier: "filter-\(filter.rawValue)",
            action: {
                search.kindFilter = filter
                search.selectedIndex = 0
                closeDeferred()
            },
            icon: {
                Image(systemName: filter.symbolName)
                    .panelFont(size: 12, .regular)
                    .foregroundStyle(
                        selected ? GanchoTokens.Palette.ink : GanchoTokens.Palette.ink2)
            },
            title: { Text(title) }
        )
    }

    private func allAppsRow(isHighlighted: Bool) -> some View {
        let selected = search.selectedSourceAppBundleID == nil
        return FilterPopoverRow(
            isSelected: selected, isHighlighted: isHighlighted, count: nil,
            identifier: "source-app-all",
            action: {
                search.selectedSourceAppBundleID = nil
                search.selectedIndex = 0
                closeDeferred()
            },
            icon: {
                Image(systemName: "app.dashed")
                    .panelFont(size: 12, .regular)
                    .foregroundStyle(
                        selected ? GanchoTokens.Palette.ink : GanchoTokens.Palette.ink2)
            },
            title: { Text("All apps") }
        )
    }

    private func sourceAppRow(
        _ app: ClipSourceApp, isHighlighted: Bool
    ) -> some View {
        let selected = search.selectedSourceAppBundleID == app.bundleID
        return FilterPopoverRow(
            isSelected: selected, isHighlighted: isHighlighted, count: app.clipCount,
            identifier: "source-app-\(app.bundleID)",
            action: {
                search.selectedSourceAppBundleID = app.bundleID
                search.selectedIndex = 0
                closeDeferred()
            },
            icon: {
                if let icon = SourceApp.icon(forBundleID: app.bundleID) {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 15, height: 15)
                        .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                } else {
                    Image(systemName: "app.dashed")
                        .panelFont(size: 12, .regular)
                        .foregroundStyle(GanchoTokens.Palette.ink2)
                }
            },
            title: { Text(verbatim: SourceApp.displayName(forBundleID: app.bundleID)) }
        )
    }

    // MARK: - Footer

    private var footer: some View {
        let current = highlightedEntry
        let saveHighlighted = current == .saveFilter
        let clearHighlighted = current == .clearFilters
        let buttonShape = RoundedRectangle(cornerRadius: GanchoTokens.Radius.sm, style: .continuous)
        return HStack(spacing: GanchoTokens.Spacing.xs) {
            Button {
                onClose()
                onSaveFilter()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .panelFont(size: 12, .regular)
                        .foregroundStyle(GanchoTokens.Palette.ink2)
                    Text("Save filter")
                        .panelFont(.caption, .regular)
                        .foregroundStyle(GanchoTokens.Palette.ink)
                    KeyCap("⇧⌘S", size: .compact).accessibilityHidden(true)
                }
                .padding(.horizontal, 6)
                .frame(height: 26 * typeScale)
                .background(
                    saveHighlighted
                        ? AnyShapeStyle(GanchoTokens.Palette.selectionWash)
                        : AnyShapeStyle(.clear),
                    in: buttonShape
                )
                .contentShape(buttonShape)
            }
            .buttonStyle(.plain)
            .disabled(!canSaveFilter)
            .accessibilityIdentifier("filter-save")

            Spacer(minLength: 0)

            if canClearFilters {
                Button {
                    search.kindFilter = .all
                    search.selectedSourceAppBundleID = nil
                    search.searchMode = .fuzzy
                    search.selectedIndex = 0
                    closeDeferred()
                } label: {
                    Text("Clear")
                        .panelFont(.caption, .regular)
                        .foregroundStyle(GanchoTokens.Palette.ink2)
                        .padding(.horizontal, 8)
                        .frame(height: 26 * typeScale)
                        .background(
                            clearHighlighted
                                ? AnyShapeStyle(GanchoTokens.Palette.selectionWash)
                                : AnyShapeStyle(.clear),
                            in: buttonShape
                        )
                        .contentShape(buttonShape)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("filter-menu-clear")
            }
        }
        .padding(.horizontal, GanchoTokens.Spacing.xs)
        .padding(.vertical, 6)
        .background(GanchoTokens.Palette.controlFill.opacity(0.55))
    }

    // MARK: - Actions

    private func activateHighlighted(in rows: [PanelFilterEntry]) {
        guard rows.indices.contains(highlightedIndex) else { return }
        switch rows[highlightedIndex] {
        case .mode:
            closeDeferred()
        case .kind(let filter):
            search.kindFilter = filter
            search.selectedIndex = 0
            closeDeferred()
        case .sourceApp(let bundleID):
            search.selectedSourceAppBundleID = bundleID
            search.selectedIndex = 0
            closeDeferred()
        case .saveFilter:
            onClose()
            onSaveFilter()
        case .clearFilters:
            search.kindFilter = .all
            search.selectedSourceAppBundleID = nil
            search.searchMode = .fuzzy
            search.selectedIndex = 0
            closeDeferred()
        }
    }

    /// Close on the next actor turn so Escape never leaks to hide the panel.
    private func closeDeferred() {
        Task { @MainActor in
            await Task.yield()
            onClose()
        }
    }
}

private struct FilterPopoverRow<Icon: View, Title: View>: View {
    let isSelected: Bool
    let isHighlighted: Bool
    let count: Int?
    let identifier: String
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder let title: () -> Title
    @Environment(\.panelTypeScale) private var typeScale

    var body: some View {
        let rowShape = RoundedRectangle(cornerRadius: GanchoTokens.Radius.sm, style: .continuous)
        Button(action: action) {
            HStack(spacing: 8) {
                icon()
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
                title()
                    .panelFont(.callout, .regular)
                    .foregroundStyle(GanchoTokens.Palette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: GanchoTokens.Spacing.xs)
                if let count {
                    Text(verbatim: "\(count)")
                        .panelFont(size: 11, design: .monospaced)
                        .foregroundStyle(GanchoTokens.Palette.ink3)
                        .fixedSize()
                }
                Image(systemName: "checkmark")
                    .panelFont(size: 11, .medium)
                    .foregroundStyle(isSelected ? GanchoTokens.Palette.ink : .clear)
                    .frame(width: 13)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, GanchoTokens.Spacing.xs)
            .frame(height: 28 * typeScale)
            .background(
                isHighlighted
                    ? AnyShapeStyle(GanchoTokens.Palette.selectionWash)
                    : AnyShapeStyle(.clear),
                in: rowShape
            )
            .contentShape(rowShape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityValue(isSelected ? Text("Selected") : Text("Not selected"))
        .accessibilityIdentifier(identifier)
    }
}
