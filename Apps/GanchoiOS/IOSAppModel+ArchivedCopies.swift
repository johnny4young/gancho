import Foundation
import GanchoAppCore
import GanchoKit

extension IOSAppModel {
    /// Sizes the archived copies off the main actor. Refreshes can overlap, so
    /// only the newest publishes: a slow older scan would bring back a deleted copy.
    func refreshArchivedCopies() async {
        guard let directory = storeDirectory else { return }
        let request = StoreBootstrap.request()
        #if DEBUG
            if request == .throwaway { seedUITestArchivedCopyIfRequested(in: directory) }
        #endif
        archiveRefreshGeneration += 1
        let generation = archiveRefreshGeneration
        let copies = await Task.detached(priority: .utility) {
            // A throwaway store has no key in the App Group Keychain to probe.
            guard request == .production else {
                return ArchivedStoreRecovery.archivedCopies(in: directory)
            }
            // Nothing on iOS restores, so an archive a key may open is never offered.
            return ArchivedStoreRecovery.unrestorableArchivedCopies(
                in: directory, keychain: Self.archiveKeychain)
        }.value
        guard generation == archiveRefreshGeneration else { return }
        archivedCopies = copies
    }

    /// Permanently deletes the archived copies, then refreshes the count.
    func deleteArchivedCopies() async {
        guard !archiveActionInFlight, let directory = storeDirectory else { return }
        let production = StoreBootstrap.request() == .production
        archiveActionInFlight = true
        defer { archiveActionInFlight = false }
        let result = await Task.detached(priority: .userInitiated) {
            guard production else {
                return try? ArchivedStoreRecovery.deleteArchivedCopies(in: directory)
            }
            return try? ArchivedStoreRecovery.deleteUnrestorableArchivedCopies(
                in: directory, keychain: Self.archiveKeychain)
        }.value
        if result == nil {
            diagnostics.record(
                String(localized: "Storage"),
                String(localized: "Couldn’t delete the archived copies."))
        } else if let result, result.failedFolders > 0 {
            diagnostics.record(
                String(localized: "Storage"),
                String(localized: "Couldn’t delete some archived copies."))
        }
        await refreshArchivedCopies()
    }

    nonisolated private static var archiveKeychain: KeychainPassphraseStore {
        KeychainPassphraseStore(accessGroup: KeychainPassphraseStore.iosSharedAccessGroup)
    }

    #if DEBUG
        private static var seededUITestArchivedCopy = false

        /// `-ui-test-archived-copies` seeds one archived folder into the
        /// throwaway store, once per launch.
        private func seedUITestArchivedCopyIfRequested(in directory: URL) {
            guard CommandLine.arguments.contains("-ui-test-archived-copies"),
                !Self.seededUITestArchivedCopy
            else { return }
            Self.seededUITestArchivedCopy = true
            let folder = directory.appendingPathComponent(
                ".unreadable-ui-test", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? Data(count: 4096).write(to: folder.appendingPathComponent("gancho.sqlite"))
        }
    #endif
}
