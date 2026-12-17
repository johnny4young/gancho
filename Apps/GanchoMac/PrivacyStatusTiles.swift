import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// Settings › Privacy opens with four answers: is it capturing, is it
/// encrypted, what did it refuse this week, and does it sync.
struct PrivacyStatusTiles: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast
    let overview: PrivacyOverview

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            captureTile
            encryptionTile
            tile(
                id: "privacy-status-skipped", symbol: "checkmark.shield",
                ink: .primary,
                value: Text("\(overview.protectedSkipsThisWeek) skipped this week"),
                detail: Text("protected copies · never stored"))
            syncTile
        }
    }

    private var chip: PanelCaptureChip { model.captureChip(frontApp: nil) }

    private var captureTile: some View {
        let size = overview.bytesOnDisk.formatted(.byteCount(style: .file))
        return tile(
            id: "privacy-status-capturing", dot: dotColor, ring: privateModeRing, ink: .primary,
            value: MenuBarMenu.stateTitleText(chip),
            detail: model.storageIsEphemeral
                ? Text("\(overview.clips) clips · not saved")
                : Text("\(overview.clips) clips · \(size) on this Mac"))
    }

    private var dotColor: AnyShapeStyle? {
        switch chip {
        case .capturing: AnyShapeStyle(GanchoTokens.Palette.ink)
        case .privateMode: nil
        case .paused: AnyShapeStyle(GanchoTokens.Palette.ink3)
        case .denied: AnyShapeStyle(GanchoTokens.Palette.danger)
        case .waitingForConsent: AnyShapeStyle(GanchoTokens.Palette.warningInk)
        }
    }

    /// Private Mode shows its time left as a ring, not a colour.
    private var privateModeRing: ModeRing? {
        guard case .privateMode(let end) = chip else { return nil }
        return ModeRing(Countdown(from: model.preferences.privateModeStartedAt, until: end))
    }

    @ViewBuilder private var encryptionTile: some View {
        if model.storageIsEphemeral {
            tile(
                id: "privacy-status-encrypted", symbol: "externaldrive.badge.exclamationmark",
                ink: GanchoTokens.Palette.danger, value: Text("Not saved to disk"),
                detail: Text("A temporary store, cleared on quit"))
        } else if overview.encryption == nil {
            tile(
                id: "privacy-status-encrypted", symbol: "lock",
                ink: GanchoTokens.Palette.ink3, value: Text("Checking encryption…"),
                detail: Text("SQLCipher · key in your Keychain"))
        } else if overview.encryption?.isVerified == false {
            tile(
                id: "privacy-status-encrypted", symbol: "lock.open",
                ink: GanchoTokens.Palette.danger, value: Text("Not encrypted"),
                detail: Text("Open the Privacy Center to verify"))
        } else {
            tile(
                id: "privacy-status-encrypted", symbol: "lock",
                ink: GanchoTokens.Palette.ink2, value: Text("Encrypted at rest"),
                detail: Text("SQLCipher · key in your Keychain"))
        }
    }

    private var syncTile: some View {
        tile(
            id: "privacy-status-sync", symbol: "icloud", ink: syncInk, value: syncValue,
            detail: syncDetail)
    }

    private var syncValue: Text {
        switch model.syncStatus {
        case .idle: Text("Sync off")
        case .syncing: Text("Syncing")
        case .upToDate: Text("Synced")
        case .pending(let count): Text("\(count) waiting to sync")
        case .paused: Text("Sync paused")
        case .failed: Text("Sync failed")
        }
    }

    private var syncDetail: Text {
        switch model.syncStatus {
        case .idle: Text("iCloud private database · Pro")
        case .upToDate(let date?): Text("\(Text(date, style: .relative)) ago")
        case .paused(let cause), .failed(let cause): Text(SyncStatusView.causeText(cause))
        case .syncing, .upToDate, .pending: Text("iCloud private database")
        }
    }

    private var syncInk: AnyShapeStyle {
        switch model.syncStatus {
        case .idle: AnyShapeStyle(.secondary)
        case .syncing, .pending: AnyShapeStyle(.primary)
        case .upToDate, .paused: AnyShapeStyle(GanchoTokens.Palette.ink2)
        case .failed: AnyShapeStyle(GanchoTokens.Palette.danger)
        }
    }

    private func tile(
        id: String, symbol: String? = nil, dot: AnyShapeStyle? = nil, ring: ModeRing? = nil,
        ink: some ShapeStyle, value: Text, detail: Text
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if let dot {
                    Circle().fill(dot).frame(width: 8, height: 8).accessibilityHidden(true)
                }
                if let ring { ring.frame(width: 11, height: 11).accessibilityHidden(true) }
                if let symbol {
                    Image(systemName: symbol).font(.caption.weight(.semibold))
                        .accessibilityHidden(true)
                }
                value.font(.callout.weight(.bold)).lineLimit(2)
            }
            .foregroundStyle(ink)
            detail.font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.background, in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.md))
        .overlay(
            RoundedRectangle(cornerRadius: GanchoTokens.Radius.md)
                .strokeBorder(
                    contrast == .increased
                        ? GanchoTokens.Palette.hairline2 : GanchoTokens.Palette.hairline,
                    lineWidth: GanchoTokens.Stroke.hairline
                )
                .allowsHitTesting(false)
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }
}
