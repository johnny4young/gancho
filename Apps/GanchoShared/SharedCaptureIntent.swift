import AppIntents
import ClipboardCore
import Foundation
import GanchoKit

#if canImport(WidgetKit)
    import WidgetKit
#endif

/// Shared between the iOS app and the widget extension (same source compiled
/// into both targets — App Intents that a Control or interactive widget runs
/// must have target membership in BOTH). Opens the App Group store and runs
/// the same classification pipeline the UI uses, so there is one capture path.
enum IntentStore {
    struct DrainingOpen {
        let store: GRDBClipboardStore
        let drainOutcome: SharedInboxAccess.DrainOutcome
    }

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

    nonisolated static func openDraining(
        maxDeliveries: Int? = nil,
        retryContention: Bool = true
    ) async throws -> DrainingOpen {
        let store = try open()
        let outcome = await SharedInboxAccess.drain(
            store: store,
            maxDeliveries: maxDeliveries,
            maxFileBytes: nil,
            timeBudget: nil,
            retryContention: retryContention)
        return DrainingOpen(store: store, drainOutcome: outcome)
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
