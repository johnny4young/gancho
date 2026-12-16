import ClipboardCore
import GanchoAI
import GanchoDesign
import GanchoKit
import GanchoTelemetry
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WidgetKit

/// The trust dashboard on iPhone: the clipboard-content telemetry boundary,
/// local receipt from the on-device store, and an honest note on how capture
/// works on iOS. Every number is computed locally.
struct IOSPrivacyCenterView: View {
    @Environment(IOSAppModel.self) var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var receipt = PrivateActivityReceipt.empty()
    @State var masked = 0
    @State var verification: StoreEncryptionReport?
    @State var verifying = false
    @State private var synced = 0
    @State private var confirmsReceiptClear = false
    @State private var unrecoverable = 0
    @State private var unrecoverableSynced = 0
    @State private var confirmsUnrecoverableRemoval = false
    @State private var confirmsArchivedCopiesDeletion = false
    /// The folders whose size was on screen when the alert opened.
    @State private var archivesToDelete: Set<String> = []

    var body: some View {
        Form {
            clipboardContentSection
            verifySection
            receiptSection
            appActivitySection
            deviceSection
            unreadableClipsSection
            archivedCopiesSection
            captureSection
            diagnosticsSection
            recentIssuesSection
        }
        .navigationTitle("Privacy Center")
        .accessibilityIdentifier("ios-privacy-center")
        .task { await refresh() }
        // Apart from the counters, which must not wait on its probes, and again on
        // every return: a key that could not be read may be readable now.
        .task(id: scenePhase) {
            if scenePhase == .active { await model.refreshArchivedCopies() }
        }
        .alert("Clear activity receipt?", isPresented: $confirmsReceiptClear) {
            clearReceiptActions
        } message: {
            Text("This erases local activity totals. Your clips and settings stay unchanged.")
        }
        .alert("Remove unreadable clips?", isPresented: $confirmsUnrecoverableRemoval) {
            removeUnreadableClipsActions
        } message: {
            Text(
                "They’re removed from this device only; iCloud and your other devices aren’t touched."
            )
        }
        .alert("Delete archived copies?", isPresented: $confirmsArchivedCopiesDeletion) {
            deleteArchivedCopiesActions
        } message: {
            Text(
                // swiftlint:disable:next line_length
                "These copies can't be read right now. They might become readable later, for example after iCloud Keychain syncs. Deleting them is permanent."
            )
        }
    }

    private var clipboardContentSection: some View {
        Section {
            VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "lock.shield.fill").font(.title2)
                    Spacer()
                    Text(verbatim: "0")
                        .font(.largeTitle.bold())
                        .monospacedDigit()
                }
                Text("Clipboard-content analytics requests")
                    .font(.headline)
                Text("Optional diagnostics contain anonymous counts and broad buckets only.")
                    .font(.footnote)
                    .opacity(0.9)
            }
            .foregroundStyle(GanchoTokens.Palette.inverseText)
            .padding(.vertical, GanchoTokens.Spacing.xs)
            .listRowBackground(Rectangle().fill(GanchoTokens.Palette.inverseFill))
        }
    }

    private var receiptSection: some View {
        Section {
            LabeledContent("Items reused", value: "\(receipt.reusedItems)")
                .accessibilityIdentifier("ios-private-receipt-reused-count")
            LabeledContent("Copies captured", value: "\(receipt.captures)")
                .accessibilityIdentifier("ios-private-receipt-captured-count")
            LabeledContent("Captures skipped", value: "\(receipt.skippedCaptures)")
                .accessibilityIdentifier("ios-private-receipt-skipped-count")
            LabeledContent(
                "Protected copies skipped", value: "\(receipt.protectedCaptures)"
            )
            .accessibilityIdentifier("ios-private-receipt-protected-count")
            LabeledContent(
                "Sensitive items self-expired", value: "\(receipt.sensitiveItemsExpired)"
            )
            .accessibilityIdentifier("ios-private-receipt-expired-count")
            Text(
                // swiftlint:disable:next line_length
                "Stored only on this iPhone for a rolling 13 months. Protected copies are included in skipped captures. Per-app totals never sync, export, or enter diagnostics."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
            Button("Clear activity receipt", role: .destructive) {
                confirmsReceiptClear = true
            }
            .tint(GanchoTokens.Palette.danger)
            .accessibilityIdentifier("ios-clear-private-receipt-button")
        } header: {
            Text("Private activity receipt")
                .accessibilityIdentifier("ios-private-receipt-section")
        }
    }

    private var appActivitySection: some View {
        Section("Activity by app") {
            if receipt.appStats.isEmpty {
                Text("No per-app activity recorded.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(receipt.appStats.enumerated()), id: \.offset) {
                    index, stat in
                    LabeledContent {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("\(stat.captures) captures")
                            Text("\(stat.reuses) reuses")
                        }
                        .monospacedDigit()
                    } label: {
                        if let bundleID = stat.bundleID {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: SourceApp.fallbackName(forBundleID: bundleID))
                                Text(verbatim: bundleID)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Text("Unknown app")
                        }
                    }
                    .accessibilityIdentifier("ios-private-receipt-app-\(index)-row")
                }
            }
        }
    }

    private var deviceSection: some View {
        Section("On this iPhone now") {
            LabeledContent("Items synchronized", value: "\(synced)")
        }
    }

    @ViewBuilder
    private var unreadableClipsSection: some View {
        if unrecoverable + unrecoverableSynced > 0 {
            Section("Unreadable clips") {
                if unrecoverable > 0 {
                    Label {
                        Text("\(unrecoverable) clips can’t be opened")
                    } icon: {
                        Image(systemName: "exclamationmark.lock")
                            .foregroundStyle(GanchoTokens.Palette.warningInk)
                    }
                    .accessibilityIdentifier("ios-unrecoverable-clips-count")
                }
                if unrecoverableSynced > 0 {
                    Label {
                        Text("\(unrecoverableSynced) synced clips can’t be opened")
                    } icon: {
                        Image(systemName: "exclamationmark.icloud")
                            .foregroundStyle(GanchoTokens.Palette.warningInk)
                    }
                    .accessibilityIdentifier("ios-unrecoverable-synced-clips-count")
                }
                Text(
                    // swiftlint:disable:next line_length
                    "This iPhone’s encryption key can’t open their stored content, which may have been sealed by an earlier key or damaged. They can’t be pasted or synced."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                if unrecoverableSynced > 0 {
                    Text(
                        "Synced clips are restored when sync starts, if iCloud still has a copy."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                Button("Remove unreadable clips", role: .destructive) {
                    confirmsUnrecoverableRemoval = true
                }
                .tint(GanchoTokens.Palette.danger)
                .accessibilityIdentifier("ios-remove-unrecoverable-clips-button")
            }
        }
    }

    @ViewBuilder
    private var archivedCopiesSection: some View {
        if !model.offeredArchives.isEmpty {
            Section {
                LabeledContent("Archived copies") {
                    Text(model.offeredArchiveBytes, format: .byteCount(style: .file))
                        .monospacedDigit()
                }
                .accessibilityIdentifier("privacy-archived-copies-size")
                Button("Delete archived copies…", role: .destructive) {
                    archivesToDelete = Set(model.offeredArchives.keys)
                    confirmsArchivedCopiesDeletion = true
                }
                .tint(GanchoTokens.Palette.danger)
                .disabled(model.archiveActionInFlight)
                .accessibilityIdentifier("privacy-delete-archived-copies")
            }
        }
    }

    private var captureSection: some View {
        Section("Capture on iPhone") {
            Text(
                // swiftlint:disable:next line_length
                "Gancho never reads your pasteboard in the background. Capture happens only when you act: the save button, the share sheet, or a Shortcut."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }

    private var diagnosticsSection: some View {
        Section("Optional diagnostics") {
            Toggle(
                "Share anonymous usage diagnostics",
                isOn: Binding(
                    get: { model.telemetryConsent == .enabled },
                    set: { model.setTelemetryConsent($0 ? .enabled : .disabled) })
            )
            .accessibilityIdentifier("ios-telemetry-consent-toggle")
            LabeledContent(
                "Successful reuses this session",
                value: "\(model.telemetry.counts()["successful_reuse", default: 0])"
            )
            .accessibilityIdentifier("ios-successful-reuse-count")
            Text(
                // swiftlint:disable:next line_length
                "Anonymous feature counts and broad performance buckets are off until you allow them. Clipboard content, titles, searches, and source-app names are never sent."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
            Text(
                // swiftlint:disable:next line_length
                "Session counts reset when Gancho quits. Turning diagnostics off also deletes the local activation receipt and terminates the analytics transport."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }

    private var recentIssuesSection: some View {
        Section("Recent issues") {
            let issues = Array(model.diagnostics.entries.reversed())
            if issues.isEmpty {
                Text("No issues recorded.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(issues) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: entry.message).font(.footnote)
                        HStack(spacing: 4) {
                            Text(verbatim: entry.category)
                            Text(verbatim: "·")
                            Text(entry.at, format: .relative(presentation: .named))
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
                Button("Copy for support") {
                    UIPasteboard.general.string =
                        issues
                        .map { "\($0.at): [\($0.category)] \($0.message)" }
                        .joined(separator: "\n")
                }
                .accessibilityIdentifier("copy-diagnostics")
            }
            Text("Recent technical issues only — content-free, nothing about your clips.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var clearReceiptActions: some View {
        Button("Clear receipt", role: .destructive) {
            Task {
                await model.clearPrivateActivityReceipt()
                await refresh()
            }
        }
        Button("Cancel", role: .cancel) {}
    }

    @ViewBuilder
    private var removeUnreadableClipsActions: some View {
        Button("Remove", role: .destructive) {
            Task {
                await model.removeUnrecoverableClips()
                await refresh()
            }
        }
        Button("Cancel", role: .cancel) {}
    }

    @ViewBuilder
    private var deleteArchivedCopiesActions: some View {
        Button("Delete", role: .destructive) {
            // The model refuses a second delete while one runs.
            Task { @MainActor in await model.deleteArchivedCopies(offered: archivesToDelete) }
        }
        Button("Cancel", role: .cancel) {}
    }

    /// Every counter is a local query against the on-device store. No network.
    private func refresh() async {
        receipt = await model.privateActivityReceipt()
        guard let full = model.full else { return }
        synced = (try? await full.syncedCount()) ?? 0
        masked = (try? await full.sensitiveCount()) ?? 0
        // Last: it opens every candidate blob, so the cheap counters land first.
        unrecoverable = await model.unrecoverableClipCount()
        unrecoverableSynced = await model.unrecoverableSyncedClipCount()
    }
}
