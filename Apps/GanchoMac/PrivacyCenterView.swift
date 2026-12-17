import AppKit
import ClipboardCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// Privacy made verifiable, not promised: local counters, the last content
/// read, and the telemetry boundary. Every number is computed on this Mac;
/// optional diagnostics never carry clipboard content.
struct PrivacyCenterView: View {
    @Environment(AppModel.self) var model
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var receipt = PrivateActivityReceipt.empty()
    @State private var masked = 0
    @State private var synced = 0
    @State private var confirmsReceiptClear = false
    @State private var unrecoverable = 0
    @State private var unrecoverableSynced = 0
    @State private var confirmsUnrecoverableRemoval = false
    @State var pendingArchiveToRestore: RecoverableStoreArchive?
    @State var confirmsArchivedCopiesDeletion = false
    @State private var mcpAccesses: [MCPAccessEvent] = []
    @State var mcpCalls = 0
    @State private var mcpResultsReturned = 0
    @State var mcpDenied = 0
    /// The last Verify run; nil until the button is pressed.
    @State var verification: StoreEncryptionReport?
    @State var verifying = false

    private var weekAgo: Date { Date(timeIntervalSinceNow: -7 * 86_400) }

    var body: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.md) {
            heroClaim

            if model.storageIsEphemeral {
                // The counters below all read 0 on the in-memory fallback; say so
                // rather than let the dashboard imply nothing is happening.
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("History isn't being saved").font(.body.weight(.semibold))
                        Text(
                            // swiftlint:disable:next line_length
                            "Gancho is on a temporary store, so these numbers reset on quit and your clips won't persist."
                        )
                        .font(.footnote).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "externaldrive.badge.exclamationmark")
                        .foregroundStyle(GanchoTokens.Palette.danger)
                }
                .padding(GanchoTokens.Spacing.sm)
                .background(
                    GanchoTokens.Palette.danger.opacity(0.1),
                    in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.md, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: GanchoTokens.Radius.md, style: .continuous)
                        .strokeBorder(
                            contrast == .increased
                                ? GanchoTokens.Palette.hairline2 : Color.clear,
                            lineWidth: GanchoTokens.Stroke.hairline
                        )
                        .allowsHitTesting(false)
                )
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("privacy-storage-warning")
            }

            archivedHistoryRecoveryCard

            Form {
                verifySection

                Section {
                    LabeledContent("Items reused", value: "\(receipt.reusedItems)")
                        .accessibilityIdentifier("private-receipt-reused-count")
                    LabeledContent("Copies captured", value: "\(receipt.captures)")
                        .accessibilityIdentifier("private-receipt-captured-count")
                    LabeledContent("Captures skipped", value: "\(receipt.skippedCaptures)")
                        .accessibilityIdentifier("private-receipt-skipped-count")
                    LabeledContent(
                        "Protected copies skipped", value: "\(receipt.protectedCaptures)"
                    )
                    .accessibilityIdentifier("private-receipt-protected-count")
                    LabeledContent(
                        "Sensitive items self-expired",
                        value: "\(receipt.sensitiveItemsExpired)"
                    )
                    .accessibilityIdentifier("private-receipt-expired-count")
                    Text(
                        // swiftlint:disable:next line_length
                        "Stored only on this Mac for a rolling 13 months. Protected copies are included in skipped captures. Per-app totals never sync, export, or enter diagnostics."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    Button("Clear receipt", role: .destructive) {
                        confirmsReceiptClear = true
                    }
                    .accessibilityIdentifier("clear-private-receipt-button")
                } header: {
                    Text("Private activity receipt")
                        .accessibilityIdentifier("private-receipt-section")
                }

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
                                        Text(verbatim: SourceApp.displayName(forBundleID: bundleID))
                                        Text(verbatim: bundleID)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                } else {
                                    Text("Unknown app")
                                }
                            }
                            .accessibilityIdentifier("private-receipt-app-\(index)-row")
                        }
                    }
                }

                Section("Optional diagnostics · Recent issues") {
                    Toggle(
                        "Share anonymous usage diagnostics",
                        isOn: Binding(
                            get: { model.telemetryConsent == .enabled },
                            set: { model.setTelemetryConsent($0 ? .enabled : .disabled) })
                    )
                    .accessibilityIdentifier("privacy-telemetry-consent-toggle")
                    let issues = Array(model.diagnostics.entries.reversed())
                    if issues.isEmpty {
                        Text(
                            "No issues recorded. Technical issues only — content-free, nothing about your clips."
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    } else {
                        ForEach(issues) { entry in
                            LabeledContent {
                                Text(entry.at, style: .time)
                            } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: entry.message)
                                    Text(verbatim: entry.category)
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Button("Copy for support") {
                            let dump =
                                issues
                                .map { "\($0.at): [\($0.category)] \($0.message)" }
                                .joined(separator: "\n")
                            // Marked as Gancho's own write, so it is not captured.
                            model.writeManualText(dump)
                        }
                        .accessibilityIdentifier("copy-diagnostics")
                    }
                    LabeledContent(
                        "Successful reuses this session",
                        value: "\(model.telemetry.counts()["successful_reuse", default: 0])"
                    )
                    .accessibilityIdentifier("privacy-successful-reuse-count")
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

                if unrecoverable + unrecoverableSynced > 0 {
                    Section("Unreadable clips") {
                        if unrecoverable > 0 {
                            Label {
                                Text("\(unrecoverable) clips can’t be opened")
                            } icon: {
                                Image(systemName: "exclamationmark.lock")
                                    .foregroundStyle(GanchoTokens.Palette.warningInk)
                            }
                            .accessibilityIdentifier("unrecoverable-clips-count")
                        }
                        if unrecoverableSynced > 0 {
                            Label {
                                Text("\(unrecoverableSynced) synced clips can’t be opened")
                            } icon: {
                                Image(systemName: "exclamationmark.icloud")
                                    .foregroundStyle(GanchoTokens.Palette.warningInk)
                            }
                            .accessibilityIdentifier("unrecoverable-synced-clips-count")
                        }
                        Text(
                            // swiftlint:disable:next line_length
                            "This Mac’s encryption key can’t open their stored content, which may have been sealed by an earlier key or damaged. They can’t be pasted or synced."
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
                        .accessibilityIdentifier("remove-unrecoverable-clips-button")
                    }
                }

                Section("On this Mac now") {
                    LabeledContent("Secrets masked", value: "\(masked)")
                    LabeledContent("Items synchronized", value: "\(synced)")
                }

                Section("Sync activity") {
                    let events = model.privacyEvents.recentSyncEvents(limit: 8)
                    if events.isEmpty {
                        Text("No sync activity yet.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(events.enumerated()), id: \.offset) { _, event in
                        LabeledContent {
                            Text(event.occurredAt, style: .time)
                        } label: {
                            Label(syncEventTitle(event), systemImage: syncEventSymbol(event.kind))
                        }
                    }
                }

                Section("Agent access") {
                    LabeledContent("Agent results returned", value: "\(mcpResultsReturned)")
                    if mcpAccesses.isEmpty {
                        Text("No agent access yet.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(mcpAccesses.prefix(5).enumerated()), id: \.offset) {
                            _, event in
                            LabeledContent {
                                HStack {
                                    if event.wasDenied {
                                        Text("Denied")
                                            .font(.caption)
                                            .foregroundStyle(GanchoTokens.Palette.warningInk)
                                    }
                                    Text(event.occurredAt, style: .time)
                                }
                            } label: {
                                Label {
                                    HStack(spacing: GanchoTokens.Spacing.xs) {
                                        Text(
                                            verbatim: event.clientName
                                                ?? String(localized: "Unknown client"))
                                        Text(verbatim: event.tool.rawValue).monospaced()
                                    }
                                } icon: {
                                    Image(systemName: mcpToolSymbol(event.tool))
                                }
                            }
                        }
                    }
                }

                #if DEBUG
                    Section("Developer") {
                        // Internal usage counter, kept out of release builds.
                        LabeledContent(
                            "Developer actions run",
                            value: "\(model.defaults.integer(forKey: "dev-actions-run"))")
                    }
                #endif
            }
            .formStyle(.grouped)
        }
        .padding(GanchoTokens.Spacing.md)
        .buttonStyle(GanchoButtonStyle(.secondary))
        .frame(width: 480, height: 620)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("privacy-center")
        .task { await refresh() }
        .alert("Clear activity receipt?", isPresented: $confirmsReceiptClear) {
            Button("Clear receipt", role: .destructive) {
                Task {
                    await model.clearPrivateActivityReceipt()
                    await refresh()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This erases local activity totals. Your clips and settings stay unchanged.")
        }
        .alert("Remove unreadable clips?", isPresented: $confirmsUnrecoverableRemoval) {
            Button("Remove", role: .destructive) {
                Task {
                    await model.removeUnrecoverableClips()
                    await refresh()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "They’re removed from this device only; iCloud and your other devices aren’t touched."
            )
        }
        .alert(
            "Restore archived history?",
            isPresented: Binding(
                get: { pendingArchiveToRestore != nil },
                set: { if !$0 { pendingArchiveToRestore = nil } }),
            presenting: pendingArchiveToRestore
        ) { archive in
            Button("Restore and Relaunch") {
                pendingArchiveToRestore = nil
                // Refused, without a relaunch, while another archive action runs.
                runArchiveRestoreAction {
                    if await model.scheduleArchiveRestore(archive) {
                        model.relaunchAfterArchiveRestore()
                    }
                }
            }
            Button("Cancel", role: .cancel) { pendingArchiveToRestore = nil }
        } message: { archive in
            Text(
                "Gancho will set aside the current database, restore \(archive.clipCount) archived clips on restart, and keep a backup of the replaced store."
            )
        }
    }

    private func refresh() async {
        receipt = await model.privateActivityReceipt()
        if let store = model.fullStore {
            synced = (try? await store.syncedCount()) ?? 0
            masked = (try? await store.sensitiveCount()) ?? 0
        }
        let recent = await model.recentMCPAccesses(limit: 50)
        mcpAccesses = recent
        let thisWeek = recent.filter { $0.occurredAt >= weekAgo }
        mcpCalls = thisWeek.count
        mcpResultsReturned = thisWeek.reduce(0) { $0 + $1.resultCount }
        mcpDenied = thisWeek.filter(\.wasDenied).count
        // Last: it opens every candidate blob, so the cheap counters land first.
        unrecoverable = await model.unrecoverableClipCount()
        unrecoverableSynced = await model.unrecoverableSyncedClipCount()
        await model.refreshRecoverableArchives()
    }

    /// The trust headline: clipboard content never enters analytics, regardless
    /// of the optional diagnostics consent state.
    private var heroClaim: some View {
        HStack(spacing: GanchoTokens.Spacing.md) {
            Image(systemName: "lock.shield.fill")
                .font(.largeTitle)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "0").font(.system(size: 30, weight: .bold))
                Text("clipboard-content analytics requests").font(.headline)
                Text("Optional diagnostics contain anonymous counts and broad buckets only.")
                    .font(.caption)
                    .opacity(0.9)
            }
            Spacer(minLength: 0)
        }
        .padding(GanchoTokens.Spacing.md)
        .ganchoInverseBadge(
            in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.lg, style: .continuous)
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("privacy-hero-claim")
    }

    private func mcpToolSymbol(_ tool: MCPToolName) -> String {
        switch tool {
        case .searchClips: "magnifyingglass"
        case .getClip: "doc.text"
        case .createPin: "pin"
        case .pasteStack: "square.stack"
        case .listBoards: "rectangle.stack"
        }
    }

    private func syncEventTitle(_ event: SyncActivityEvent) -> LocalizedStringKey {
        switch event.kind {
        case .synced: "Synced"
        case .paused, .failed: event.cause.map { SyncStatusView.causeText($0) } ?? "Sync error"
        }
    }

    private func syncEventSymbol(_ kind: SyncActivityKind) -> String {
        switch kind {
        case .synced: "checkmark.icloud"
        case .paused: "pause.circle"
        case .failed: "exclamationmark.icloud"
        }
    }

}

/// Window host for the Privacy Center (menu-bar agent, no WindowGroup).
@MainActor
final class PrivacyCenterWindowController {
    private var window: NSWindow?

    func show(model: AppModel) {
        if let window {
            window.title = AppLanguage.localizedString("Privacy Center")
        } else {
            let hosting = NSHostingController(
                rootView: PrivacyCenterView().environment(model).ganchoTinted())
            let created = NSWindow(contentViewController: hosting)
            created.title = AppLanguage.localizedString("Privacy Center")
            created.styleMask = [.titled, .closable]
            created.isReleasedWhenClosed = false
            created.collectionBehavior = [.moveToActiveSpace]
            created.sizeToFitContentAndCenter()
            window = created
        }
        window?.bringToFront()
    }
}
