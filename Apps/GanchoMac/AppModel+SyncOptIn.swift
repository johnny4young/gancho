import GanchoKit

/// iCloud sync starts only after a yes on this Mac. Pro makes it available;
/// the panel then asks once, and Settings › Privacy keeps the switch.
extension AppModel {
    /// Matches the engine to the plan and to this Mac's answer, and asks for one
    /// where sync could run.
    func configureSync() {
        if syncOptIn.allowsSync {
            promoteAutoAssignedRetentionIfNeeded()
        }
        syncController.configure(tier: tier, optIn: syncOptIn)
        isSyncOptInPromptPresented = shouldAskAboutSync
    }

    func setSyncOptIn(_ optIn: SyncOptIn) {
        syncOptIn = optIn
        syncOptIn.save(to: defaults)
        if optIn.allowsSync {
            promoteAutoAssignedRetentionIfNeeded()
        }
        configureSync()
    }

    /// Promotes an untouched fresh-install 30-day default to 1 year in both
    /// memory and `defaults` before iCloud Sync or a backup restore pulls older
    /// history that the first retention pass would otherwise prune.
    func promoteAutoAssignedRetentionIfNeeded() {
        if let promoted = RetentionPolicy.promoteAutoAssignedDefaultIfNeeded(in: defaults) {
            retentionPolicy = promoted
        }
    }

    private var shouldAskAboutSync: Bool {
        #if DEBUG
            // UI-test hook: test builds have no iCloud entitlement to offer sync with.
            if CommandLine.arguments.contains("-show-sync-opt-in") { return syncOptIn.needsAnswer }
        #endif
        return syncOptIn.needsAnswer && syncController.canSync(tier: tier)
    }
}
