import Foundation
import GanchoKit

/// iCloud sync starts only after a yes on this device. Pro makes it available;
/// a launch then asks once, and the Privacy Center keeps the switch.
extension IOSAppModel {
    func setSyncOptIn(_ optIn: SyncOptIn) {
        if syncOptIn == .pausedAfterPurge, optIn == .enabled {
            guard syncController.canSync(tier: tier) else {
                reconcileSyncStatus()
                return
            }
            isSyncOptInPromptPresented = false
            syncController.resumeAfterPurge(tier: tier, optIn: .enabled) { [weak self] ready in
                guard let self else { return }
                if ready {
                    self.syncOptIn = .enabled
                    self.syncOptIn.save(to: self.defaults)
                    self.resetSyncStatusForResume()
                } else {
                    self.reconcileSyncStatus()
                }
            }
            return
        }
        syncOptIn = optIn
        syncOptIn.save(to: .standard)
        isSyncOptInPromptPresented = false
        syncController.configure(tier: tier, optIn: syncOptIn)
        reconcileSyncStatus()
    }

    /// Called at launch only: after a purchase is restored, the Pro screen on
    /// top shows the switch, and an alert could not present over it.
    func offerSyncIfNeeded() {
        isSyncOptInPromptPresented = shouldAskAboutSync
    }

    private var shouldAskAboutSync: Bool {
        #if DEBUG
            // UI-test hook: a simulator without an iCloud account has no sync to offer.
            if CommandLine.arguments.contains("-show-sync-opt-in") { return syncOptIn.needsAnswer }
        #endif
        // The first launch shows the welcome sheet, so the question waits for the next one.
        guard UserDefaults.standard.bool(forKey: "ios-has-seen-welcome") else { return false }
        return syncOptIn.needsAnswer && syncController.canSync(tier: tier)
    }
}
