import ClipboardCore
import Foundation
import GanchoAppCore
import GanchoKit

/// Shared iOS/extension wrapper for draining the App Group inbox under
/// `PerformExpiringActivity` and a strict extension-safe budget.
enum SharedInboxAccess {
    enum DrainOutcome: Sendable, Equatable {
        case noPending
        case drained(SharedInboxDrainer.Report)
        case busy
        case unavailable(pendingCount: Int)
    }

    static let keyboardMaxDeliveries = 4
    static let keyboardMaxFileBytes = 4 * 1024 * 1024
    static let keyboardTimeBudget: Duration = .milliseconds(1500)

    static let widgetMaxDeliveries = 8
    static let widgetMaxFileBytes = 2 * 1024 * 1024
    static let widgetTimeBudget: Duration = .milliseconds(2500)

    nonisolated static func drain(
        store: InboxDrainCoordinator.Store,
        maxDeliveries: Int?,
        maxFileBytes: Int?,
        timeBudget: Duration?,
        retryContention: Bool = false
    ) async -> DrainOutcome {
        let initialPending = SharedInbox.pendingFileCountInAppGroup()
        guard initialPending > 0 else { return .noPending }

        let activityResult = await ExpiringActivityBridge().run(
            reason: "com.johnny4young.gancho.inbox-drain"
        ) {
            await performDrain(
                store: store,
                maxDeliveries: maxDeliveries,
                maxFileBytes: maxFileBytes,
                timeBudget: timeBudget,
                retryContention: retryContention)
        }
        switch activityResult {
        case .completed(let outcome):
            return outcome
        case .unavailable:
            return .unavailable(pendingCount: SharedInbox.pendingFileCountInAppGroup())
        }
    }

    nonisolated private static func performDrain(
        store: InboxDrainCoordinator.Store,
        maxDeliveries: Int?,
        maxFileBytes: Int?,
        timeBudget: Duration?,
        retryContention: Bool
    ) async -> DrainOutcome {
        guard
            let key = try? StoreContentKey.loadExisting(
                keychainAccessGroup: KeychainPassphraseStore.iosSharedAccessGroup),
            let inbox = SharedInbox.inAppGroup(key: key)
        else {
            return .unavailable(pendingCount: SharedInbox.pendingFileCountInAppGroup())
        }
        let drainer = SharedInboxDrainer(
            batchSize: 1,
            maxDeliveries: maxDeliveries,
            maxFailedCommits: 4,
            timeBudget: timeBudget,
            maxFileBytes: maxFileBytes,
            order: .newestFirst)
        let coordinator = InboxDrainCoordinator(
            inbox: inbox,
            drainer: drainer,
            store: store,
            syncEngine: NoopSyncEngine(),
            configurationProvider: { prepared in
                await MainActor.run {
                    let defaults = SharedCapture.preferences
                    var intelligence = IntelligencePreferences.load(from: defaults)
                    intelligence.secretDetection.exceptionKey =
                        SecretExceptionKeyStore.platformDefault.loadOrCreateKey()
                    return ClipIngestionCoordinator.Configuration(
                        sensitiveLifetime: RetentionPolicy.load(from: defaults).sensitiveLifetime,
                        detectSecrets: intelligence.detectSecrets,
                        precomputedKind: prepared.kind,
                        tier: .free,
                        intelligence: intelligence,
                        sourceDeviceName: PlatformDeviceProvenance.currentDeviceName())
                }
            },
            resolveConfirmedTier: { await StoreKitEntitlement.confirmedTier() },
            deferHostEnrichment: true,
            hooks: .init(prunesReceipts: false))
        do {
            let report =
                retryContention
                ? try await coordinator.drainRetryingContention()
                : try await coordinator.drain()
            if report.isBusy || (report.lockedByOtherProcess && report.acknowledged == 0) {
                return .busy
            }
            return .drained(report)
        } catch {
            return .unavailable(pendingCount: SharedInbox.pendingFileCountInAppGroup())
        }
    }
}
