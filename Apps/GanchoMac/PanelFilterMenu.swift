import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// Toolbar trigger button for the panel's custom filter popover. Keeps type,
/// source app, search mode, and save-filter one click or ⌘F away while
/// supporting full rail keyboard focus.
struct PanelFilterMenu: View {
    let search: PanelSearchModel
    let isOpen: Bool
    let isFocused: Bool
    let railScale: CGFloat
    let onToggle: () -> Void

    private var isActive: Bool {
        search.kindFilter != .all || search.selectedSourceAppBundleID != nil
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
    }

    var body: some View {
        Button(action: onToggle) {
            triggerLabel
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(Text("Filter clips (⌘F)"))
        .accessibilityLabel(Text("Filter clips"))
        .accessibilityValue(accessibilityValueText)
        .accessibilityAddTraits(isOpen ? .isSelected : [])
        .accessibilityIdentifier("panel-filter-menu")
    }

    private var triggerLabel: some View {
        HStack(spacing: 5) {
            triggerIcon
            triggerTitle
                .lineLimit(1)
                .truncationMode(.tail)
            Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                .panelFont(size: 9, .medium)
                .foregroundStyle(
                    isActive || isOpen ? GanchoTokens.Palette.ink2 : GanchoTokens.Palette.ink3
                )
                .accessibilityHidden(true)
        }
        .panelFont(.subheadline, isActive || isOpen ? .medium : .regular)
        .padding(.horizontal, 9)
        .frame(height: 24 * railScale)
        .background(
            isActive || isOpen
                ? AnyShapeStyle(GanchoTokens.Palette.selectionWash)
                : AnyShapeStyle(GanchoTokens.Palette.controlFill),
            in: shape
        )
        .foregroundStyle(
            isActive || isOpen ? GanchoTokens.Palette.ink : GanchoTokens.Palette.ink2
        )
        .overlay(
            shape.strokeBorder(
                GanchoTokens.Palette.hairline, lineWidth: GanchoTokens.Stroke.hairline)
        )
        .overlay {
            shape.stroke(
                isFocused ? AnyShapeStyle(GanchoTokens.Palette.ink2) : AnyShapeStyle(.clear),
                lineWidth: GanchoTokens.Stroke.focus
            )
            .padding(-GanchoTokens.Stroke.focus * 1.5)
        }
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
}
