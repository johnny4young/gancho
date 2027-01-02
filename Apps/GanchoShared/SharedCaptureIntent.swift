import AppIntents
import ClipboardCore
import Foundation
import GanchoAppCore
import GanchoKit
import Synchronization

#if canImport(WidgetKit)
    import WidgetKit
#endif

/// Shared between the iOS app and the widget extension (same source compiled
/// into both targets — App Intents that a Control or interactive widget runs
/// must have target membership in BOTH). Opens the App Group store and runs
/// the same classification pipeline the UI uses, so there is one capture path.
enum IntentStore {
    /// A home screen can hold several widgets, each loading at once in one process;
    /// landing one at a time keeps them under its memory limit.
    nonisolated private static let landings = EnrichmentScheduler(limit: 1)

    nonisolated static func open() throws -> GRDBClipboardStore {
        // Extensions fail closed as `.auxiliary` so a locked Keychain never lets
        // them mint a fresh key or archive the host app's unreadable store.
        let role: KeyAccessRole =
            Bundle.main.bundleURL.pathExtension == "appex" ? .auxiliary : .owner
        // The encrypted store's key lives in the shared keychain access group so
        // these extensions can read what the app wrote (see docs/ARCHITECTURE.md).
        return try GRDBClipboardStore.encrypted(
            directory: SharedStorageLocation.storeDirectory(appGroupID: SharedInbox.appGroupID),
            keychainAccessGroup: KeychainPassphraseStore.iosSharedAccessGroup,
            role: role)
    }

    /// The store, with what the share extension left in the inbox already in it.
    @concurrent
    nonisolated static func openWithSharedItems() async throws -> GRDBClipboardStore {
        let store = try open()
        await landSharedItems(in: store)
        return store
    }

    /// Stores what waits in the share inbox. Any failure keeps the files for the app.
    @concurrent
    @discardableResult
    nonisolated static func landSharedItems(
        in store: any InboxClipIngesting
    ) async -> ClipIngestionCoordinator.Landing {
        let result = Mutex(ClipIngestionCoordinator.Landing())
        await landings.run(copiedAt: .now) {
            guard let inbox = try? sharedInbox(), (try? inbox.hasPendingFiles()) == true
            else { return }
            let landing = await ClipIngestionCoordinator().landPending(
                from: inbox, configuration: await landingConfiguration(), store: store)
            result.withLock { $0 = landing }
        }
        return result.withLock { $0 }
    }

    /// Discards the sensitive items that still wait in the share inbox.
    @concurrent
    nonisolated static func discardSensitiveSharedItems(
        in store: any InboxClipIngesting
    ) async throws -> ClipIngestionCoordinator.SensitiveClear {
        guard let inbox = try sharedInbox() else { return .init() }
        return try await ClipIngestionCoordinator().discardSensitive(
            in: inbox, configuration: landingConfiguration(), store: store)
    }

    nonisolated private static func sharedInbox() throws -> SharedInbox? {
        guard
            let key = try StoreContentKey.loadExisting(
                keychainAccessGroup: KeychainPassphraseStore.iosSharedAccessGroup)
        else { throw KeychainPassphraseStore.Failure.keyUnreachable }
        return SharedInbox.inAppGroup(key: key)
    }

    @concurrent
    nonisolated private static func landingConfiguration() async
        -> ClipIngestionCoordinator.Configuration
    {
        await SharedCapture.configuration(
            exceptionKey: SecretExceptionKeyStore.platformDefault.existingKey())
    }
}

/// Save whatever is on the pasteboard right now. The flagship capture path for
/// the Action Button, Back Tap, Shortcuts, the home-screen widget's save
/// button, and the Control Center "Save Clipboard" control.
struct SaveClipboardIntent: AppIntent {
    static let title: LocalizedStringResource = "Save Clipboard"
    static let description = IntentDescription(
        "Saves the current clipboard into Gancho. iOS shows its standard paste confirmation.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SharedCapture.saveCurrentClipboard()
        #if canImport(WidgetKit)
            if case .saved = outcome { WidgetCenter.shared.reloadAllTimelines() }
        #endif
        return .result(dialog: IntentDialog(SharedCapture.message(for: outcome)))
    }
}
