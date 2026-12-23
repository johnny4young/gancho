import ClipboardCore
import GanchoAI
import GanchoDesign
import GanchoKit
import GanchoTelemetry
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WidgetKit

struct IOSSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(IOSAppModel.self) var model
    @State private var exportDocument: GanchoArchiveDocument?
    @State private var backupTask: Task<Void, Never>?
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var restoreInFlight = false
    @State private var pendingRestore: PendingBackupRestore?
    @State private var transferNote: String?

    private struct PendingBackupRestore: Identifiable {
        let id = UUID()
        let url: URL
        let inspection: GanchoArchive.RestoreInspection
        let hasSecurityScope: Bool
    }
    @State var snippetCount = 0
    @State var maskedCount = 0
    @State var guide: IOSOnboardingGuide?
    @AppStorage(AppLanguage.storageKey) private var appLanguage = AppLanguage.system.rawValue

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        ProInfoView()
                    } label: {
                        statusRow("Gancho Pro", systemImage: "star", subtitle: proSubtitle)
                    }
                    .accessibilityIdentifier("open-pro")
                    NavigationLink {
                        IOSIntelligenceView()
                    } label: {
                        statusRow(
                            "Intelligence", systemImage: "sparkles", subtitle: intelligenceSubtitle)
                    }
                    .accessibilityIdentifier("open-intelligence")
                    NavigationLink {
                        IOSPrivacyCenterView()
                    } label: {
                        statusRow(
                            "Privacy Center", systemImage: "lock.shield", subtitle: privacySubtitle)
                    }
                    .accessibilityIdentifier("open-privacy-center")
                }
                Section("Language") {
                    Picker("Language", selection: $appLanguage) {
                        ForEach(AppLanguage.allCases) { language in
                            Text(verbatim: language.displayName).tag(language.rawValue)
                        }
                    }
                    .accessibilityIdentifier("language-picker")
                }
                capturePathsSection
                Section("Your history") {
                    Toggle(
                        "Show snippets and pins in Spotlight",
                        isOn: Binding(
                            get: { model.spotlightIndexing },
                            set: { model.spotlightIndexing = $0 }))
                    Text(
                        """
                        Only snippets and pinned clips reach the system index — never your \
                        raw history, secrets, or expiring clips. Turning this off removes \
                        them from Spotlight immediately.
                        """
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    Button {
                        startBackup()
                    } label: {
                        Label("Back up history…", systemImage: "arrow.down.doc")
                    }
                    .disabled(backupTask != nil)
                    .accessibilityIdentifier("backup-history")
                    Button {
                        showImporter = true
                    } label: {
                        Label("Restore from backup…", systemImage: "arrow.up.doc")
                    }
                    .disabled(restoreInFlight || pendingRestore != nil)
                    .accessibilityIdentifier("restore-history")
                    Text("Backups are .ganchoarchive files on your device — never uploaded.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let transferNote {
                        Text(verbatim: transferNote)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                #if DEBUG
                    Section {
                        Toggle(
                            isOn: Binding(
                                get: { UserDefaults.standard.bool(forKey: "gancho-force-pro") },
                                set: { model.setDebugForcePro($0) })
                        ) {
                            Text(verbatim: "Force Pro (QA)")
                        }
                        .accessibilityIdentifier("debug-force-pro")
                        Button {
                            model.resetSyncAndRepull()
                        } label: {
                            Text(verbatim: "Reset & re-pull sync")
                        }
                        .accessibilityIdentifier("debug-reset-sync")
                    } header: {
                        Text(verbatim: "Debug")
                    }
                #endif
            }
            .navigationTitle(Text("Settings"))
            .sheet(item: $guide) { IOSOnboardingGuideSheet(guide: $0) }
            .sheet(item: $pendingRestore, onDismiss: releasePendingRestore) { pending in
                IOSBackupRestoreProtectionSheet(
                    inspection: pending.inspection,
                    onConfirm: { choice in
                        confirmPendingRestore(pending, choice: choice)
                    },
                    onCancel: {
                        releasePendingRestore()
                    })
            }
            .task {
                snippetCount = await model.snippetList().count
                maskedCount = await model.maskedCount()
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .fileExporter(
                isPresented: $showExporter, document: exportDocument, contentTypes: [.folder],
                defaultFilename: "gancho-backup.ganchoarchive",
                onCompletion: { result in
                    if case .failure = result {
                        transferNote = String(localized: "Couldn’t save the backup.")
                    }
                    discardStagedBackup()
                },
                onCancellation: { discardStagedBackup() }
            )
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.folder]) { result in
                guard case .success(let url) = result else { return }
                beginRestore(from: url)
            }
        }
        .onDisappear {
            backupTask?.cancel()
            if !showExporter { discardStagedBackup() }
            releasePendingRestore()
        }
    }

    private func beginRestore(from url: URL) {
        guard !restoreInFlight, pendingRestore == nil else { return }
        restoreInFlight = true
        transferNote = nil
        // Hold security-scoped access across inspection and while the protection
        // sheet stays open; released deterministically on Confirm, Cancel,
        // onDismiss, or onDisappear.
        let scoped = url.startAccessingSecurityScopedResource()
        Task { @MainActor in
            guard let inspection = await model.inspectBackup(from: url) else {
                if scoped { url.stopAccessingSecurityScopedResource() }
                restoreInFlight = false
                transferNote = String(localized: "That backup couldn’t be restored.")
                return
            }
            if inspection.atRiskProtectable > 0 {
                restoreInFlight = false
                pendingRestore = PendingBackupRestore(
                    url: url, inspection: inspection, hasSecurityScope: scoped)
                return
            }
            let task = model.startRestoreBackup(from: url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            let summary = await task.value
            restoreInFlight = false
            applyRestoreSummary(summary)
        }
    }

    private func confirmPendingRestore(
        _ pending: PendingBackupRestore, choice: IOSRestoreProtectionChoice
    ) {
        let protection: GanchoArchive.RestoreProtection =
            switch choice {
            case .restoredBoard: .putAtRiskInBoard(name: String(localized: "Restored"))
            case .pin: .pinAtRisk
            case .keepForever, .restoreAnyway: .none
            }
        restoreInFlight = true
        transferNote = nil
        // Start restoreBackup synchronously so its own security scope overlaps
        // before releasing the pending sheet's scope handle.
        let task = model.startRestoreBackup(
            from: pending.url, protection: protection, keepHistoryForever: choice == .keepForever)
        releasePendingRestore()
        Task { @MainActor in
            let summary = await task.value
            restoreInFlight = false
            applyRestoreSummary(summary)
        }
    }

    private func releasePendingRestore() {
        guard let pending = pendingRestore else { return }
        pendingRestore = nil
        if pending.hasSecurityScope {
            pending.url.stopAccessingSecurityScopedResource()
        }
    }

    private func applyRestoreSummary(_ summary: GanchoArchive.RestoreSummary?) {
        guard let summary else {
            transferNote = String(localized: "That backup couldn’t be restored.")
            return
        }
        if summary.boardsCreated > 0 {
            transferNote = String(
                localized:
                    "Restored \(summary.inserted) clips and \(summary.boardsCreated) boards (\(summary.skippedDuplicates) already here)."
            )
        } else {
            transferNote = String(
                localized:
                    "Restored \(summary.inserted) clips (\(summary.skippedDuplicates) already here)."
            )
        }
    }

    /// The staged archive is plaintext: it must not outlive the export,
    /// whether the export saved, failed or was cancelled.
    private func discardStagedBackup() {
        exportDocument?.removeStagedArchive()
        exportDocument = nil
    }

    /// Build the .ganchoarchive in a temp dir, then hand it to the system
    /// exporter — the file lands wherever the user picks in Files. Off-device
    /// only if THEY choose an off-device location.
    private func startBackup() {
        guard backupTask == nil else { return }
        backupTask = Task {
            defer { backupTask = nil }
            guard let url = await model.makeBackupArchive() else {
                guard !Task.isCancelled else { return }
                transferNote = String(localized: "Couldn’t prepare the backup.")
                return
            }
            guard !Task.isCancelled else {
                GanchoArchiveDocument.removeStagedDirectory(for: url)
                return
            }
            guard let document = try? GanchoArchiveDocument(directory: url) else {
                GanchoArchiveDocument.removeStagedDirectory(for: url)
                transferNote = String(localized: "Couldn’t prepare the backup.")
                return
            }
            exportDocument = document
            showExporter = true
        }
    }
}

/// Wraps a `.ganchoarchive` directory as a single document so `fileExporter`
/// can write it out (and macOS can read it back). Stores the URL (Sendable) and
/// builds the directory `FileWrapper` lazily at write time — the format is a
/// directory of clips.json, manifest.json, and the blobs. Export-only; restore
/// goes through `fileImporter`, so the read path is never exercised.
struct GanchoArchiveDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.folder]

    private let directory: URL

    init(directory url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        directory = url
    }

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnsupportedScheme)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        // Read now: the staged copy is removed as soon as the export ends.
        try FileWrapper(url: directory, options: .immediate)
    }

    func removeStagedArchive() {
        Self.removeStagedDirectory(for: directory)
    }

    static func removeStagedDirectory(for archiveURL: URL) {
        let parent = archiveURL.deletingLastPathComponent()
        let target = parent.lastPathComponent.hasPrefix("gancho-backup-") ? parent : archiveURL
        try? FileManager.default.removeItem(at: target)
    }
}
