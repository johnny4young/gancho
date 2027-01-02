import AppIntents
import ClipboardCore
import Foundation
import GanchoAppCore
import GanchoKit

#if canImport(WidgetKit)
    import WidgetKit
#endif

/// Shared between the iOS app and the widget extension (same source compiled
/// into both targets — App Intents that a Control or interactive widget runs
/// must have target membership in BOTH). Opens the App Group store and runs
/// the same classification pipeline the UI uses, so there is one capture path.
enum IntentStore {
    nonisolated private static let isExtension = Bundle.main.bundleURL.pathExtension == "appex"

    /// Landing text takes about ten times its file size in memory and a widget gets
    /// 30 MB, so extensions leave larger files to the app.
    nonisolated private static let maxFileBytesInExtension = 1024 * 1024

    nonisolated static func open() throws -> GRDBClipboardStore {
        // Extensions fail closed as `.auxiliary` so a locked Keychain never lets
        // them mint a fresh key or archive the host app's unreadable store.
        let role: KeyAccessRole = isExtension ? .auxiliary : .owner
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

    /// Stores what waits in the share inbox and returns how many items landed.
    /// Any failure keeps the files for the app.
    @concurrent
    @discardableResult
    nonisolated static func landSharedItems(
        in store: any InboxClipIngesting & PrivateActivityReceiptStoring
    ) async -> Int {
        guard
            let key = try? StoreContentKey.loadExisting(
                keychainAccessGroup: KeychainPassphraseStore.iosSharedAccessGroup),
            let inbox = SharedInbox.inAppGroup(key: key), (try? inbox.hasPendingFiles()) == true
        else { return 0 }
        let configuration = await SharedCapture.configuration(
            exceptionKey: SecretExceptionKeyStore.platformDefault.existingKey())
        return
            (try? await ClipIngestionCoordinator().landPending(
                from: inbox, maxFileBytes: isExtension ? maxFileBytesInExtension : .max,
                configuration: configuration, store: store)) ?? 0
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
