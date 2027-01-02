import Foundation
import StoreKit

extension StoreKitEntitlement {
    /// Resolves the current App Store entitlement without constructing the
    /// purchase handler or its long-lived transaction listener. App Intents
    /// use this query because they can run independently of the app model.
    public static func currentTier() async -> UserTier {
        var entitledIDs = Set<String>()
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result, transaction.revocationDate == nil {
                entitledIDs.insert(transaction.productID)
            }
        }
        let currentTier = tier(forEntitledProductIDs: entitledIDs)
        guard currentTier == .free else { return currentTier }

        // StoreKit's local entitlement sequence can transiently be empty even
        // when a non-consumable has a verified latest transaction. Query each
        // known product as a narrow fallback so a valid lifetime purchase does
        // not relock Pro during cache recovery or local StoreKit testing. A
        // revoked or expired transaction never grants access.
        for product in ProCatalog.all {
            guard case .verified(let transaction)? = await Transaction.latest(for: product.id),
                transaction.revocationDate == nil,
                transaction.expirationDate.map({ $0 > Date() }) ?? true
            else { continue }
            entitledIDs.insert(transaction.productID)
        }
        return tier(forEntitledProductIDs: entitledIDs)
    }

    /// The current tier, or nil when StoreKit can't vouch for a free answer:
    /// with no verified app transaction (offline first launch, a cache still
    /// recovering), an empty entitlement list proves nothing.
    public static func confirmedTier() async -> UserTier? {
        let tier = await currentTier()
        guard tier == .free else { return tier }
        guard case .verified? = try? await AppTransaction.shared else { return nil }
        return .free
    }
}

extension RestoreOutcome {
    /// `AppStore.sync()` throws on a dismissed sign-in too, which is not a failure.
    public init(restoreError: any Error) {
        if case StoreKitError.userCancelled = restoreError {
            self = .cancelled
        } else {
            self = .failed
        }
    }
}

/// Native StoreKit 2 purchase handler — no third-party SDK. Loads products
/// by the `ProCatalog` IDs, drives the purchase/restore flow, and treats
/// `Transaction.currentEntitlements` as the authoritative source of the
/// user's tier. A RevenueCat-backed `PurchaseHandling` can be added later
/// for server-side validation/analytics; it would read these same
/// transactions, so nothing else in the app would change.
///
/// Testable locally with zero account via the `Gancho.storekit`
/// configuration (Scheme → Run → StoreKit Configuration). With neither a
/// config nor a real App Store account, entitlements come back empty and
/// the tier stays `.free` — the correct default.
@MainActor
public final class StoreKitPurchaseHandler: PurchaseHandling {
    /// Called whenever entitlements change (purchase, restore, or an
    /// out-of-process renewal/refund picked up by the listener).
    public var onTierChange: ((UserTier) -> Void)?

    private var updatesListener: Task<Void, Never>?
    private let appStoreSync: @Sendable () async throws -> Void

    /// `appStoreSync` is replaceable so tests can make the sync fail.
    public init(
        appStoreSync: @escaping @Sendable () async throws -> Void = { try await AppStore.sync() }
    ) {
        self.appStoreSync = appStoreSync
        // Catch transactions that happen outside an explicit purchase call:
        // renewals, Ask-to-Buy approvals, refunds, cross-device buys.
        updatesListener = Task { [weak self] in
            for await update in Transaction.updates {
                guard let self else { return }
                if case .verified(let transaction) = update {
                    await transaction.finish()
                    await self.notifyTierChange()
                }
            }
        }
    }

    deinit {
        updatesListener?.cancel()
    }

    nonisolated public var isPurchaseAvailable: Bool {
        AppStore.canMakePayments
    }

    public func availableProducts() async -> [ProProduct] {
        // The catalog defines what we offer; live prices are read from the
        // StoreKit `Product` objects in the UI layer when needed.
        ProCatalog.all
    }

    public func purchase(_ plan: ProProduct.Plan) async throws -> PurchaseOutcome {
        let productID = ProCatalog.product(for: plan).id
        guard let product = try await Product.products(for: [productID]).first else {
            // The catalog could not be loaded. Nothing was cancelled; the
            // attempt never reached StoreKit.
            return .failed
        }
        let result = try await product.purchase()
        switch result {
        case .success(let verification):
            // A transaction StoreKit cannot vouch for is a failure, not a
            // quiet no-op — the user paid and holds nothing.
            guard case .verified(let transaction) = verification else { return .failed }
            await transaction.finish()
            // The just-verified transaction is itself the proof of purchase.
            // Derive the tier from it directly rather than re-reading
            // `currentEntitlements`, which is eventually-consistent and can
            // momentarily return empty right after a purchase (notably under
            // Xcode StoreKit testing). Launch and restore still scan all
            // entitlements via `currentTier()`.
            let purchasedTier = StoreKitEntitlement.tier(
                forEntitledProductIDs: [transaction.productID])
            onTierChange?(purchasedTier)
            return purchasedTier == .pro ? .entitled : .failed
        case .userCancelled:
            return .cancelled
        case .pending:
            // Ask to Buy and similar deferrals: the purchase is real and
            // waiting on someone else, so it must not read as a cancellation.
            return .pending
        @unknown default:
            return .failed
        }
    }

    public func restorePurchases() async throws -> Bool {
        do {
            try await appStoreSync()
        } catch {
            // Offline or a dismissed sign-in must not lock a purchase already here.
            guard await notifyTierChange() == .pro else { throw error }
            return true
        }
        return await notifyTierChange() == .pro
    }

    public func currentTier() async -> UserTier {
        await StoreKitEntitlement.currentTier()
    }

    @discardableResult
    private func notifyTierChange() async -> UserTier {
        let tier = await currentTier()
        onTierChange?(tier)
        return tier
    }
}
