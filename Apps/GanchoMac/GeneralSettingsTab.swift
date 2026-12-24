import AppKit
import ClipboardCore
import GanchoDesign
import GanchoKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

struct GeneralSettingsTab: View {
    @Environment(AppModel.self) private var model
    let showMigrationImporter: () -> Void
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    /// Local state, like Launch at login: the controller's flag isn't
    /// observable, so a Binding straight into it would leave the switch stale.
    @State private var ambientTint = false
    @State private var translucentBackground = false
    @State private var panelSize: PanelSizePreset?
    @State private var textSize: PanelTextSize = .standard
    @State private var contentFont: PanelContentFont = .geist
    @State private var listDensity: PanelListDensity = .standard
    @State private var movePastedToTop = false
    @State private var shortcutWarning: String?
    @State private var loginNote: LocalizedStringResource?
    @State private var transferNote: LocalizedStringResource?
    @State private var restoreInFlight = false
    @State private var pendingRestore: PendingBackupRestore?
    @State private var appliedUITestRestore = false
    @State private var uiTestArchiveDir: URL?
    @AppStorage(AppLanguage.storageKey) private var appLanguage = AppLanguage.system.rawValue

    private struct PendingBackupRestore: Identifiable {
        let id = UUID()
        let url: URL
        let inspection: GanchoArchive.RestoreInspection
    }

    var body: some View {
        @Bindable var model = model
        Form {
            ShortcutRecorder(
                "Panel shortcut:", name: .togglePanel,
                accessibilityIdentifier: "general-panel-shortcut"
            ) { shortcut in
                shortcutWarning = shortcut.flatMap {
                    ShortcutConflicts.conflict(with: "\($0)")
                }
            }
            if let shortcutWarning {
                Label {
                    Text("This shortcut is used by the system (\(shortcutWarning)).")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(GanchoTokens.Palette.warningInk)
                        .accessibilityHidden(true)
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("general-shortcut-warning")
            }

            Toggle(
                "Launch at login",
                isOn: Binding(
                    get: { launchAtLogin }, set: { updateLaunchAtLogin($0) })
            )
            .accessibilityIdentifier("launch-at-login-toggle")
            .onAppear { syncLaunchAtLogin() }
            .onReceive(
                NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            ) { _ in
                syncLaunchAtLogin()
            }
            if let loginNote {
                Text(loginNote)
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("launch-at-login-note")
            }

            ShortcutRecorder(
                "Quick paste list shortcut:", name: .quickPaste,
                accessibilityIdentifier: "general-quick-paste-shortcut")
            ShortcutRecorder(
                "Cyclic paste shortcut:", name: .cyclicPaste,
                accessibilityIdentifier: "general-cyclic-paste-shortcut")
            ShortcutRecorder(
                "Paste from stack shortcut:", name: .pasteFromStack,
                accessibilityIdentifier: "general-paste-stack-shortcut")
            ShortcutRecorder(
                "Skip in stack shortcut:", name: .pasteStackSkip,
                accessibilityIdentifier: "general-skip-stack-shortcut")
            ShortcutRecorder(
                "Back in stack shortcut:", name: .pasteStackBack,
                accessibilityIdentifier: "general-back-stack-shortcut")
            ShortcutRecorder(
                "Paste through last transform shortcut:", name: .pasteWithLastTransform,
                accessibilityIdentifier: "general-last-transform-shortcut")
            ShortcutRecorder(
                "Copy screen text shortcut:", name: .copyScreenText,
                accessibilityIdentifier: "general-copy-screen-text-shortcut")

            Picker("Panel position", selection: positionBinding) {
                Text("Centered").tag(PanelPosition.centered)
                Text("At mouse cursor").tag(PanelPosition.atCursor)
                Text("Last position").tag(PanelPosition.lastPosition)
            }
            .accessibilityIdentifier("general-panel-position")

            SettingsSection("Panel") {
                Picker("Text size", selection: textSizeBinding) {
                    Text("Small").tag(PanelTextSize.small)
                    Text("Standard").tag(PanelTextSize.standard)
                    Text("Comfortable").tag(PanelTextSize.comfortable)
                    Text("Large").tag(PanelTextSize.large)
                }
                .ganchoSegmented()
                .accessibilityIdentifier("panel-text-size")

                Picker("Content font", selection: contentFontBinding) {
                    Text("Geist").tag(PanelContentFont.geist)
                    Text("System").tag(PanelContentFont.system)
                    Text("Monospace").tag(PanelContentFont.monospace)
                }
                .ganchoSegmented()
                .accessibilityIdentifier("panel-content-font")

                Picker("List density", selection: listDensityBinding) {
                    Text("Standard").tag(PanelListDensity.standard)
                    Text("Compact").tag(PanelListDensity.compact)
                }
                .ganchoSegmented()
                .accessibilityIdentifier("panel-list-density")

                Picker("Panel size", selection: panelSizeSelection) {
                    Text("Compact").tag(PanelSizePreset?.some(.compact))
                    Text("Standard").tag(PanelSizePreset?.some(.standard))
                    Text("Large").tag(PanelSizePreset?.some(.large))
                }
                .ganchoSegmented()
                .onAppear { panelSize = PanelSizePreset.matching(model.panel.preferredContentSize) }
                .onReceive(
                    NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)
                ) { notification in
                    guard let window = notification.object as? NSWindow,
                        model.panel.isPanelWindow(window)
                    else { return }
                    panelSize = PanelSizePreset.matching(
                        window.contentRect(forFrameRect: window.frame).size)
                }
                .accessibilityIdentifier("panel-size")
                Text("Manual resizing is remembered automatically.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if #available(macOS 26.0, *) {
                    Toggle("Translucent background", isOn: $translucentBackground)
                        .onAppear { translucentBackground = model.panel.translucentBackground }
                        .onChange(of: translucentBackground) { _, enabled in
                            model.panel.translucentBackground = enabled
                        }
                        .accessibilityIdentifier("panel-translucent-background")
                }
                Toggle("Ambient color", isOn: $ambientTint)
                    .onAppear { ambientTint = model.panel.ambientTint }
                    .onChange(of: ambientTint) { _, enabled in
                        model.panel.ambientTint = enabled
                    }
                    .accessibilityIdentifier("panel-ambient-tint")
                Text("A faint wash of the selected clip’s color behind the list and the peek.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Toggle("Move pasted item to top", isOn: movePastedToTopBinding)
                    .accessibilityIdentifier("panel-move-pasted-to-top")
            }
            .onAppear { syncPanelDisplay() }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: UserDefaults.didChangeNotification, object: model.defaults
                )
                .receive(on: DispatchQueue.main)
            ) { _ in
                syncPanelDisplay()
            }

            Picker("Appearance", selection: $model.appearance) {
                Text("Auto").tag(AppearancePreference.auto)
                Text("Light").tag(AppearancePreference.light)
                Text("Dark").tag(AppearancePreference.dark)
            }
            .ganchoSegmented()
            .accessibilityIdentifier("general-appearance")

            Picker("Language", selection: $appLanguage) {
                ForEach(AppLanguage.allCases) { language in
                    Text(verbatim: language.displayName).tag(language.rawValue)
                }
            }
            .accessibilityIdentifier("general-language")

            Section {
                Button("Import clipboard history…", systemImage: "arrow.down.doc") {
                    showMigrationImporter()
                }
                .accessibilityIdentifier("open-migration-importer")
                HStack {
                    Button("Export settings…") { exportSettings() }
                        .accessibilityIdentifier("general-export-settings")
                    Button("Import settings…") { importSettings() }
                        .accessibilityIdentifier("general-import-settings")
                }
                HStack {
                    Button("Back up history…") { backupHistory() }
                        .accessibilityIdentifier("general-backup-history")
                    Button("Restore from backup…") { restoreHistory() }
                        .disabled(restoreInFlight || pendingRestore != nil)
                        .accessibilityIdentifier("general-restore-history")
                }
                Text("Backups are portable archives on YOUR disk — never uploaded.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let transferNote {
                    Text(transferNote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("backup-transfer-note")
                }
            }

            Section {
                Button("My Clipboard, Wrapped…", systemImage: "gift") { model.exportWrapped() }
                    .accessibilityIdentifier("export-wrapped")
                Text("A shareable stats card — generated on-device, never uploaded.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding(GanchoTokens.Spacing.md)
        .sheet(item: $pendingRestore) { pending in
            BackupRestoreProtectionSheet(
                inspection: pending.inspection,
                onConfirm: { choice in
                    pendingRestore = nil
                    executeRestore(from: pending.url, choice: choice)
                },
                onCancel: {
                    pendingRestore = nil
                    discardUITestBackup()
                })
        }
        .task { await triggerUITestRestoreIfRequested() }
        .onDisappear { discardUITestBackup() }
    }

    private var positionBinding: Binding<PanelPosition> {
        Binding(
            get: { model.panel.position },
            set: { model.panel.position = $0 })
    }

    /// Only a user write invokes ServiceManagement. Reconciling a failed write
    /// must not trigger the opposite registration action through onChange.
    private func updateLaunchAtLogin(_ enabled: Bool) {
        loginNote = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            loginNote = "Launch at login couldn’t be updated. Try again."
        }
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled
        if enabled, loginNote == nil, status == .requiresApproval {
            loginNote =
                "Allow Gancho in Login Items in System Settings to enable automatic launch."
        }
    }

    /// Approval happens in System Settings, so an enabled status retires any note.
    private func syncLaunchAtLogin() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
        if launchAtLogin { loginNote = nil }
    }

    /// Mirrors display preferences that zoom keys and imports change outside this form.
    private func syncPanelDisplay() {
        let panel = model.panel
        if textSize != panel.textSize { textSize = panel.textSize }
        if contentFont != panel.contentFont { contentFont = panel.contentFont }
        if listDensity != panel.listDensity { listDensity = panel.listDensity }
        if movePastedToTop != panel.movePastedToTop { movePastedToTop = panel.movePastedToTop }
    }

    private var textSizeBinding: Binding<PanelTextSize> {
        Binding(
            get: { textSize },
            set: {
                textSize = $0
                model.panel.textSize = $0
            })
    }

    private var contentFontBinding: Binding<PanelContentFont> {
        Binding(
            get: { contentFont },
            set: {
                contentFont = $0
                model.panel.contentFont = $0
            })
    }

    private var listDensityBinding: Binding<PanelListDensity> {
        Binding(
            get: { listDensity },
            set: {
                listDensity = $0
                model.panel.listDensity = $0
            })
    }

    private var movePastedToTopBinding: Binding<Bool> {
        Binding(
            get: { movePastedToTop },
            set: {
                movePastedToTop = $0
                model.panel.movePastedToTop = $0
            })
    }

    /// Resizes only on a user choice, never when the remembered size is shown.
    private var panelSizeSelection: Binding<PanelSizePreset?> {
        Binding(
            get: { panelSize },
            set: { preset in
                panelSize = preset
                if let preset { model.panel.resize(to: preset) }
            })
    }
}

extension GeneralSettingsTab {
    private func exportSettings() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "gancho-settings.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // The user picked a destination, so a failure has to say so — a
        // silently missing file is worse than an error. Same content-free
        // discipline as backup: no path, no payload.
        do {
            try model.settingsSnapshot().encoded().write(to: url, options: .atomic)
            transferNote = "Settings exported."
        } catch {
            transferNote = "Those settings couldn’t be exported."
            model.diagnostics.record(
                AppLanguage.localizedString("Settings"),
                AppLanguage.localizedString("Settings couldn’t be exported."))
        }
    }

    private func backupHistory() {
        guard let store = model.grdbForEngines else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "gancho-backup.ganchoarchive"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Detector-flagged secrets never leave the encrypted store via backup:
        // they carry a short expiry precisely so they don't persist, and an
        // archive on disk is permanent plaintext.
        transferNote = nil
        Task {
            do {
                try await GanchoArchive.export(
                    from: store, to: url, options: .init(excludeSensitive: true),
                    replacement: .replaceExisting)
                transferNote = "Backup saved."
            } catch {
                // Same content-free discipline as restore: no paths, no
                // payloads — one actionable note plus a diagnostics entry.
                transferNote = "That backup couldn’t be created."
                model.diagnostics.record(
                    AppLanguage.localizedString("Backup"),
                    AppLanguage.localizedString("A backup couldn’t be created."))
                // The exporter owns and cleans its private stage. The selected
                // destination may be the user's last usable backup.
            }
        }
    }

    private func restoreHistory() {
        guard !restoreInFlight, pendingRestore == nil, model.grdbForEngines != nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        beginRestore(from: url)
    }

    private func beginRestore(from url: URL) {
        guard !restoreInFlight, pendingRestore == nil, let store = model.grdbForEngines else {
            return
        }
        restoreInFlight = true
        transferNote = nil
        let policy = model.retentionPolicy
        Task { @MainActor in
            do {
                let inspection = try await GanchoArchive.inspectRestore(
                    from: url, into: store, policy: policy)
                if inspection.atRiskProtectable > 0 {
                    restoreInFlight = false
                    pendingRestore = PendingBackupRestore(url: url, inspection: inspection)
                    return
                }
                restoreInFlight = false
                executeRestore(from: url, choice: .restoreAnyway)
            } catch {
                restoreInFlight = false
                recordRestoreFailure()
            }
        }
    }

    private func executeRestore(from url: URL, choice: RestoreProtectionChoice) {
        guard !restoreInFlight, let store = model.grdbForEngines else { return }
        restoreInFlight = true
        transferNote = nil
        let previousPolicy = model.retentionPolicy
        if choice == .keepForever {
            model.retentionPolicy = previousPolicy.keepingHistoryForever()
        }
        let effectivePolicy = model.retentionPolicy
        let protection: GanchoArchive.RestoreProtection =
            switch choice {
            case .restoredBoard: .putAtRiskInBoard(name: AppLanguage.localizedString("Restored"))
            case .pin: .pinAtRisk
            case .keepForever, .restoreAnyway: .none
            }
        Task { @MainActor in
            defer {
                restoreInFlight = false
                discardUITestBackup()
            }
            do {
                let summary = try await GanchoArchive.restore(
                    from: url, into: store, protection: protection, policy: effectivePolicy)
                await model.refreshRecents()
                await model.refreshBoards()
                model.notifyStoreChanged(for: .clips)
                model.notifyStoreChanged(for: .boards)
                model.syncController.syncNow()
                if summary.boardsCreated > 0 {
                    transferNote =
                        "Restored \(summary.inserted) clips and \(summary.boardsCreated) boards (\(summary.skippedDuplicates) already here)."
                } else {
                    transferNote =
                        "Restored \(summary.inserted) clips (\(summary.skippedDuplicates) already here)."
                }
            } catch {
                // A limit chosen while the restore ran stays.
                if choice == .keepForever, model.retentionPolicy == effectivePolicy {
                    model.retentionPolicy = previousPolicy
                }
                recordRestoreFailure()
            }
        }
    }

    private func recordRestoreFailure() {
        // The selected path and decoder/storage details can contain private
        // filesystem metadata. UI gets one actionable, content-free result.
        transferNote = "That backup couldn’t be restored."
        model.diagnostics.record(
            AppLanguage.localizedString("Backup"),
            AppLanguage.localizedString("A backup couldn’t be restored."))
    }

    private func discardUITestBackup() {
        guard let uiTestArchiveDir else { return }
        try? FileManager.default.removeItem(at: uiTestArchiveDir)
        self.uiTestArchiveDir = nil
    }

    private func triggerUITestRestoreIfRequested() async {
        #if DEBUG
            let arguments = CommandLine.arguments
            guard !appliedUITestRestore,
                arguments.contains("-use-temp-durable-store"),
                arguments.contains("-ui-test-restore-expired-backup")
            else { return }
            appliedUITestRestore = true
            guard let archiveURL = await makeUITestExpiredBackup() else {
                recordRestoreFailure()
                return
            }
            uiTestArchiveDir = archiveURL.deletingLastPathComponent()
            beginRestore(from: archiveURL)
        #endif
    }

    #if DEBUG
        private func makeUITestExpiredBackup() async -> URL? {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ui-restore-\(UUID().uuidString)", isDirectory: true)
            let storeDir = root.appendingPathComponent("source-store", isDirectory: true)
            let archiveURL = root.appendingPathComponent("backup.ganchoarchive", isDirectory: true)
            do {
                let tempStore = try GRDBClipboardStore(directory: storeDir)
                let now = Date()
                let oldDate = now.addingTimeInterval(-400 * 86_400)
                let items = [
                    ClipItem(
                        createdAt: oldDate, updatedAt: oldDate,
                        preview: "older backup clip one", contentHash: "ui-old-1"),
                    ClipItem(
                        createdAt: oldDate, updatedAt: oldDate,
                        preview: "older backup clip two", contentHash: "ui-old-2"),
                    ClipItem(
                        createdAt: now.addingTimeInterval(-60),
                        preview: "fresh backup clip", contentHash: "ui-fresh-1")
                ]
                for item in items {
                    try await tempStore.insert(item, content: .text(item.preview))
                }
                try await GanchoArchive.export(from: tempStore, to: archiveURL)
                try? FileManager.default.removeItem(at: storeDir)
                return archiveURL
            } catch {
                try? FileManager.default.removeItem(at: root)
                return nil
            }
        }
    #endif

    private func importSettings() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url),
            let snapshot = try? SettingsSnapshot.decode(data)
        else {
            transferNote = "Those settings couldn’t be imported."
            return
        }
        model.apply(snapshot)
        panelSize = PanelSizePreset.matching(model.panel.preferredContentSize)
        syncPanelDisplay()
        transferNote = "Settings imported."
    }
}
