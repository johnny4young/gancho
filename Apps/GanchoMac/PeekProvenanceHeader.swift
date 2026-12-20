import AppKit
import GanchoDesign
import GanchoKit
import SwiftUI

/// Re-reads the sync fact when the selection or the engine's status changes.
struct PeekSyncStateKey: Equatable {
    let id: UUID
    let status: SyncStatus
}

/// Compact Gancho-styled key-value Information block shown below the Peek
/// preview: Source (with local app icon), Type, Copied, Length / Dimensions,
/// Boards, Sync, and Expiry. Masked clips disclose only Type and Expiry;
/// hidden-preview mode discloses only Type ("Kind only").
struct PeekProvenanceHeader: View {
    enum Disclosure {
        case full, masked, kindOnly
    }

    let item: ClipItem
    /// Counted by the peek once per body change, never per render.
    let textCounts: ClipPeekMetrics.TextCounts?
    let boards: [Pinboard]
    let syncState: ClipUploadState?
    let disclosure: Disclosure
    /// Off when the peek's own countdown already shows the expiry.
    var showsExpiry = true

    @Environment(\.panelTypeScale) private var typeScale
    /// A label that changes while a context menu is open re-lays out the panel
    /// and closes the submenu, so the labels hold this date until it ends.
    @State private var menuTrackingDepth = 0
    @State private var frozenMenuDate: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
            Rectangle()
                .fill(GanchoTokens.Palette.hairline)
                .frame(height: GanchoTokens.Stroke.hairline)
                .padding(.top, GanchoTokens.Spacing.xxs)

            Text("Information")
                .panelFont(.caption, .semibold)
                .foregroundStyle(GanchoTokens.Palette.ink3)

            VStack(alignment: .leading, spacing: 6) {
                if disclosure == .full, let bundleID = item.sourceAppBundleID {
                    infoRow("Source") {
                        HStack(spacing: 5) {
                            if let icon = SourceApp.icon(forBundleID: bundleID) {
                                Image(nsImage: icon)
                                    .resizable()
                                    .interpolation(.high)
                                    .frame(width: 13 * typeScale, height: 13 * typeScale)
                                    .clipShape(
                                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    )
                                    .accessibilityHidden(true)
                            }
                            Text(verbatim: SourceApp.displayName(forBundleID: bundleID))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("peek-source-app")
                    }
                }

                infoRow("Type") {
                    HStack(spacing: 5) {
                        Text(item.kind.cardName)
                            .accessibilityIdentifier("peek-kind")
                        if disclosure == .kindOnly {
                            Text(verbatim: "·")
                                .foregroundStyle(GanchoTokens.Palette.ink3)
                                .accessibilityHidden(true)
                            Text("Kind only")
                                .foregroundStyle(GanchoTokens.Palette.ink3)
                                .accessibilityIdentifier("peek-kind-only")
                        }
                    }
                }

                if disclosure == .full {
                    infoRow("Copied") {
                        ageText
                            .accessibilityIdentifier("peek-age")
                    }

                    if let dimensions = ClipPeekMetrics.imageDimensions(for: item) {
                        infoRow("Dimensions") {
                            Text(verbatim: dimensions)
                                .panelFont(.caption, .medium, digits: true)
                                .accessibilityIdentifier("peek-dimensions")
                        }
                    } else if let counts = textCounts {
                        infoRow("Length") {
                            lengthValue(counts)
                                .accessibilityIdentifier("peek-length")
                        }
                    }

                    if !boards.isEmpty {
                        infoRow(boards.count == 1 ? "Board" : "Boards", labelID: "peek-boards") {
                            HStack(spacing: 8) {
                                ForEach(boards) { board in
                                    HStack(spacing: 4) {
                                        BoardIdentityMark(board: board, size: 10)
                                        board.displayTitle.lineLimit(1)
                                    }
                                    .accessibilityElement(children: .combine)
                                    .accessibilityIdentifier("peek-board-\(board.id.uuidString)")
                                }
                            }
                        }
                    }

                    if let syncState {
                        infoRow("Sync") {
                            syncStateText(syncState)
                                .accessibilityIdentifier("peek-sync-state")
                        }
                    }
                }

                if disclosure != .kindOnly, showsExpiry, let expiresAt = item.expiresAt {
                    infoRow("Expires") {
                        expiryText(expiresAt)
                            .foregroundStyle(GanchoTokens.Palette.warningInk)
                            .accessibilityIdentifier("peek-expiry")
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("peek-provenance")
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) {
            _ in
            if menuTrackingDepth == 0 {
                frozenMenuDate = Date()
            }
            menuTrackingDepth += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) {
            _ in
            menuTrackingDepth = max(0, menuTrackingDepth - 1)
            if menuTrackingDepth == 0 {
                frozenMenuDate = nil
            }
        }
    }

    private func infoRow<Value: View>(
        _ label: LocalizedStringKey,
        labelID: String? = nil,
        @ViewBuilder value: () -> Value
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: GanchoTokens.Spacing.sm) {
            if let labelID {
                Text(label)
                    .panelFont(.caption)
                    .foregroundStyle(GanchoTokens.Palette.ink3)
                    .accessibilityIdentifier(labelID)
            } else {
                Text(label)
                    .panelFont(.caption)
                    .foregroundStyle(GanchoTokens.Palette.ink3)
            }
            Spacer(minLength: GanchoTokens.Spacing.sm)
            value()
                .panelFont(.caption, .medium)
                .foregroundStyle(GanchoTokens.Palette.ink2)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func lengthValue(_ counts: ClipPeekMetrics.TextCounts) -> some View {
        if counts.lines > 1 {
            HStack(spacing: 4) {
                Text("\(counts.characters) characters")
                Text(verbatim: "·")
                    .foregroundStyle(GanchoTokens.Palette.ink3)
                    .accessibilityHidden(true)
                Text("\(counts.lines) lines")
            }
        } else {
            Text("\(counts.characters) characters")
        }
    }

    private func syncStateText(_ state: ClipUploadState) -> Text {
        switch state {
        case .synced: Text("Synced")
        case .waiting: Text("Waiting to sync")
        case .localOnly: Text("Too large to sync")
        }
    }

    private func expiryText(_ expiresAt: Date) -> Text {
        expiresAt <= frozenMenuDate ?? .now
            ? Text("Expired") : relativeText(to: expiresAt)
    }

    private var ageText: Text {
        item.createdAt > frozenMenuDate ?? .now
            ? Text(item.createdAt, format: .dateTime.day().month().year())
            : relativeText(to: item.createdAt)
    }

    /// Reads "now" for the first minute, like `ClipCard`, instead of ticking
    /// every second, and holds still while a menu is open.
    private func relativeText(to date: Date) -> Text {
        let style = SystemFormatStyle.DateReference(to: date, maxFieldCount: 1)
        guard let frozenMenuDate else { return Text(.currentDate, format: style) }
        return Text(frozenMenuDate.formatted(style))
    }
}

extension View {
    /// The peek's captions and part labels: small mono capitals, letter-spaced.
    func peekCaps(size: CGFloat = PanelTextStyle.minimumBaseSize) -> some View {
        let clamped = max(PanelTextStyle.minimumBaseSize, size)
        return panelFont(size: clamped, .medium, design: .monospaced)
            .tracking(clamped * 0.09)
            .textCase(.uppercase)
            .foregroundStyle(GanchoTokens.Palette.ink3)
    }
}
