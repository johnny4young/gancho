import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

struct MigrationImportHeader: View {
    var body: some View {
        HStack(spacing: GanchoTokens.Spacing.sm) {
            Image(systemName: "arrow.down.doc.fill")
                .font(.title2)
                .foregroundStyle(GanchoTokens.Palette.ink2)
                .frame(width: 38, height: 38)
                .background(
                    GanchoTokens.Palette.controlFill,
                    in: RoundedRectangle(cornerRadius: 10)
                )
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Import clipboard history")
                    .panelFont(.headline)
                Text("Preview first. Nothing changes until you approve the import.")
                    .panelFont(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(GanchoTokens.Spacing.md)
    }
}

struct MigrationImportSourceChoice: View {
    let chooseMaccy: () -> Void
    let chooseCSV: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.md) {
            Text("Choose a source")
                .panelFont(size: 22, design: .serif)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: GanchoTokens.Spacing.sm) {
                sourceButton(
                    title: "Maccy database",
                    detail: "Choose Maccy’s Storage.sqlite file.",
                    symbol: "externaldrive.fill",
                    identifier: "migration-select-maccy",
                    action: chooseMaccy)
                sourceButton(
                    title: "CSV file",
                    detail: "Requires text; title and pinned are optional.",
                    symbol: "tablecells.fill",
                    identifier: "migration-select-csv",
                    action: chooseCSV)
            }
            Label(
                "Nothing is uploaded. Gancho reads the selected source only after you approve it.",
                systemImage: "lock.shield.fill"
            )
            .panelFont(.callout)
            .foregroundStyle(.secondary)
            .padding(GanchoTokens.Spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                GanchoTokens.Palette.controlFill, in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        GanchoTokens.Palette.hairline, lineWidth: GanchoTokens.Stroke.hairline
                    )
                    .allowsHitTesting(false)
            )
            Spacer(minLength: 0)
        }
        .padding(GanchoTokens.Spacing.lg)
    }

    private func sourceButton(
        title: LocalizedStringKey,
        detail: LocalizedStringKey,
        symbol: String,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(GanchoTokens.Palette.ink2)
                    .accessibilityHidden(true)
                Text(title)
                    .panelFont(.headline)
                Text(detail)
                    .panelFont(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Label("Choose…", systemImage: "arrow.right.circle.fill")
                    .panelFont(.callout, .semibold)
            }
            .padding(GanchoTokens.Spacing.md)
            .frame(maxWidth: .infinity, minHeight: 150, alignment: .leading)
            .ganchoSurface(radius: GanchoTokens.Radius.md)
            .contentShape(Rectangle())
        }
        .ganchoPlainButton(cornerRadius: GanchoTokens.Radius.md)
        .accessibilityIdentifier(identifier)
    }
}

struct MigrationImportProgress: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        VStack(spacing: GanchoTokens.Spacing.md) {
            ProgressView()
                .controlSize(.large)
            Text(title)
                .panelFont(size: 22, design: .serif)
            Text(detail)
                .panelFont(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
        }
        .padding(GanchoTokens.Spacing.lg)
    }
}

struct MigrationImportReview: View {
    let plan: ClipMigrationCoordinator.Plan

    var body: some View {
        let preview = plan.preview
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.sm) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Review before importing")
                        .panelFont(size: 22, design: .serif)
                        .accessibilityAddTraits(.isHeader)
                    Text(preview.sourceName)
                        .panelFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text("Dry run complete")
                    .panelFont(.caption, .semibold)
                    .foregroundStyle(GanchoTokens.Palette.ink2)
                    .padding(.horizontal, GanchoTokens.Spacing.sm)
                    .padding(.vertical, GanchoTokens.Spacing.xxs)
                    .background(GanchoTokens.Palette.controlFill, in: Capsule())
            }
            VStack(spacing: GanchoTokens.Spacing.xs) {
                HStack(spacing: GanchoTokens.Spacing.xs) {
                    statistic(
                        preview.readyCount, label: "Ready", symbol: "checkmark.circle.fill",
                        tint: GanchoTokens.Palette.success, identifier: "migration-ready-count")
                    statistic(
                        preview.duplicateCount, label: "Duplicates", symbol: "equal.circle.fill",
                        tint: GanchoTokens.Palette.ink2, identifier: "migration-duplicate-count")
                    statistic(
                        preview.unsupportedCount, label: "Unsupported", symbol: "minus.circle.fill",
                        tint: GanchoTokens.Palette.warning,
                        identifier: "migration-unsupported-count")
                    statistic(
                        preview.protectedCount, label: "Protected", symbol: "lock.circle.fill",
                        tint: GanchoTokens.Palette.ink2, identifier: "migration-protected-count")
                }
                pinnedSummaryRow(count: preview.pinnedCount)
            }
            if preview.reachesFreePinLimit {
                freePinLimitNotice
            }
            reviewNotes
            Spacer(minLength: 0)
        }
        .padding(.horizontal, GanchoTokens.Spacing.lg)
        .padding(.vertical, GanchoTokens.Spacing.md)
    }

    private var reviewNotes: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xxs) {
            Label(
                "Protected source metadata is discarded; sensitive content keeps Gancho’s masking and expiry rules.",
                systemImage: "hand.raised.fill"
            )
            .panelFont(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Text("No history has changed. Duplicates will stay exactly as they are.")
                .panelFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func pinnedSummaryRow(count: Int) -> some View {
        HStack(spacing: GanchoTokens.Spacing.xs) {
            Image(systemName: "pin.fill")
                .foregroundStyle(GanchoTokens.Palette.ink2)
                .accessibilityHidden(true)
            Text("Pinned clips")
                .panelFont(.callout, .medium)
            Spacer(minLength: 0)
            Text(verbatim: "\(count)")
                .panelFont(.headline, .bold, digits: true)
                .accessibilityIdentifier("migration-pinned-count")
        }
        .padding(.horizontal, GanchoTokens.Spacing.sm)
        .padding(.vertical, GanchoTokens.Spacing.xs)
        .ganchoSurface(radius: GanchoTokens.Radius.sm)
    }

    private var freePinLimitNotice: some View {
        Label(
            "All imported pins will be kept. Free includes up to \(PinLimits.freeMaxPins) pins — adding new ones requires Pro.",
            systemImage: "pin.circle.fill"
        )
        .panelFont(.caption)
        .foregroundStyle(GanchoTokens.Palette.ink2)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, GanchoTokens.Spacing.sm)
        .padding(.vertical, GanchoTokens.Spacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            GanchoTokens.Palette.controlFill,
            in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.sm)
        )
        .overlay(
            RoundedRectangle(cornerRadius: GanchoTokens.Radius.sm)
                .strokeBorder(
                    GanchoTokens.Palette.hairline, lineWidth: GanchoTokens.Stroke.hairline
                )
                .allowsHitTesting(false)
        )
        .accessibilityIdentifier("migration-free-pin-limit-notice")
    }

    private func statistic(
        _ value: Int,
        label: LocalizedStringKey,
        symbol: String,
        tint: Color,
        identifier: String
    ) -> some View {
        VStack(spacing: GanchoTokens.Spacing.xxs) {
            Image(systemName: symbol)
                .foregroundStyle(ReadableInk(base: tint))
                .accessibilityHidden(true)
            Text(verbatim: "\(value)")
                .panelFont(.title2, .bold, digits: true)
                .accessibilityIdentifier(identifier)
            Text(label)
                .panelFont(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, GanchoTokens.Spacing.xs)
        .ganchoSurface(radius: GanchoTokens.Radius.sm)
    }
}

struct MigrationImportCompletion: View {
    let summary: ClipMigrationCoordinator.Summary

    var body: some View {
        VStack(spacing: GanchoTokens.Spacing.md) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 48))
                .foregroundStyle(GanchoTokens.Palette.ink2)
                .accessibilityHidden(true)
            Text("Memory ready")
                .panelFont(size: 27, design: .serif)
                .accessibilityIdentifier("migration-complete-title")
            HStack(spacing: GanchoTokens.Spacing.lg) {
                resultValue(
                    summary.importedCount, label: "Imported",
                    identifier: "migration-imported-count")
                resultValue(
                    summary.skippedDuplicates, label: "Duplicates skipped",
                    identifier: "migration-skipped-count")
                resultValue(
                    summary.protectedCount, label: "Protected",
                    identifier: "migration-imported-protected-count")
            }
            Text("Your source was read-only and remains unchanged.")
                .panelFont(.callout)
                .foregroundStyle(.secondary)
            if summary.unsupportedCount > 0 {
                Text("Unsupported representations were left in the source.")
                    .panelFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(GanchoTokens.Spacing.lg)
    }

    private func resultValue(
        _ value: Int,
        label: LocalizedStringKey,
        identifier: String
    ) -> some View {
        VStack(spacing: 2) {
            Text(verbatim: "\(value)")
                .panelFont(size: 22, .bold)
                .monospacedDigit()
                .accessibilityIdentifier(identifier)
            Text(label)
                .panelFont(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

struct MigrationImportFailure: View {
    let message: LocalizedStringKey

    var body: some View {
        VStack(spacing: GanchoTokens.Spacing.md) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 42))
                .foregroundStyle(GanchoTokens.Palette.warningInk)
                .accessibilityHidden(true)
            Text("Couldn’t read this source")
                .panelFont(size: 22, design: .serif)
                .accessibilityIdentifier("migration-error")
            Text(message)
                .panelFont(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .padding(GanchoTokens.Spacing.lg)
    }
}
