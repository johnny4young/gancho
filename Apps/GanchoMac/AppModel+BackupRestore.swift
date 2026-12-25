import Foundation
import GanchoAppCore
import GanchoDesign
import GanchoKit

/// Restoring runs on the model, not in Settings, so the question about older
/// clips still arrives after that window closes or shows another section.
extension AppModel {
    func restoreBackup(from url: URL) {
        guard !backupRestore.isBusy else { return }
        let store = grdbForEngines
        let policy = retentionPolicy
        Task {
            await backupRestore.begin(url, in: store) { store in
                try await GanchoArchive.inspectRestore(from: url, into: store, policy: policy)
            } restore: { store in
                try await GanchoArchive.restore(from: url, into: store)
            }
            if backupRestore.pending != nil {
                settingsWindow.showIfHidden(model: self)
            } else {
                await finishBackupRestore(from: url)
            }
        }
    }

    func confirmBackupRestore(from url: URL, choice: RestoreProtectionChoice) {
        let store = grdbForEngines
        let previousPolicy = retentionPolicy
        if choice == .keepForever {
            retentionPolicy = previousPolicy.keepingHistoryForever()
        }
        let policy = retentionPolicy
        let protection: GanchoArchive.RestoreProtection =
            switch choice {
            case .restoredBoard: .putAtRiskInBoard(name: AppLanguage.localizedString("Restored"))
            case .pin: .pinAtRisk
            case .keepForever, .restoreAnyway: .none
            }
        Task {
            await backupRestore.confirm(in: store) { store in
                try await GanchoArchive.restore(
                    from: url, into: store, protection: protection, policy: policy)
            }
            // A limit chosen while the restore ran stays.
            if backupRestore.outcome == .failed, choice == .keepForever, retentionPolicy == policy {
                retentionPolicy = previousPolicy
            }
            await finishBackupRestore(from: url)
        }
    }

    func cancelBackupRestore(from url: URL) {
        backupRestore.cancel()
        #if DEBUG
            BackupRestoreUITestFixture.discard(url)
        #endif
    }

    private func finishBackupRestore(from url: URL) async {
        #if DEBUG
            BackupRestoreUITestFixture.discard(url)
        #endif
        guard case .restored = backupRestore.outcome else {
            // The path and decoder/storage details can contain private
            // filesystem metadata, so the entry stays content-free.
            diagnostics.record(
                AppLanguage.localizedString("Backup"),
                AppLanguage.localizedString("A backup couldn’t be restored."))
            return
        }
        await refreshRecents()
        await refreshBoards()
        notifyStoreChanged(for: .clips)
        notifyStoreChanged(for: .boards)
        syncController.syncNow()
    }
}
