import GanchoKit
import SwiftUI

extension ClipCard {
    /// Single-line high-density row layout: leading tile, one-line preview,
    /// subtle source/status metadata, and compact shortcut cap.
    var compactBody: some View {
        HStack(spacing: GanchoTokens.Spacing.xs) {
            leadingTile
                .accessibilityHidden(true)
            compactPreview
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
            compactTrailingMeta
        }
        .frame(minHeight: compactContentHeight)
        #if os(macOS)
            .padding(.vertical, 1)
            .padding(.horizontal, GanchoTokens.Spacing.xs)
        #endif
    }

    private var compactHeadline: some View {
        headlineView(textStyle: .callout)
            .lineLimit(1)
            .foregroundStyle(GanchoTokens.Palette.ink)
    }

    @ViewBuilder private var compactPreview: some View {
        if masking == .hidden {
            let widths = Redaction.widths(seed: Redaction.seed(for: item.id))
            RedactionBar(width: widths.headline)
                .frame(height: compactContentHeight, alignment: .leading)
        } else if masking == .storedMask {
            HStack(spacing: 6) {
                compactHeadline
                Text(item.kind.cardName)
                    .panelFont(.caption)
                    .foregroundStyle(GanchoTokens.Palette.ink3)
                    .lineLimit(1)
            }
        } else if !content.details.isEmpty {
            // The details truncate first so the clip itself stays readable.
            HStack(spacing: 4) {
                compactHeadline
                    .layoutPriority(1)
                Text(verbatim: "·")
                    .panelFont(.caption)
                    .foregroundStyle(GanchoTokens.Palette.ink3)
                descriptionLine(timeLeft: nil, style: .caption)
            }
        } else {
            compactHeadline
        }
    }

    private var compactTrailingMeta: some View {
        HStack(spacing: 5) {
            if masking != .hidden {
                if let countdown {
                    TimelineView(.periodic(from: countdown.deadline, by: 1)) { context in
                        if countdown.isRunning(at: context.date) {
                            Text(verbatim: countdown.clock(at: context.date))
                                .panelFont(.caption2, digits: true)
                                .foregroundStyle(GanchoTokens.Palette.ink3)
                                .fixedSize()
                        }
                    }
                } else {
                    expiryCountdownView
                        .fixedSize()
                }
            }
            if foreignDevice != nil {
                Image(systemName: "desktopcomputer")
                    .panelFont(.caption2)
                    .foregroundStyle(GanchoTokens.Palette.ink3)
                    .accessibilityHidden(true)
            } else if item.tags.contains("universal-clipboard") {
                Image(systemName: "icloud.and.arrow.down")
                    .panelFont(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text("From another device"))
            }
            if item.isPinned {
                Image(systemName: "pin.fill")
                    .panelFont(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text("Pinned"))
                    .transition(.scale.combined(with: .opacity))
            }
            compactSourceAndAge
            ClipShortcutBadge(
                number: shortcutNumber,
                isSelected: isSelected && isSelectionAnchor && marksReturn,
                size: .compact)
        }
        .animation(GanchoMotion.quick(reduceMotion: reduceMotion), value: item.isPinned)
    }

    @ViewBuilder private var compactSourceAndAge: some View {
        if masking != .hidden, showsSourceAndTime {
            HStack(spacing: 4) {
                if let bundleID = item.sourceAppBundleID, !bundleID.isEmpty {
                    compactSourceBadge(for: bundleID)
                }
                TimelineView(.everyMinute) { context in
                    Text(
                        verbatim: Self.shortAge(
                            since: item.createdAt, now: context.date, locale: locale))
                }
                .panelFont(.caption2, digits: true)
                .foregroundStyle(GanchoTokens.Palette.ink3)
                .fixedSize()
            }
        }
    }

    @ViewBuilder
    private func compactSourceBadge(for bundleID: String) -> some View {
        #if canImport(AppKit)
            if let icon = SourceApp.icon(forBundleID: bundleID) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 12 * typeScale, height: 12 * typeScale)
                    .accessibilityHidden(true)
            } else {
                compactSourceFallbackName(for: bundleID)
            }
        #else
            compactSourceFallbackName(for: bundleID)
        #endif
    }

    private func compactSourceFallbackName(for bundleID: String) -> some View {
        CompactWidthCapLayout(maxWidth: 72 * typeScale) {
            Text(SourceApp.fallbackName(forBundleID: bundleID))
                .panelFont(.caption2)
                .foregroundStyle(GanchoTokens.Palette.ink3)
                .lineLimit(1)
        }
    }
}

/// Caps a child's width without expanding to `maxWidth` when the child is narrower.
private struct CompactWidthCapLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let limit = min(proposal.width ?? maxWidth, maxWidth)
        let measured = subview.sizeThatFits(
            ProposedViewSize(width: limit, height: proposal.height))
        return CGSize(width: min(measured.width, limit), height: measured.height)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: bounds.origin,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}
