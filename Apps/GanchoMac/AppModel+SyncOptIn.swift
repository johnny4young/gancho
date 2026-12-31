import GanchoKit

/// iCloud sync starts only after a yes on this Mac. Pro makes it available;
/// the panel then asks once, and Settings › Privacy keeps the switch.
extension AppModel {
    /// Matches the engine to the plan and to this Mac's answer, and asks for one
    /// where sync could run.
    func configureSync() {
        syncController.configure(tier: tier, optIn: syncOptIn)
        reconcileSyncStatus()
        isSyncOptInPromptPresented = shouldAskAboutSync
    }

    func setSyncOptIn(_ optIn: SyncOptIn) {
        if syncOptIn == .pausedAfterPurge, optIn == .enabled {
            guard syncController.canSync(tier: tier) else {
                reconcileSyncStatus()
                return
            }
            syncController.resumeAfterPurge(tier: tier, optIn: .enabled) { [weak self] ready in
                guard let self else { return }
                if ready {
                    self.syncOptIn = .enabled
                    self.syncOptIn.save(to: self.defaults)
                    self.resetSyncStatusForResume()
                    self.isSyncOptInPromptPresented = self.shouldAskAboutSync
                } else {
                    self.reconcileSyncStatus()
                }
            }
            return
        }
        syncOptIn = optIn
        syncOptIn.save(to: defaults)
        configureSync()
    }

    private var shouldAskAboutSync: Bool {
        #if DEBUG
            // UI-test hook: test builds have no iCloud entitlement to offer sync with.
            if CommandLine.arguments.contains("-show-sync-opt-in") { return syncOptIn.needsAnswer }
        #endif
        return syncOptIn.needsAnswer && syncController.canSync(tier: tier)
    }
}
