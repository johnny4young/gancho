/// Pure policy for deciding whether a sync transport may run. The concrete
/// transport and platform capability probes are injected by the app shell.
public enum SyncEnablement {
    /// Whether this device could sync at all: Pro, an iCloud account, and the
    /// required transport entitlement. It says nothing about consent, so it is
    /// enough to offer sync but never to start it. Pure so every truth-table row
    /// can run without importing or constructing CloudKit.
    public static func canSync(
        tier: UserTier,
        iCloudAvailable: Bool,
        hasCloudKitEntitlement: Bool = true
    ) -> Bool {
        tier == .pro && iCloudAvailable && hasCloudKitEntitlement
    }

    /// Sync runs only where it is possible and this device opted in.
    public static func shouldEnable(
        tier: UserTier,
        optIn: SyncOptIn,
        iCloudAvailable: Bool,
        hasCloudKitEntitlement: Bool = true
    ) -> Bool {
        optIn.allowsSync
            && canSync(
                tier: tier, iCloudAvailable: iCloudAvailable,
                hasCloudKitEntitlement: hasCloudKitEntitlement)
    }
}
